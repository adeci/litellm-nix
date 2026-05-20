{
  config,
  lib,
  pkgs,
  litellmPackage,
  litellmConfig,
  databaseEnvFile,
  manageLocalPostgresql ? true,
  envFiles ? [ ],
  host ? "127.0.0.1",
  litellmPort ? 4000,
  stateDir ? "/var/lib/litellm",
  requireChatgptAuth ? false,
  enableChatgptLogin ? false,
  enableCodexUsage ? false,
  extraEnvironment ? { },
}:
let
  chatgptTokenDir = "${stateDir}/chatgpt";
  migrationsDir = "${stateDir}/migrations";
  uiDir = "${stateDir}/ui";
  tiktokenCacheDir = "${stateDir}/tiktoken-cache";
  codexUsagePath = "${stateDir}/codex-usage.json";

  # LiteLLM/tiktoken normally fetches this encoding at runtime. Prefetch it so the
  # service works with a read-only/sandboxed runtime and no outbound blob access.
  tiktokenEncoding = {
    url = "https://openaipublic.blob.core.windows.net/encodings/cl100k_base.tiktoken";
    hash = "sha256-Ijkht27pm96ZW3/3OFE+7xAPtR0YyTWXoRO8/+hlsqc=";
  };
  tiktokenCacheKey = builtins.hashString "sha1" tiktokenEncoding.url;
  tiktokenCacheFile = pkgs.fetchurl {
    inherit (tiktokenEncoding) url hash;
  };

  litellmSchema = "${litellmPackage.pythonPackage}/${pkgs.python3.sitePackages}/litellm/proxy/schema.prisma";
  litellmUi = "${litellmPackage.pythonPackage}/${pkgs.python3.sitePackages}/litellm/proxy/_experimental/out";

  prismaEnvironment = litellmPackage.prismaRuntimeEnv or { };

  commonEnvironment =
    prismaEnvironment
    // {
      HOME = stateDir;
      CHATGPT_TOKEN_DIR = chatgptTokenDir;
      CODEX_USAGE_PATH = codexUsagePath;
      CUSTOM_TIKTOKEN_CACHE_DIR = tiktokenCacheDir;
      DISABLE_ADMIN_UI = "False";
      ENFORCE_PRISMA_MIGRATION_CHECK = "True";
      LITELLM_MIGRATION_DIR = migrationsDir;
      LITELLM_MODE = "PRODUCTION";
      LITELLM_NON_ROOT = "true";
      LITELLM_TELEMETRY = "False";
      LITELLM_UI_PATH = uiDir;
      # FastAPI docs are disabled by default; override through extraEnvironment if desired.
      NO_DOCS = "True";
      NO_REDOC = "True";
      PRISMA_HOME_DIR = stateDir;
      TIKTOKEN_CACHE_DIR = tiktokenCacheDir;
    }
    // extraEnvironment;

  stateReadyScript = pkgs.writeShellScript "litellm-state-ready" ''
    set -euo pipefail

    install -d -o litellm -g litellm -m 0700 \
      ${lib.escapeShellArg stateDir} \
      ${lib.escapeShellArg chatgptTokenDir} \
      ${lib.escapeShellArg migrationsDir} \
      ${lib.escapeShellArg uiDir} \
      ${lib.escapeShellArg tiktokenCacheDir}

    ln -sf ${tiktokenCacheFile} ${lib.escapeShellArg "${tiktokenCacheDir}/${tiktokenCacheKey}"}
    ln -sf ${litellmSchema} ${lib.escapeShellArg "${stateDir}/schema.prisma"}

    if ! find ${lib.escapeShellArg uiDir} -mindepth 1 -maxdepth 1 -print -quit | grep -q .; then
      cp -R --no-preserve=mode,ownership ${lib.escapeShellArg litellmUi}/. ${lib.escapeShellArg uiDir}/
    fi

    chown -R litellm:litellm ${lib.escapeShellArg stateDir}
    chmod 0700 \
      ${lib.escapeShellArg stateDir} \
      ${lib.escapeShellArg chatgptTokenDir} \
      ${lib.escapeShellArg migrationsDir} \
      ${lib.escapeShellArg uiDir} \
      ${lib.escapeShellArg tiktokenCacheDir}

    find ${lib.escapeShellArg migrationsDir} -type d -exec chmod u+rwx {} +
    find ${lib.escapeShellArg migrationsDir} -type f -exec chmod u+rw {} +
    find ${lib.escapeShellArg uiDir} -type d -exec chmod u+rwx {} +
    find ${lib.escapeShellArg uiDir} -type f -exec chmod u+rw {} +

    if test -e ${lib.escapeShellArg "${chatgptTokenDir}/auth.json"}; then
      chmod 0600 ${lib.escapeShellArg "${chatgptTokenDir}/auth.json"}
    fi
  '';

  dbBootstrapScript = pkgs.writeShellScript "litellm-db-bootstrap" ''
    set -euo pipefail

    export PATH=${
      lib.makeBinPath [
        config.services.postgresql.package
        pkgs.coreutils
        pkgs.python3
        pkgs.util-linux
      ]
    }:$PATH

    password="$(${pkgs.python3}/bin/python - ${lib.escapeShellArg databaseEnvFile} <<'PY'
    import shlex
    import sys

    with open(sys.argv[1]) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            key, sep, value = line.partition("=")
            if sep and key.strip() == "LITELLM_DATABASE_PASSWORD":
                try:
                    parts = shlex.split(value, comments=False, posix=True)
                except ValueError as exc:
                    raise SystemExit(f"Invalid LITELLM_DATABASE_PASSWORD quoting: {exc}")
                if not parts or parts[0] == "":
                    raise SystemExit("Missing LITELLM_DATABASE_PASSWORD")
                print(parts[0])
                raise SystemExit(0)

    raise SystemExit("Missing LITELLM_DATABASE_PASSWORD")
    PY
    )"

    printf '%s\n' "ALTER USER litellm WITH PASSWORD :'password';" \
      | runuser -u postgres -- psql -d postgres -v ON_ERROR_STOP=1 -X \
        -v password="$password"
  '';

  authReadyScript = pkgs.writeShellScript "litellm-chatgpt-auth-ready" ''
    auth_file=${lib.escapeShellArg "${chatgptTokenDir}/auth.json"}

    if ! test -s "$auth_file"; then
      echo "ChatGPT auth missing. Run: sudo systemctl start litellm-chatgpt-login"
      exit 1
    fi

    if ${pkgs.python3}/bin/python - "$auth_file" <<'PY'
    import json
    import sys

    try:
        with open(sys.argv[1]) as f:
            auth = json.load(f)
    except Exception:
        sys.exit(1)

    sys.exit(0 if auth.get("refresh_token") else 1)
    PY
    then
      exit 0
    fi

    echo "ChatGPT auth incomplete. Run: sudo systemctl start litellm-chatgpt-login"
    exit 1
  '';

  # ChatGPT helpers are opt-in because they depend on LiteLLM's private ChatGPT
  # integration surface and OpenAI web endpoints that can change without notice.
  litellmEntrypoint = pkgs.writeText "litellm-no-device-login.py" ''
    from litellm.llms.chatgpt.authenticator import Authenticator


    def fail_device_login(self):
        raise RuntimeError(
            "ChatGPT auth missing, expired, or invalid. "
            "Run: sudo systemctl start litellm-chatgpt-login"
        )


    Authenticator._login_device_code = fail_device_login

    from litellm import run_server

    run_server()
  '';

  chatgptLoginScript = pkgs.writeText "litellm-chatgpt-login.py" ''
    from litellm.llms.chatgpt.authenticator import Authenticator

    auth = Authenticator()
    token = auth.get_access_token()
    account_id = auth.get_account_id()

    if not token:
        raise SystemExit("ChatGPT login did not return an access token")

    if account_id:
        print(f"ChatGPT auth ready for account {account_id}", flush=True)
    else:
        print("ChatGPT auth ready", flush=True)
  '';

  codexUsageScript = pkgs.writeText "litellm-codex-usage.py" ''
    import json
    import os
    import tempfile
    import time
    import urllib.error
    import urllib.request

    from litellm.llms.chatgpt.authenticator import Authenticator

    USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
    OUTPUT_PATH = os.environ.get("CODEX_USAGE_PATH", ${builtins.toJSON codexUsagePath})


    def number(value):
        try:
            value = float(value)
        except (TypeError, ValueError):
            return 0.0
        if value != value:
            return 0.0
        return value


    def clamp_percent(value):
        return max(0, min(100, round(number(value))))


    def limit_window(value):
        if not isinstance(value, dict):
            return None
        used = number(value.get("used_percent", 0))
        return {
            "used_percent": clamp_percent(used),
            "remaining_percent": clamp_percent(100 - used),
            "window_seconds": value.get("limit_window_seconds"),
            "reset_at": value.get("reset_at"),
        }


    def write_snapshot(snapshot):
        os.makedirs(os.path.dirname(OUTPUT_PATH), exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".codex-usage-", dir=os.path.dirname(OUTPUT_PATH))
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(snapshot, f, indent=2, sort_keys=True)
                f.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, OUTPUT_PATH)
        except Exception:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass
            raise


    def status_snapshot(status, **extra):
        snapshot = {
            "status": status,
            "captured_at": int(time.time()),
        }
        snapshot.update(extra)
        return snapshot


    auth = Authenticator()
    auth_data = auth._read_auth_file()
    if not auth_data:
        write_snapshot(status_snapshot("missing_auth"))
        raise SystemExit(0)

    try:
        access_token = auth_data.get("access_token")
        if not access_token or auth._is_token_expired(auth_data, access_token):
            refresh_token = auth_data.get("refresh_token")
            if not refresh_token:
                write_snapshot(status_snapshot("missing_refresh_token"))
                raise SystemExit(0)
            access_token = auth._refresh_tokens(refresh_token)["access_token"]

        account_id = auth.get_account_id()
    except Exception as exc:
        write_snapshot(status_snapshot("auth_error", error=str(exc)))
        raise SystemExit(0)

    headers = {
        "Accept": "application/json",
        "Authorization": f"Bearer {access_token}",
        "User-Agent": os.environ.get("CHATGPT_USER_AGENT", "codex-cli"),
    }
    if account_id:
        headers["ChatGPT-Account-Id"] = account_id

    request = urllib.request.Request(USAGE_URL, headers=headers)

    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")[:1000]
        write_snapshot(
            status_snapshot(
                "http_error",
                http_status=exc.code,
                retry_after=exc.headers.get("retry-after"),
                error=body,
            )
        )
        raise SystemExit(0)
    except Exception as exc:
        write_snapshot(status_snapshot("fetch_error", error=str(exc)))
        raise SystemExit(0)

    rate_limit = payload.get("rate_limit") if isinstance(payload, dict) else None
    rate_limit = rate_limit if isinstance(rate_limit, dict) else {}

    write_snapshot(
        status_snapshot(
            "ok",
            plan_type=payload.get("plan_type"),
            five_hour=limit_window(rate_limit.get("primary_window")),
            weekly=limit_window(rate_limit.get("secondary_window")),
            credits=payload.get("credits"),
            rate_limit_reached_type=payload.get("rate_limit_reached_type"),
            additional_rate_limits=payload.get("additional_rate_limits"),
            raw=payload,
        )
    )
  '';

  localPostgresqlAfter = lib.optionals manageLocalPostgresql [
    "postgresql.service"
    "litellm-db-bootstrap.service"
  ];

  localPostgresqlRequires = lib.optionals manageLocalPostgresql [
    "postgresql.service"
    "litellm-db-bootstrap.service"
  ];

  commonServiceConfig = {
    User = "litellm";
    Group = "litellm";
    WorkingDirectory = stateDir;
    RuntimeDirectory = "litellm";
    RuntimeDirectoryMode = "0755";
    UMask = "0077";
    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
    ReadWritePaths = [ stateDir ];
  };

  litellmServiceConfig = commonServiceConfig // {
    EnvironmentFile = envFiles ++ [ databaseEnvFile ];
  };

  helperServiceConfig = commonServiceConfig // {
    EnvironmentFile = envFiles;
  };
in
lib.mkMerge [
  {
    users.groups.litellm = { };
    users.users.litellm = {
      isSystemUser = true;
      group = "litellm";
      home = stateDir;
      createHome = true;
    };

    systemd.tmpfiles.rules = [
      "d ${stateDir} 0700 litellm litellm -"
      "d ${chatgptTokenDir} 0700 litellm litellm -"
      "d ${migrationsDir} 0700 litellm litellm -"
      "d ${uiDir} 0700 litellm litellm -"
      "d ${tiktokenCacheDir} 0700 litellm litellm -"
    ];

    systemd.services.litellm-migrations = {
      description = "Run LiteLLM database migrations";
      after = [ "network-online.target" ] ++ localPostgresqlAfter;
      wants = [ "network-online.target" ];
      requires = localPostgresqlRequires;
      before = [ "litellm.service" ];
      requiredBy = [ "litellm.service" ];

      environment = commonEnvironment // {
        DISABLE_SCHEMA_UPDATE = "False";
      };

      unitConfig = {
        StartLimitIntervalSec = "60s";
        StartLimitBurst = 3;
      };

      serviceConfig = litellmServiceConfig // {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = [ "+${stateReadyScript}" ];
        # Migrations run once here with schema updates enabled. The main service
        # starts below with DISABLE_SCHEMA_UPDATE=True and only serves traffic.
        ExecStart = "${litellmPackage}/bin/litellm --host ${host} --port ${toString litellmPort} --config ${litellmConfig} --skip_server_startup --enforce_prisma_migration_check --use_v2_migration_resolver";
        TimeoutStartSec = "300s";
      };
    };

    systemd.services.litellm = {
      description = "LiteLLM gateway";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network-online.target"
        "litellm-migrations.service"
      ]
      ++ lib.optionals manageLocalPostgresql [ "postgresql.service" ];
      wants = [ "network-online.target" ];
      requires = [
        "litellm-migrations.service"
      ]
      ++ lib.optionals manageLocalPostgresql [ "postgresql.service" ];

      environment = commonEnvironment // {
        DISABLE_SCHEMA_UPDATE = "True";
      };

      unitConfig = {
        StartLimitIntervalSec = "60s";
        StartLimitBurst = 3;
      };

      serviceConfig =
        litellmServiceConfig
        // {
          ExecStartPre = [ "+${stateReadyScript}" ];
          ExecStart = "${litellmPackage}/libexec/litellm-nix/python ${litellmEntrypoint} --host ${host} --port ${toString litellmPort} --config ${litellmConfig}";
          Restart = "on-failure";
          RestartSec = "5s";
          TimeoutStartSec = "120s";
        }
        // lib.optionalAttrs requireChatgptAuth {
          ExecCondition = authReadyScript;
        };
    };
  }

  (lib.mkIf manageLocalPostgresql {
    systemd.services.litellm-db-bootstrap = {
      description = "Configure LiteLLM PostgreSQL credentials";
      after = [
        "postgresql.service"
        "postgresql-setup.service"
      ];
      wants = [ "postgresql-setup.service" ];
      requires = [ "postgresql.service" ];
      before = [ "litellm-migrations.service" ];
      requiredBy = [ "litellm-migrations.service" ];

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = dbBootstrapScript;
      };
    };
  })

  (lib.mkIf enableChatgptLogin {
    systemd.services.litellm-chatgpt-login = {
      description = "Authenticate LiteLLM with ChatGPT subscription";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = commonEnvironment;
      serviceConfig = helperServiceConfig // {
        Type = "oneshot";
        ExecStartPre = [ "+${stateReadyScript}" ];
        ExecStart = "${litellmPackage}/libexec/litellm-nix/python ${chatgptLoginScript}";
      };
    };
  })

  (lib.mkIf enableCodexUsage {
    systemd.services.litellm-codex-usage = {
      description = "Poll ChatGPT Codex usage for LiteLLM";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      environment = commonEnvironment;
      serviceConfig = helperServiceConfig // {
        Type = "oneshot";
        ExecStartPre = [ "+${stateReadyScript}" ];
        ExecStart = "${litellmPackage}/libexec/litellm-nix/python ${codexUsageScript}";
      };
    };

    systemd.timers.litellm-codex-usage = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitActiveSec = "15m";
        Persistent = true;
        Unit = "litellm-codex-usage.service";
      };
    };
  })
]
