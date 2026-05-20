{
  pkgs,
  litellmPackage,
  litellmModule,
}:
let
  litellmPort = 4000;
  litellmTunnelPort = 8391;
  masterKey = "sk-test-litellm-master-key";
  databasePassword = "0123456789abcdef0123456789abcdef";

  yaml = pkgs.formats.yaml { };

  litellmEnvFile = pkgs.writeText "litellm-test.env" ''
    LITELLM_MASTER_KEY=${masterKey}
    LITELLM_SALT_KEY=test-salt-key-00000000000000000000000000000000
    OPENAI_API_KEY=test-openai-key
  '';

  databaseEnvFile = pkgs.writeText "litellm-test-database.env" ''
    LITELLM_DATABASE_PASSWORD=${databasePassword}
    DATABASE_URL=postgresql://litellm:${databasePassword}@127.0.0.1:5432/litellm
  '';

  litellmConfig = yaml.generate "litellm-test-config.yaml" {
    model_list = [
      {
        model_name = "fake";
        litellm_params = {
          model = "openai/fake";
          api_key = "os.environ/OPENAI_API_KEY";
        };
      }
    ];

    litellm_settings = {
      drop_params = true;
      request_timeout = 60;
      callbacks = [ "prometheus" ];
      prometheus_initialize_budget_metrics = true;
    };

    general_settings = {
      master_key = "os.environ/LITELLM_MASTER_KEY";
      database_url = "os.environ/DATABASE_URL";
    };
  };
in
{
  name = "litellm-vm";

  nodes.machine =
    {
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ litellmModule ];

      services.litellm-nix = {
        enable = true;
        package = litellmPackage;
        configFile = litellmConfig;
        inherit databaseEnvFile;
        envFiles = [ litellmEnvFile ];
        requireChatgptAuth = false;
        enableChatgptLogin = false;
        enableCodexUsage = false;
      };

      environment.systemPackages = [ pkgs.curl ];
      virtualisation.memorySize = 4096;

      services.postgresql = {
        enable = true;
        enableTCPIP = true;
        ensureDatabases = [ "litellm" ];
        ensureUsers = [
          {
            name = "litellm";
            ensureDBOwnership = true;
          }
        ];
        authentication = lib.mkForce ''
          local all all trust
          host litellm litellm 127.0.0.1/32 scram-sha-256
        '';
      };

      services.nginx = {
        enable = true;
        recommendedProxySettings = true;
        serverTokens = false;

        virtualHosts."api.llm.test" = {
          listen = [
            {
              addr = "127.0.0.1";
              port = litellmTunnelPort;
            }
          ];

          locations."/v1/" = {
            proxyPass = "http://127.0.0.1:${toString litellmPort}";
            proxyWebsockets = true;
            extraConfig = ''
              proxy_buffering off;
              proxy_read_timeout 3600s;
            '';
          };

          locations."/".extraConfig = ''
            return 404;
          '';
        };
      };
    };

  testScript = ''
    machine.start()
    machine.wait_for_unit("postgresql.service")
    machine.wait_for_unit("litellm-db-bootstrap.service")
    machine.wait_for_unit("litellm-migrations.service", timeout=300)
    machine.wait_for_unit("litellm.service", timeout=300)
    machine.wait_for_unit("nginx.service")
    machine.wait_for_open_port(${toString litellmPort})
    machine.wait_for_open_port(${toString litellmTunnelPort})

    machine.succeed("systemctl is-active litellm-db-bootstrap.service")
    machine.succeed("systemctl is-active litellm-migrations.service")
    machine.succeed("systemctl is-active litellm.service")

    machine.succeed("curl -f http://127.0.0.1:${toString litellmPort}/health/readiness")
    machine.succeed("curl -f http://127.0.0.1:${toString litellmPort}/v1/models -H 'Authorization: Bearer ${masterKey}'")
    machine.succeed("${litellmPackage}/libexec/litellm-nix/python - <<'PY'\nfrom litellm.litellm_core_utils.health_check_helpers import HealthCheckHelpers\nvalue = HealthCheckHelpers._responses_health_check_input(prompt='test from litellm', input=None)\nassert isinstance(value, list), value\nassert value[0]['role'] == 'user', value\nassert value[0]['content'][0]['type'] == 'input_text', value\nassert value[0]['content'][0]['text'] == 'test from litellm', value\nPY")
    machine.succeed("stat -c '%U:%G %a' /var/lib/litellm | grep '^litellm:litellm 700$'")
    machine.succeed("test -f /var/lib/litellm/ui/index.html")
    machine.succeed("sudo -u litellm test -w /var/lib/litellm/ui")
    machine.succeed("journalctl -u litellm-migrations.service --no-pager | grep -F 'Using v2 migration resolver'")
    machine.succeed("sudo -u postgres psql -d litellm -Atc \"select to_regclass('\\\"LiteLLM_VerificationToken\\\"') is not null\" | grep t")
    machine.fail("journalctl -u litellm.service --no-pager | grep -Ei 'device code|verification URL|Enter code|Sign in with ChatGPT'")
    machine.fail("journalctl -u litellm.service -u litellm-migrations.service --no-pager | grep -Ei 'schema out of sync|Changes to DB Schema detected|Required SQL commands'")
    machine.fail("journalctl -u litellm.service --no-pager | grep -Ei 'Falling back to packaged UI|Using packaged UI directory|Cannot apply server_root_path replacements to UI|Permission error while restructuring UI|Cannot restructure UI|Failed to populate UI'")
    machine.succeed("curl -f http://127.0.0.1:${toString litellmTunnelPort}/v1/models -H 'Authorization: Bearer ${masterKey}'")
    machine.succeed("test \"$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:${toString litellmTunnelPort}/)\" = 404")
  '';
}
