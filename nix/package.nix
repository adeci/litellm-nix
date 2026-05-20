{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  prisma,
  prisma-engines,
  nodejs,
  openssl,
}:
let
  pythonPackages = python3.pkgs;

  prismaRuntimeEnv = {
    PRISMA_VERSION = prisma.version;
    # Prisma Client Python validates the engine git hash reported by the Node Prisma CLI.
    # This matches Prisma 6.19.3 / prisma-engines_6 6.19.3; update it with those pins.
    PRISMA_EXPECTED_ENGINE_VERSION = "c2990dca591cba766e3b7ef5d9e8a84796e47ab7";
    PRISMA_SCHEMA_ENGINE_BINARY = "${prisma-engines}/bin/schema-engine";
    PRISMA_QUERY_ENGINE_BINARY = "${prisma-engines}/bin/query-engine";
    PRISMA_QUERY_ENGINE_LIBRARY = "${prisma-engines}/lib/libquery_engine.node";
    PRISMA_INTROSPECTION_ENGINE_BINARY = "${prisma-engines}/bin/introspection-engine";
    PRISMA_FMT_BINARY = "${prisma-engines}/bin/prisma-fmt";
  };

  prismaRuntimePath = lib.makeBinPath [
    prisma
    prisma-engines
    nodejs
    openssl
  ];

  prismaPython = pythonPackages.prisma.overridePythonAttrs (oldAttrs: {
    patches = (oldAttrs.patches or [ ]) ++ [ ./patches/prisma-generator-writable.patch ];
  });

  litellmPython = pythonPackages.litellm.overridePythonAttrs (oldAttrs: {
    nativeBuildInputs = (oldAttrs.nativeBuildInputs or [ ]) ++ [
      prisma
      prisma-engines
      nodejs
      prismaPython
    ];

    dependencies =
      (oldAttrs.dependencies or [ ])
      ++ (oldAttrs.optional-dependencies.proxy or [ ])
      ++ (lib.filter (pkg: (pkg.pname or null) != "prisma") (
        oldAttrs.optional-dependencies.extra_proxy or [ ]
      ))
      ++ [
        pythonPackages.grpcio
        pythonPackages.nodeenv
        pythonPackages.prometheus-client
        pythonPackages.tomlkit
        pythonPackages.typing-extensions
      ];

    pythonRelaxDeps = (oldAttrs.pythonRelaxDeps or [ ]) ++ [ "grpcio" ];

    patches = (oldAttrs.patches or [ ]) ++ [
      ./patches/proxy-extras-writable-migrations.patch
      ./patches/responses-health-check-input.patch
    ];

    postPatch = (oldAttrs.postPatch or "") + ''
      substituteInPlace litellm/proxy/schema.prisma \
        --replace-fail '  provider = "prisma-client-py"' \
        $'  provider = "prisma-client-py"\n  output = "../../prisma"'
    '';

    postInstall = (oldAttrs.postInstall or "") + ''
      export HOME="$TMPDIR"
      export PATH=${prismaPython}/bin:${prismaRuntimePath}:$PATH
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg value}") prismaRuntimeEnv
      )}

      site_packages="$out/${pythonPackages.python.sitePackages}"
      source_root="$(pwd)"
      workdir="$TMPDIR/litellm-nix-prisma"
      schema="$site_packages/litellm/proxy/schema.prisma"
      build_schema="$workdir/litellm-schema.prisma"
      generated_prisma="$workdir/generated-prisma"

      chmod -R u+w "$site_packages"
      rm -rf "$workdir"
      install -d -m 0700 "$workdir"
      cp "$schema" "$build_schema"
      chmod u+w "$build_schema"
      rm -rf "$generated_prisma"
      install -d -m 0777 "$generated_prisma"
      substituteInPlace "$build_schema" \
        --replace-fail 'output = "../../prisma"' \
        "output = \"$generated_prisma\""
      ${prisma}/bin/prisma generate --schema "$build_schema"
      rm -rf "$site_packages/prisma"
      cp -a "$generated_prisma" "$site_packages/prisma"
      chmod -R u+rwX "$site_packages/prisma"

      extras_src="$source_root/litellm-proxy-extras/litellm_proxy_extras"
      test -d "$extras_src"
      cp -a "$extras_src" "$site_packages/"
      cp "$schema" "$site_packages/litellm_proxy_extras/schema.prisma"
      chmod -R u+rwX "$site_packages/litellm_proxy_extras"
    '';

    pythonImportsCheck = (oldAttrs.pythonImportsCheck or [ ]) ++ [
      "litellm_proxy_extras"
      "prisma"
    ];
  });

  pythonEnv = python3.withPackages (_: [ litellmPython ]);
in
stdenvNoCC.mkDerivation {
  pname = "litellm-nix";
  inherit (litellmPython) version;

  dontUnpack = true;
  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin $out/libexec/litellm-nix

    makeWrapper ${pythonEnv}/bin/litellm $out/bin/litellm \
      --prefix PATH : ${lib.escapeShellArg prismaRuntimePath} \
      ${lib.concatStringsSep " \\\n      " (
        lib.mapAttrsToList (
          name: value: "--set-default ${name} ${lib.escapeShellArg value}"
        ) prismaRuntimeEnv
      )}

    makeWrapper ${pythonEnv}/bin/python $out/libexec/litellm-nix/python \
      --prefix PATH : ${lib.escapeShellArg prismaRuntimePath} \
      ${lib.concatStringsSep " \\\n      " (
        lib.mapAttrsToList (
          name: value: "--set-default ${name} ${lib.escapeShellArg value}"
        ) prismaRuntimeEnv
      )}

    makeWrapper ${prisma}/bin/prisma $out/libexec/litellm-nix/prisma \
      --prefix PATH : ${lib.escapeShellArg prismaRuntimePath} \
      ${lib.concatStringsSep " \\\n      " (
        lib.mapAttrsToList (
          name: value: "--set-default ${name} ${lib.escapeShellArg value}"
        ) prismaRuntimeEnv
      )}

    runHook postInstall
  '';

  passthru = {
    python = pythonEnv;
    pythonPackage = litellmPython;
    inherit prismaRuntimeEnv;
  };

  meta = litellmPython.meta // {
    mainProgram = "litellm";
    description = "Nix-packaged LiteLLM proxy with DB/proxy extras and Prisma client";
    maintainers = [
      {
        name = "adeci";
        email = "alex.decious@gmail.com";
        github = "adeci";
      }
    ];
  };
}
