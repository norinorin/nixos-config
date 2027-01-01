{
  den.aspects.hotspot = {
    nixos = {
      pkgs,
      lib,
      ...
    }: let
      defaultGateway = "192.168.12.1";
      apInterface = "wlp8s0";
      useNoVirt = true;
      # set true if wlp8s0 is dedicated to the hotspot (stops NetworkManager interference
      # and scan MAC randomisation). Set false if you also join Wi-Fi networks with wlp8s0.
      # though create_ap sets it as unmanaged either way when it's running
      dedicatedApInterface = false;
      hotspotDns = "1.1.1.1,8.8.8.8";

      createApWrapper = pkgs.writeShellScriptBin "create_ap" ''
        set -euo pipefail

        gateway="${defaultGateway}"
        has_gateway=0
        has_dhcp_dns=0
        has_no_virt=0
        is_control_cmd=0

        if (( $# == 0 )); then
          is_control_cmd=1
        fi

        args=("$@")
        for ((i=0; i<''${#args[@]}; i++)); do
          case "''${args[i]}" in
            -g)
              has_gateway=1
              if (( i + 1 < ''${#args[@]} )); then
                gateway="''${args[i+1]}"
              fi
              ;;
            -g=*)
              has_gateway=1
              gateway="''${args[i]#-g=}"
              ;;
            --dhcp-dns|--dhcp-dns=*)
              has_dhcp_dns=1
              ;;
            --no-virt)
              has_no_virt=1
              ;;
            -h|--help|-v|--version|--stop|--list-running|--list-clients|--fix-unmanaged)
              is_control_cmd=1
              ;;
          esac
        done

        extra_args=()
        if (( !is_control_cmd )); then
          if (( !has_gateway )); then
            extra_args+=(-g "$gateway")
          fi
          if (( !has_dhcp_dns )) && [ "''${NO_VPN_BYPASS:-0}" != "1" ]; then
            extra_args+=(--dhcp-dns "${hotspotDns}")
          fi
          if [ "${lib.boolToString useNoVirt}" = "true" ] && (( !has_no_virt )) && [ "''${FORCE_VIRT:-0}" != "1" ]; then
            extra_args+=(--no-virt)
          fi
        fi

        subnet="''${gateway%.*}.0/24"

        if [ "$(id -u)" -eq 0 ] && (( !is_control_cmd )); then
          ${pkgs.iproute2}/bin/ip rule del from "$subnet" lookup main priority 10 2>/dev/null || true
          if [ "''${NO_VPN_BYPASS:-0}" != "1" ]; then
            ${pkgs.iproute2}/bin/ip rule add from "$subnet" lookup main priority 10
          fi
        fi

        exec ${pkgs.linux-wifi-hotspot}/bin/create_ap "''${extra_args[@]}" "$@"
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

      networking = {
        networkmanager.unmanaged = lib.optionals dedicatedApInterface [
          "interface-name:${apInterface}"
        ];

        firewall = {
          interfaces.${apInterface} = {
            allowedUDPPorts = [53 67];
            allowedTCPPorts = [53];
          };
          checkReversePath = "loose";
        };
      };
    };
  };
}
