{ self }:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.litellm-nix;
in
{
  options.services.litellm-nix = {
    enable = lib.mkEnableOption "native LiteLLM proxy";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}."litellm-nix";
      defaultText = lib.literalExpression "litellm-nix.packages.\${system}.\"litellm-nix\"";
      description = "LiteLLM package to run.";
    };

    configFile = lib.mkOption {
      type = lib.types.path;
      description = "LiteLLM proxy YAML config.";
    };

    envFiles = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Additional environment files loaded by LiteLLM services.";
    };

    databaseEnvFile = lib.mkOption {
      type = lib.types.path;
      description = "Environment file containing DATABASE_URL and, when manageLocalPostgresql is enabled, LITELLM_DATABASE_PASSWORD.";
    };

    manageLocalPostgresql = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Configure the local PostgreSQL role password and order LiteLLM after postgresql.service. Disable when DATABASE_URL points at externally managed PostgreSQL.";
    };

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "LiteLLM bind address.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 4000;
      description = "LiteLLM bind port.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/litellm";
      description = "LiteLLM persistent state directory.";
    };

    requireChatgptAuth = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Block the daemon until ChatGPT auth.json contains a refresh token.";
    };

    enableChatgptLogin = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the one-shot ChatGPT login helper.";
    };

    enableCodexUsage = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable Codex usage polling.";
    };

    extraEnvironment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment for LiteLLM services.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        warnings =
          lib.optional (cfg.requireChatgptAuth && !cfg.enableChatgptLogin) ''
            services.litellm-nix.requireChatgptAuth is enabled but enableChatgptLogin is disabled.
            Pre-seed ${cfg.stateDir}/chatgpt/auth.json or enable the login helper.
          ''
          ++ lib.optional (cfg.enableCodexUsage && !cfg.enableChatgptLogin) ''
            services.litellm-nix.enableCodexUsage needs ChatGPT auth.
            Pre-seed ${cfg.stateDir}/chatgpt/auth.json or enable the login helper.
          '';
      }

      (import ./service.nix {
        inherit config lib pkgs;
        litellmPackage = cfg.package;
        litellmConfig = cfg.configFile;
        inherit (cfg) databaseEnvFile;
        inherit (cfg) manageLocalPostgresql;
        inherit (cfg) envFiles;
        inherit (cfg) host;
        litellmPort = cfg.port;
        inherit (cfg) stateDir;
        inherit (cfg) requireChatgptAuth;
        inherit (cfg) enableChatgptLogin;
        inherit (cfg) enableCodexUsage;
        inherit (cfg) extraEnvironment;
      })
    ]
  );
}
