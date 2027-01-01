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

        sops.secrets."steamgriddb/key" = {owner = "nori";};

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

      homeManager = {
        osConfig,
        lib,
        pkgs,
        ...
      }: let
        secretPath = osConfig.sops.secrets."steamgriddb/key".path;
        heroicPath = ["defaultSettings" "steamGridDbApiKey"];

        syncSteamGridKey = pkgs.writeShellApplication {
          name = "sync-steamgriddb-key";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gawk
            pkgs.gnugrep
            pkgs.jq
          ];
          text = ''
            umask 077
            key="$(tr -d '\r\n' < ${lib.escapeShellArg secretPath})"
            test -n "$key"

            polaris_conf="$HOME/.config/polaris/polaris.conf"
            install -d -m 700 "$(dirname "$polaris_conf")"
            touch "$polaris_conf"
            chmod 600 "$polaris_conf"

            tmp="$(mktemp "$polaris_conf.XXXXXX")"
            if grep -qE '^[[:space:]]*steamgriddb_api_key[[:space:]]*=' "$polaris_conf"; then
              KEY="$key" awk '
                /^[[:space:]]*steamgriddb_api_key[[:space:]]*=/ {
                  print "steamgriddb_api_key = " ENVIRON["KEY"]
                  next
                }
                { print }
              ' "$polaris_conf" > "$tmp"
            else
              cat "$polaris_conf" > "$tmp"
              if [ -s "$tmp" ]; then
                printf '\n' >> "$tmp"
              fi
              printf 'steamgriddb_api_key = %s\n' "$key" >> "$tmp"
            fi
            chmod 600 "$tmp"
            mv "$tmp" "$polaris_conf"

            heroic_path=${lib.escapeShellArg (builtins.toJSON heroicPath)}
            if [ "$heroic_path" != "[]" ]; then
              heroic_conf="$HOME/.config/heroic/config.json"
              install -d -m 700 "$(dirname "$heroic_conf")"
              tmp="$(mktemp "$heroic_conf.XXXXXX")"
              if [ -f "$heroic_conf" ]; then
                jq --arg k "$key" --argjson p "$heroic_path" 'setpath($p; $k)' "$heroic_conf" > "$tmp"
              else
                jq -n --arg k "$key" --argjson p "$heroic_path" 'setpath($p; $k)' > "$tmp"
              fi
              chmod 600 "$tmp"
              mv "$tmp" "$heroic_conf"
            fi
          '';
        };
      in {
        systemd.user.services.sync-steamgriddb-key = {
          Unit = {
            Description = "Inject SteamGridDB API key into Polaris and Heroic configs";
            Before = ["polaris.service"];
          };
          Service = {
            Type = "oneshot";
            ExecStart = "${syncSteamGridKey}/bin/sync-steamgriddb-key";
            RemainAfterExit = true;
          };
          Install.WantedBy = ["default.target"];
        };
      };
    };
  };
}
