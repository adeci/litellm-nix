# litellm-nix

Nix package and NixOS module for upstream LiteLLM.

This is integration work, not a LiteLLM fork. It builds LiteLLM with proxy
extras, Prisma 6, generated Prisma client, migrations, and UI assets, then runs
it as a normal NixOS service with mutable runtime state in `/var/lib/litellm`.

## Outputs

- `packages.<system>.litellm-nix`
- `packages.<system>.default`
- `nixosModules.default`
- `checks.x86_64-linux.litellm-vm`

Supported systems: `x86_64-linux`, `aarch64-linux`.

Keep this flake's own `nixpkgs` pin unless you deliberately want the consumer's
LiteLLM/prisma versions. The VM test validates the pinned combination.

## Minimal NixOS setup

```nix
{
  inputs.litellm-nix.url = "github:adeci/litellm-nix";
}
```

```nix
{ pkgs, self, ... }:
let
  yaml = pkgs.formats.yaml { };

  litellmConfig = yaml.generate "litellm-config.yaml" {
    model_list = [
      {
        model_name = "gpt-4o-mini";
        litellm_params = {
          model = "openai/gpt-4o-mini";
          api_key = "os.environ/OPENAI_API_KEY";
        };
      }
    ];

    general_settings = {
      master_key = "os.environ/LITELLM_MASTER_KEY";
      database_url = "os.environ/DATABASE_URL";
    };
  };
in
{
  imports = [ self.inputs.litellm-nix.nixosModules.default ];

  services.litellm-nix = {
    enable = true;
    configFile = litellmConfig;
    envFiles = [ "/run/secrets/litellm.env" ];
    databaseEnvFile = "/run/secrets/litellm-database.env";
  };
}
```

That is the module-level minimum: enable the service, pass a LiteLLM config,
load normal secrets, and load a database URL. The module is named
`services.litellm-nix` to avoid colliding with the upstream/nixpkgs
`services.litellm` module.

`envFiles` usually contain provider keys and LiteLLM secrets:

```sh
LITELLM_MASTER_KEY=sk-...
LITELLM_SALT_KEY=...
OPENAI_API_KEY=...
```

`databaseEnvFile` must contain:

```sh
DATABASE_URL=postgresql://litellm:<password>@127.0.0.1:5432/litellm
LITELLM_DATABASE_PASSWORD=<password>
```

## Local PostgreSQL example

`manageLocalPostgresql` defaults to `true`. It orders LiteLLM after PostgreSQL
and applies `LITELLM_DATABASE_PASSWORD` to the local `litellm` role.

```nix
{
  services.postgresql = {
    enable = true;
    ensureDatabases = [ "litellm" ];
    ensureUsers = [
      {
        name = "litellm";
        ensureDBOwnership = true;
      }
    ];
  };
}
```

## External PostgreSQL example

```nix
{
  services.litellm-nix = {
    enable = true;
    manageLocalPostgresql = false;
    configFile = litellmConfig;
    databaseEnvFile = "/run/secrets/litellm-database.env";
    envFiles = [ "/run/secrets/litellm.env" ];
  };
}
```

With external PostgreSQL, `databaseEnvFile` only needs `DATABASE_URL`.

## ChatGPT / Codex subscription helpers

These helpers are opt-in and unofficial. They use LiteLLM's ChatGPT integration
and OpenAI/ChatGPT web endpoints that are private, undocumented, and allowed to
change without notice. Expect breakage on LiteLLM or OpenAI changes; pin and
test before upgrading.

```nix
services.litellm-nix = {
  requireChatgptAuth = true;
  enableChatgptLogin = true;
  enableCodexUsage = true;
};
```

Create `auth.json` once:

```sh
sudo systemctl restart --no-block litellm-chatgpt-login.service
sudo journalctl -fu litellm-chatgpt-login.service
```

Complete the device-code flow, then start the proxy:

```sh
sudo systemctl start litellm.service
```

These helpers are disabled by default. `litellm-codex-usage` polls
`https://chatgpt.com/backend-api/wham/usage` and writes a local snapshot; it is
not part of LiteLLM's stable public API.

## Runtime model

- immutable package in `/nix/store`
- writable state in `stateDir` (`/var/lib/litellm` by default)
- Prisma client generated at build time
- migrations run in `litellm-migrations.service`
- main service runs with schema updates disabled
- UI assets are copied into writable `stateDir/ui`
- ChatGPT auth lives in `stateDir/chatgpt/auth.json`
- `NO_DOCS` and `NO_REDOC` default to `True`; override them with
  `extraEnvironment` if you want FastAPI docs

`host` defaults to `127.0.0.1`. If you bind LiteLLM to `0.0.0.0`, put it
behind your own firewall or reverse proxy ACLs and expose only the paths you
intend, for example `/v1/` for an OpenAI-compatible API.

## Pricing metadata

For model aliases, derive prices from the LiteLLM cost map bundled with the
pinned package instead of hardcoding literals. Example:

```nix
let
  litellmPackage = self.inputs.litellm-nix.packages.${pkgs.stdenv.hostPlatform.system}."litellm-nix";
  costMap = builtins.fromJSON (
    builtins.readFile "${litellmPackage.pythonPackage.src}/litellm/model_prices_and_context_window_backup.json"
  );
in
{
  model_info = {
    input_cost_per_token = costMap."gpt-5.5".input_cost_per_token;
    output_cost_per_token = costMap."gpt-5.5".output_cost_per_token;
    cache_read_input_token_cost = costMap."gpt-5.5".cache_read_input_token_cost;
  };
}
```

## Validation

```sh
nix build .#litellm-nix --no-link
nix build .#checks.x86_64-linux.litellm-vm --no-link
nix flake check --no-build
```

The VM test checks startup, migrations, Prisma schema health, writable UI state,
`/v1/models`, and an API-only nginx frontend.

## Patches

`nix/patches/` contains source patches needed for Nix/runtime integration. Patch
files are intentional: they keep upstream deltas small, reviewable, and easy to
drop or upstream later.

## License

MIT. See `LICENSE`.
