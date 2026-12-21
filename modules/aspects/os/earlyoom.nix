{
  den.aspects.earlyoom = {
    nixos = {lib, ...}: let
      mkWrapped = name: "[.]?${name}(-wrap[a-z]*)?";
      avoidList = [
        "systemd"
        "dbus-daemon"
        "sshd"
        "ly"
        "niri(-session)?"
        "pipewire(-pulse)?"
        "wireplumber"
        "kanata"
        "nix-daemon"
        (mkWrapped "scroll")
        (mkWrapped "noctalia")
        (mkWrapped "firefox")
      ];
    in {
      services.earlyoom = {
        enable = true;
        freeMemThreshold = 5;
        freeMemKillThreshold = 3;
        freeSwapThreshold = 50;
        freeSwapKillThreshold = 25;
        reportInterval = 3600;
        enableNotifications = true;
        extraArgs = [
          "--avoid"
          "^(${lib.concatStringsSep "|" avoidList})$"
          "--prefer"
          "^(cc1plus|cc1|rustc|ld|lld|cargo|Isolated Web Co|Web Content)$"
        ];
      };
      systemd.oomd.enable = lib.mkForce false;
    };
  };
}
