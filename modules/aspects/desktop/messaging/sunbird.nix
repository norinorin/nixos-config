{inputs, ...}: {
  flake-file.inputs.sunbird = {
    url = "github:sunbird-tools/sunbird";
    flake = false;
  };

  den.aspects.sunbird = {
    homeManager = {pkgs, ...}: let
      pname = "sunbird";
      version = "gef01fa9";

      src = pkgs.fetchurl {
        url = "https://dl.redeem.saarland/desktop/${version}/linux-x64.AppImage";
        sha256 = "7e7680a32883220320924fa1b086624b41de2303f8e218d21f86723fc916d359";
      };

      cargoLockData = builtins.fromTOML (builtins.readFile "${inputs.sunbird}/Cargo.lock");
      sunhookPkg = pkgs.lib.findFirst (p: p.name == "sunhook-sys") null cargoLockData.package;
      sunhookRev = pkgs.lib.last (pkgs.lib.splitString "#" sunhookPkg.source);
      sunhookHash = "sha256-DDl7wkC1p04rqQ14dV9cfcIkygufzZWEA+T9m1i9TBU=";

      sunhook = pkgs.fetchFromGitHub {
        owner = "sunbird-tools";
        repo = "sunhook";
        rev = sunhookRev;
        fetchSubmodules = true;
        hash = sunhookHash;
      };

      libphoenix = pkgs.rustPlatform.buildRustPackage {
        pname = "libphoenix";
        version = inputs.sunbird.shortRev or "0-unstable";
        src = inputs.sunbird;
        cargoLock = {
          lockFile = "${inputs.sunbird}/Cargo.lock";
          outputHashes = {
            "sunhook-sys-0.1.0" = sunhookHash;
          };
        };
        buildAndTestSubdir = "crates/loader";
        cargoBuildFlags = ["--lib"];
        doCheck = false;

        nativeBuildInputs = [
          pkgs.pkg-config
          pkgs.cmake
          pkgs.clang
          pkgs.rustPlatform.bindgenHook
        ];

        buildInputs = [
          pkgs.sqlite
        ];

        preBuild = ''
          ln -s ${sunhook}/shadowhook "$NIX_BUILD_TOP/shadowhook"
        '';

        installPhase = ''
          runHook preInstall
          install -Dm755 target/*/release/lib*.so "$out/lib/libphoenix.so"
          runHook postInstall
        '';
      };

      appimageContents = pkgs.appimageTools.extract {
        inherit pname version src;
      };

      gstPlugins = with pkgs.gst_all_1; [
        gstreamer
        gst-plugins-base
        gst-plugins-good
        gst-plugins-bad
        gst-plugins-ugly
        gst-libav
      ];

      extraLibs = p:
        [
          p.libva
          p.vulkan-loader
          p.wayland
          p.libxkbcommon
          p.libglvnd
        ]
        ++ gstPlugins;

      desktopItem = pkgs.makeDesktopItem {
        name = "sunbird";
        desktopName = "Sunbird";
        comment = "Discord Phoenix with Sunbird";
        exec = "sunbird %U";
        icon = "sunbird";
        terminal = false;
        categories = [
          "Network"
          "InstantMessaging"
        ];
        mimeTypes = ["x-scheme-handler/discord"];
      };

      wrapper = pkgs.writeShellScript "sunbird-wrapper" ''
        while [ "''${1:-}" = "--no-runtime" ] || [ "''${1:-}" = "--gate-only" ]; do
          export SUNBIRD_GATE_ONLY=1
          shift
        done

        export LIBVA_DRIVERS_PATH="/run/opengl-driver/lib/dri"
        export GST_PLUGIN_SYSTEM_PATH_1_0="${pkgs.lib.makeSearchPathOutput "lib" "lib/gstreamer-1.0" gstPlugins}"

        export LD_PRELOAD="${libphoenix}/lib/libphoenix.so''${LD_PRELOAD:+:$LD_PRELOAD}"
        exec ${appimageContents}/AppRun "$@"
      '';

      sunbird = pkgs.buildFHSEnv (
        pkgs.appimageTools.defaultFhsEnvArgs
        // {
          name = pname;
          inherit pname version;

          targetPkgs = p:
            (pkgs.appimageTools.defaultFhsEnvArgs.targetPkgs p)
            ++ (extraLibs p);

          multiPkgs = p:
            (pkgs.appimageTools.defaultFhsEnvArgs.multiPkgs p)
            ++ (extraLibs p);

          runScript = wrapper;

          extraInstallCommands = ''
            mkdir -p $out/share/applications
            cp ${desktopItem}/share/applications/* $out/share/applications/

            if [ -e "${appimageContents}/.DirIcon" ]; then
              install -Dm444 "${appimageContents}/.DirIcon" "$out/share/icons/hicolor/256x256/apps/sunbird.png"
            fi
          '';

          meta = {
            description = "Discord Phoenix preloaded with the Sunbird runtime";
            platforms = ["x86_64-linux"];
            mainProgram = "sunbird";
          };
        }
      );
    in {
      home.packages = [sunbird];
    };
  };
}
