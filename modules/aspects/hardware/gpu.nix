{den, ...}: {
  den.aspects.gpu = {
    includes = [den.aspects.chaotic];

    nixos = {pkgs, ...}: {
      environment.systemPackages = [
        pkgs.nvtop
      ];
    };

    provides.nvidiaHybrid = {
      nixos = {
        config,
        pkgs,
        lib,
        ...
      }: {
        # https://discourse.nixos.org/t/why-nixos-using-dgpu-instead-of-igpu/73973/2
        # dunno if this is still needed, but I'll just keep it here
        services.graphical-desktop.enable = true;

        boot.kernelParams = [
          "mem_sleep_default=deep"
        ];

        hardware = {
          nvidia = {
            open = true;
            powerManagement = {
              enable = true;
              finegrained = true;
            };
            prime = {
              offload.enable = true;
              offload.enableOffloadCmd = true;
              intelBusId = "PCI:0@0:2:0";
              nvidiaBusId = "PCI:1@0:0:0";
            };
            dynamicBoost.enable = true;
            package = pkgs.nvidia_cachyos;
          };
          graphics = {
            enable = true;
            enable32Bit = true;
            extraPackages = [pkgs.intel-media-driver];
          };
        };

        services.xserver.videoDrivers = ["nvidia"];

        environment.sessionVariables = {
          LIBVA_DRIVER_NAME = lib.mkDefault "nvidia";
        };
      };

      nixosOtg = {lib, ...}: {
        hardware.nvidia = {
          dynamicBoost.enable = lib.mkForce false;
        };

        environment.sessionVariables = {
          LIBVA_DRIVER_NAME = "iHD";
        };
      };
    };
  };

  # TODO: figure out an api for a multi-host setup
  den.aspects.gpu-optimisation = {
    provides.nvidia = {
      nixos = {
        lib,
        pkgs,
        config,
        ...
      }: let
        pythonEnv = pkgs.python3.withPackages (ps: [ps.nvidia-ml-py]);
        systemctlBin = "${pkgs.systemd}/bin/systemctl";
        # https://www.reddit.com/r/linux_gaming/comments/1fm17ea/comment/lo7mo09
        optimiseNvidiaScript = pkgs.writeScript "optimise-nvidia" ''
          #!${pythonEnv}/bin/python
          import subprocess
          import time
          from pynvml import *
          from ctypes import byref
          from pathlib import Path

          AC_ONLINE_PATH = Path("/sys/class/power_supply/ACAD/online")
          GPU_RUNTIME_STATUS = Path("/sys/bus/pci/devices/0000:01:00.0/power/runtime_status")
          CORE_OFFSET_AC_MHZ = 180   # 1965 @ 950mV
          CORE_OFFSET_BAT_MHZ = 180  # FIXME: haven't tested if stable on battery yet; adjust this later.
          MEM_OFFSET_AC_MHZ = 400    # +200MHz MSI Afterburner-equivalent
          MEM_OFFSET_BAT_MHZ = 0
          MAX_UPPER_CLOCK_AC_MHZ = 1965
          MAX_UPPER_CLOCK_BAT_MHZ = 1650

          def read_sysfs(path: Path) -> str | None:
              try:
                  return path.read_text().strip()
              except OSError:
                  return None

          def set_clock_offset(device, clock_type, offset_mhz, pstate=NVML_PSTATE_0):
              info = c_nvmlClockOffset_t()
              info.version = nvmlClockOffset_v1
              info.type = clock_type
              info.pstate = pstate
              info.clockOffsetMHz = offset_mhz
              nvmlDeviceSetClockOffsets(device, byref(info))

          def manage_powerd(enable: bool) -> None:
              action = "restart" if enable else "stop"
              if enable:
                  time.sleep(1)
              try:
                  result = subprocess.run(
                      ["${systemctlBin}", action, "nvidia-powerd.service"],
                      check=False,
                      capture_output=True,
                      text=True,
                      timeout=10,
                  )
                  if result.returncode != 0:
                      print(f"nvidia-powerd {action} failed ({result.returncode}): {result.stderr.strip()}")
              except (subprocess.TimeoutExpired, OSError) as exc:
                  print(f"nvidia-powerd {action} error: {exc}")

          on_ac = read_sysfs(AC_ONLINE_PATH) == "1"
          manage_powerd(on_ac)

          if not on_ac and read_sysfs(GPU_RUNTIME_STATUS) == "suspended":
              print("On battery and dGPU is suspended; skipping NVML wake.")
              raise SystemExit(0)

          core_offset = CORE_OFFSET_AC_MHZ if on_ac else CORE_OFFSET_BAT_MHZ
          mem_offset = MEM_OFFSET_AC_MHZ if on_ac else MEM_OFFSET_BAT_MHZ
          upper_clock = MAX_UPPER_CLOCK_AC_MHZ if on_ac else MAX_UPPER_CLOCK_BAT_MHZ
          print(f"Power state: {'AC' if on_ac else 'battery'} -> core +{core_offset}, mem +{mem_offset}, upper clock {upper_clock}")

          nvmlInit()

          try:
              device = nvmlDeviceGetHandleByIndex(0)
              nvmlDeviceSetGpuLockedClocks(device, 405, upper_clock)

              # not supported in my setup
              # nvmlDeviceSetPowerManagementLimit(device, 95000)

              set_clock_offset(device, NVML_CLOCK_GRAPHICS, core_offset)
              set_clock_offset(device, NVML_CLOCK_MEM, mem_offset)
          finally:
              nvmlShutdown()
        '';
        triggerCmd = "${systemctlBin} --no-block start optimise-nvidia.service";
        enableOptimise = config.systemd.services.optimise-nvidia.enable;
      in {
        systemd.services.optimise-nvidia = {
          enable = true;
          # FIXME: make this reusable; currently hardcoded to RTX 3050 Mobile Refresh
          description = "Optimise the first available Nvidia GPU device (undervolt + memory overclock)";
          wantedBy = ["multi-user.target"];
          after = ["systemd-modules-load.service" "nvidia-resume.service" "nvidia-powerd.service"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = false;
            # ignore failures
            ExecStart = ["-${optimiseNvidiaScript}"];
          };
        };

        services.udev.extraRules = lib.mkIf enableOptimise ''
          ACTION=="change", SUBSYSTEM=="power_supply", ENV{POWER_SUPPLY_NAME}=="ACAD", ENV{POWER_SUPPLY_TYPE}=="Mains", RUN+="${triggerCmd}"
        '';

        powerManagement.resumeCommands = lib.mkIf enableOptimise ''
          ${triggerCmd}
        '';

        specialisation.no-undervolt.configuration = {
          systemd.services.optimise-nvidia.enable = lib.mkForce false;
        };
      };
    };
  };
}
