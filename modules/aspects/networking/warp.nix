{
  den.aspects.warp = {
    nixos = {pkgs, ...}: {
      services.cloudflare-warp.enable = true;
      # is this hacky?
      systemd.services.warp-resolved-dns = {
        description = "Register CloudflareWARP DNS in systemd-resolved";
        bindsTo = ["sys-subsystem-net-devices-CloudflareWARP.device"];
        partOf = ["systemd-resolved.service"];
        after = [
          "sys-subsystem-net-devices-CloudflareWARP.device"
          "systemd-resolved.service"
        ];
        wantedBy = [
          "sys-subsystem-net-devices-CloudflareWARP.device"
          "systemd-resolved.service"
        ];
        unitConfig.ConditionPathExists = "/sys/class/net/CloudflareWARP";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = [
            "${pkgs.systemd}/bin/resolvectl dns CloudflareWARP 127.0.2.2 127.0.2.3"
            "${pkgs.systemd}/bin/resolvectl domain CloudflareWARP ~."
          ];
        };
      };
    };
  };
}
