{inputs, ...}: let
  mkSunbird = pkgs: let
    pname = "sunbird";
    version = "gef01fa9";
    enableBufferingPatch = true;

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

    patchedAppDir =
      pkgs.runCommand "sunbird-patched" {
        nativeBuildInputs = [pkgs.python3];
      } ''
        cp -r ${appimageContents} $out
        chmod -R u+w $out

        python3 - "$out/usr/bin/discord-phoenix" <<'PY'
        import struct, sys

        path = sys.argv[1]
        with open(path, "r+b") as f:
            data = f.read()
            e_phoff = struct.unpack_from("<Q", data, 32)[0]
            e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)

            target_vma = 0x13c73109
            file_off = None
            for i in range(e_phnum):
                p_type, _, p_offset, p_vaddr, _, p_filesz, _, _ = struct.unpack_from(
                    "<IIQQQQQQ", data, e_phoff + i * e_phentsize
                )
                if p_type == 1 and p_vaddr <= target_vma < p_vaddr + p_filesz:
                    file_off = target_vma - p_vaddr + p_offset
                    break

            assert file_off is not None, f"Could not map VMA {hex(target_vma)} to file offset"
            orig = bytes.fromhex("0f84c1faffff")  # je 0x13c72bd0
            patch = bytes.fromhex("e9c2faffff90") # jmp 0x13c72bd0; nop
            assert data[file_off:file_off + 6] == orig, f"Unexpected bytes: {data[file_off:file_off + 6].hex()}"

            f.seek(file_off)
            f.write(patch)
        PY
      '';

    appDir =
      if enableBufferingPatch
      then patchedAppDir
      else appimageContents;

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
        p.libsoup_3
        p.glib-networking
        p.cacert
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
      export GST_PLUGIN_SCANNER="${pkgs.gst_all_1.gstreamer.out}/libexec/gstreamer-1.0/gst-plugin-scanner"
      export GIO_EXTRA_MODULES="${pkgs.glib-networking}/lib/gio/modules"
      export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"

      export LD_PRELOAD="${libphoenix}/lib/libphoenix.so''${LD_PRELOAD:+:$LD_PRELOAD}"
      exec ${appDir}/AppRun "$@"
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
  in
    sunbird;
in {
  flake-file.inputs.sunbird = {
    url = "github:sunbird-tools/sunbird";
    flake = false;
  };

  perSystem = {pkgs, ...}: {
    packages.sunbird = mkSunbird pkgs;
  };

  den.aspects.sunbird = {
    homeManager = {pkgs, ...}: {
      home.packages = [(mkSunbird pkgs)];
    };
  };
}
