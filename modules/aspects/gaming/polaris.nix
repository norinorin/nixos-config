{inputs, ...}: let
  polarisVersion = "1.5.0.2";

  polarisShared = pkgs: {
    enable = true;
    packageGamescope =
      inputs.polaris.packages.${pkgs.stdenv.hostPlatform.system}.gamescope-polaris;
    streamMode = "labwc";
  };
in {
  flake-file.inputs = {
    polaris.url = "git+https://github.com/papi-ux/polaris?ref=refs/tags/v${polarisVersion}&submodules=1";
  };

  den.aspects.polaris = {
    nixos = {
      lib,
      pkgs,
      ...
    }: {
      imports = [inputs.polaris.nixosModules.overlay inputs.polaris.nixosModules.polaris];

      nixpkgs.overlays = lib.mkAfter [
        (_final: prev: let
          polarisPkgs = import inputs.nixpkgs {
            inherit (prev.stdenv.hostPlatform) system;
            config =
              prev.config
              // {
                cudaSupport = true;
              };
            overlays = [inputs.polaris.overlays.default];
          };
        in {
          polaris-stream = polarisPkgs.polaris-stream.override {
            buildNpmPackage = let
              wrap = orig: args:
                orig (
                  if
                    builtins.isAttrs args
                    && (args.pname or "") == "polaris-stream-ui"
                  then
                    (builtins.removeAttrs args ["npmDepsHash"])
                    // {
                      npmDeps = polarisPkgs.importNpmLock {
                        npmRoot = args.src;
                      };
                      npmConfigHook = polarisPkgs.importNpmLock.npmConfigHook;
                    }
                  else args
                );
            in
              if builtins.isAttrs polarisPkgs.buildNpmPackage
              then polarisPkgs.buildNpmPackage // {__functor = _self: wrap polarisPkgs.buildNpmPackage;}
              else wrap polarisPkgs.buildNpmPackage;
          };
        })
      ];

      services.polaris =
        polarisShared pkgs
        // {
          users = ["nori"];
        };
    };

    provides.nori.homeManager = {pkgs, ...}: {
      imports = [inputs.polaris.homeModules.polaris];
      services.polaris = polarisShared pkgs;
    };
  };
}
