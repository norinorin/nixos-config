{
  den,
  lib,
  ...
}: {
  den.aspects.toaster = {
    nixos = {pkgs, ...}: {
      imports = [./_hardware-configuration.nix];

      # make external monitor connectors persistent
      # this fixes a bug in niri where the context menu in firefox
      # is rendered offscreen (invisible) after the connector HDMI-A-5 (hybrid)
      # or HDMI-A-5 (dGPU only) gets reinitialised on dpms off/on (which happens
      # regularly on idle)
      boot.kernelParams = [
        "video=HDMI-A-5:e"
        "video=HDMI-A-1:e"
      ];

      virtualisation.vmVariant = {
        imports = [(den.provides.tty-autologin "nori").nixos];

        boot.loader.grub.enable = false;
        boot.zswap.enable = lib.mkForce false;
        boot.resumeDevice = lib.mkForce "";
        fileSystems."/".device = "/dev/fake";
        fileSystems."/".fsType = "auto";
        services.swapspace.enable = lib.mkForce false;
        swapDevices = lib.mkForce [];
      };

      environment.sessionVariables = {
        "__GL_VidHeapReuseRatio" = 0;
      };
    };

    includes = with den.aspects; [
      (den.batteries.user-aspects {users = ["nori"];})

      fonts
      theme
      multimedia
      specialisations

      gaming
      polaris

      # os
      audio
      audio._.denoiser
      boot
      hibernation
      virt
      x11
      ime
      fstrim
      journald
      earlyoom

      # desktop
      ly
      niri
      scroll
      noctalia
      noctalia._.niri
      noctalia._.scroll

      # hardware
      gpu
      gpu._.nvidiaHybrid
      hotspot
      input
      intel
      monitors
      sensors
      tablet
      gpu-optimisation._.nvidia
      tlp
      upower
      kanata

      # networking
      networking
      ssh
      zerotierone
      warp

      # security
      gnupg
      secureboot
      sops
    ];
  };
}
