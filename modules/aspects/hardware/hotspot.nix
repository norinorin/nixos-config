{
  den.aspects.hotspot = {
    nixos = {pkgs, ...}: let
      createApWrapper = pkgs.writeShellScriptBin "create_ap" ''
        set -euo pipefail

        gateway="192.168.12.1"
        args=("$@")
        for ((i=0; i<''${#args[@]}; i++)); do
          case "''${args[i]}" in
            -g)
              if (( i + 1 < ''${#args[@]} )); then
                gateway="''${args[i+1]}"
              fi
              ;;
            -g=*)
              gateway="''${args[i]#-g=}"
              ;;
          esac
        done

        subnet="''${gateway%.*}.0/24"

        if [ "$(id -u)" -eq 0 ]; then
          ${pkgs.iproute2}/bin/ip rule del from "$subnet" lookup main priority 100 2>/dev/null || true
          if [ "''${NO_VPN_BYPASS:-0}" != "1" ]; then
            ${pkgs.iproute2}/bin/ip rule add from "$subnet" lookup main priority 100
          fi
        fi

        exec ${pkgs.linux-wifi-hotspot}/bin/create_ap "$@"
      '';

      createApWrapped = pkgs.symlinkJoin {
        name = "linux-wifi-hotspot-wrapped";
        paths = [
          createApWrapper
          pkgs.linux-wifi-hotspot
        ];
        postBuild = ''
          ln -s "${pkgs.linux-wifi-hotspot}/bin/create_ap" "$out/bin/create_ap-unwrapped"
        '';
      };
    in {
      environment.systemPackages = with pkgs; [
        createApWrapped
        haveged
      ];
    };
  };
}
