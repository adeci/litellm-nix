{
  description = "Nix package and NixOS module for LiteLLM";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      pkgsFor = forAllSystems (system: import nixpkgs { inherit system; });
      treefmtEval = forAllSystems (system: treefmt-nix.lib.evalModule pkgsFor.${system} ./treefmt.nix);
      formattingChecks = forAllSystems (system: {
        formatting = treefmtEval.${system}.config.build.check self;
      });
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor.${system};
          litellmNix =
            (pkgs.callPackage ./nix/package.nix {
              prisma = pkgs.prisma_6;
              prisma-engines = pkgs.prisma-engines_6;
            }).overrideAttrs
              (oldAttrs: {
                passthru = (oldAttrs.passthru or { }) // {
                  tests = nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
                    litellm-vm = self.checks.${system}.litellm-vm;
                  };
                };
              });
        in
        {
          "litellm-nix" = litellmNix;
          default = litellmNix;
        }
      );

      nixosModules.default = import ./nix/module.nix { inherit self; };

      checks = formattingChecks // {
        x86_64-linux = formattingChecks.x86_64-linux // {
          litellm-vm = pkgsFor.x86_64-linux.testers.nixosTest (
            import ./nix/tests/litellm-vm.nix {
              pkgs = pkgsFor.x86_64-linux;
              litellmPackage = self.packages.x86_64-linux."litellm-nix";
              litellmModule = self.nixosModules.default;
            }
          );
        };
      };

      formatter = forAllSystems (system: treefmtEval.${system}.config.build.wrapper);
    };
}
