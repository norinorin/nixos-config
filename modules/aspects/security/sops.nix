{inputs, ...}: {
  flake-file.inputs.sops-nix = {
    url = "github:Mic92/sops-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.sops = {
    nixos = {pkgs, ...}: {
      imports = [inputs.sops-nix.nixosModules.sops];

      environment.systemPackages = [pkgs.sops pkgs.age];

      sops.defaultSopsFile = ../../../secrets/secrets.yaml;
      sops.age.sshKeyPaths = [];
      sops.age.keyFile = "/var/lib/sops-nix/key.txt";
      sops.age.generateKey = false;
    };

    provides.nori = {
      nixos = {config, ...}: {
        sops.secrets."openweather/key" = {owner = "nori";};
        sops.secrets."openweather/lat" = {owner = "nori";};
        sops.secrets."openweather/lon" = {owner = "nori";};

        sops.secrets."ssh/main" = {
          path = "/home/nori/.ssh/id_ed25519";
          owner = "nori";
          mode = "0400";
        };
        sops.secrets."ssh/school" = {
          path = "/home/nori/.ssh/gh-school";
          owner = "nori";
          mode = "0400";
        };

        sops.secrets."github/token" = {};
        sops.templates."nix-access-tokens.conf" = {
          content = ''
            access-tokens = github.com=${config.sops.placeholder."github/token"}
          '';
          owner = "nori";
          mode = "0400";
        };
        nix.extraOptions = ''
          !include ${config.sops.templates."nix-access-tokens.conf".path}
        '';
      };
    };
  };
}
