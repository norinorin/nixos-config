{inputs, ...}: let
  channels = {
    stable = {
      inputName = "sunbird";
      branch = null;
      manifestUrl = "https://assets.sunbird.tools/discord.json";
      fallbackUrl = "https://update.sunbird.tools/discord.json";
      pname = "sunbird";
      desktopName = "Sunbird";
    };
    prerelease = {
      inputName = "sunbird-prerelease";
      branch = "prerelease";
      manifestUrl = "https://assets.sunbird.tools/prerelease/discord.json";
      fallbackUrl = null;
      pname = "sunbird-prerelease";
      desktopName = "Sunbird (Prerelease)";
    };
  };

  channelMeta =
    builtins.mapAttrs (_: cfg: {
      inherit (cfg) inputName manifestUrl fallbackUrl;
    })
    channels;

  mkSunbird = {
    pkgs,
    channel ? "stable",
    # haven't tested arm64 so...
    enableBufferingPatch ? pkgs.stdenv.hostPlatform.isx86_64,
    dotfilesDir ? null,
  }: let
    inherit (pkgs) lib;
    inherit (pkgs.stdenv) hostPlatform;

    cfg =
      channels.${channel}
      or (throw "Unknown sunbird channel: ${channel}");
    inherit (cfg) pname;
    sunbirdInput = inputs.${cfg.inputName};

    # no access to darwin atm so only linux packaging
    nixPlatforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    discordPlatforms =
      map (
        sys: let
          p = lib.systems.elaborate sys;
          key = "${p.parsed.kernel.name}-${p.parsed.cpu.name}";
          plat =
            if p.isLinux
            then "linux"
            else if p.isDarwin
            then "osx"
            else throw "Unsupported OS: ${sys}";
          arch =
            {
              x86_64 = "x64";
              aarch64 = "arm64";
            }.${
              p.parsed.cpu.name
            } or (throw "Unsupported CPU: ${p.parsed.cpu.name}");
        in "${key}:${plat}:${arch}"
      )
      nixPlatforms;
    platformKey = "${hostPlatform.parsed.kernel.name}-${hostPlatform.parsed.cpu.name}";

    allPins = lib.importJSON ./discord-pin.json;
    pins =
      allPins.${channel}
      or (throw "No ${channel} Discord pins found in discord-pin.json");
    pin =
      pins.${platformKey}
      or (throw "No ${channel} Discord pin found for ${platformKey} in discord-pin.json");
    inherit (pin) version;

    flakeStorePrefix = "${builtins.toString (inputs.self or ./.)}/";
    pinStoreStr = builtins.toString ./discord-pin.json;
    relPin =
      if lib.hasPrefix flakeStorePrefix pinStoreStr
      then lib.removePrefix flakeStorePrefix pinStoreStr
      else "";

    src = pkgs.fetchurl {
      inherit (pin) url sha256;
    };

    sunbirdRoot = "${sunbirdInput}";
    workspace = (lib.importTOML "${sunbirdRoot}/Cargo.toml").workspace;
    sunhookCrate =
      lib.findFirst (c: c.name == "sunhook-sys") null
      (lib.importTOML "${sunbirdRoot}/Cargo.lock").package;
    sunhook = builtins.fetchGit {
      url = workspace.dependencies.sunhook-sys.git;
      rev = lib.last (lib.splitString "#" sunhookCrate.source);
    };

    libphoenix = pkgs.rustPlatform.buildRustPackage {
      pname = "libphoenix";
      version = sunbirdInput.shortRev or workspace.package.version or "0-unstable";
      src = sunbirdInput;

      cargoDeps = pkgs.rustPlatform.importCargoLock {
        lockFile = "${sunbirdRoot}/Cargo.lock";
        allowBuiltinFetchGit = true;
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

      postUnpack = ''
        ln -s ${sunhook}/shadowhook shadowhook
      '';

      installPhase = ''
        runHook preInstall
        install -Dm755 target/*/release/lib*.so "$out/lib/libphoenix.so"
        runHook postInstall
      '';
    };

    discordUnpacked =
      pkgs.runCommand "discord-phoenix-${version}" {
        nativeBuildInputs = [
          pkgs.brotli
          pkgs.gnutar
        ];
      } ''
        mkdir -p "$out"
        brotli -dc ${src} | tar -xf - -C "$out" --strip-components=1 files
      '';

    discordBinCandidates = [
      "discord-phoenix"
      "DiscordDevelopment"
    ];

    patchedDiscord =
      pkgs.runCommand "discord-phoenix-${version}-patched" {
        nativeBuildInputs =
          [pkgs.patchelf]
          ++ lib.optional enableBufferingPatch pkgs.python3;
      } ''
        cp -r ${discordUnpacked} "$out"
        chmod -R u+w "$out"

        bin=""
        for name in ${lib.escapeShellArgs discordBinCandidates}; do
          if [ -f "$out/bin/$name" ]; then
            bin="$out/bin/$name"
            break
          fi
        done
        [ -n "$bin" ] || { echo "Discord executable not found in $out/bin" >&2; exit 1; }

        ${lib.optionalString enableBufferingPatch ''
          # FIXME: remove this once discord fixes it
          python3 - "$bin" <<'PY'
          import re, struct, sys

          path = sys.argv[1]
          with open(path, "r+b") as f:
              data = f.read()
              e_phoff, e_shoff = struct.unpack_from("<QQ", data, 32)
              e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHHHH", data, 54)

              loads = [
                  (p[2], p[3], p[5])
                  for i in range(e_phnum)
                  if (p := struct.unpack_from("<IIQQQQQQ", data, e_phoff + i * e_phentsize))[0] == 1
              ]

              shstr_off = struct.unpack_from("<Q", data, e_shoff + e_shstrndx * e_shentsize + 24)[0]
              text_vma = text_off = text_sz = None
              for i in range(e_shnum):
                  sh_name, _, _, sh_addr, sh_off, sh_size = struct.unpack_from("<IIQQQQ", data, e_shoff + i * e_shentsize)
                  if data[shstr_off + sh_name:data.find(b"\x00", shstr_off + sh_name)] == b".text":
                      text_vma, text_off, text_sz = sh_addr, sh_off, sh_size
                      break
              assert text_vma is not None, "Could not find .text section"

              needle = b"video: GStreamer has no http(s) source plugin (souphttpsrc)"
              str_off = data.find(needle)
              assert str_off != -1, (
                  "souphttpsrc warning string not found; Discord may have fixed this upstream. "
                  "Try building with enableBufferingPatch = false."
              )
              str_vma = next(str_off - off + vaddr for off, vaddr, sz in loads if off <= str_off < off + sz)

              text = data[text_off:text_off + text_sz]
              leas = [
                  text_vma + m.start()
                  for m in re.finditer(b"[\x48\x4c]\x8d[\x05\x0d\x15\x1d\x25\x2d\x35\x3d]", text)
                  if text_vma + m.start() + 7 + struct.unpack_from("<i", text, m.start() + 3)[0] == str_vma
              ]
              assert leas, "No LEA to souphttpsrc string found"

              patches = []
              for lea_vma in leas:
                  win_start = max(0, lea_vma - text_vma - 0x70)
                  candidates = [
                      (win_start + m.start(), struct.unpack_from("<i", text, win_start + m.start() + 2)[0])
                      for m in re.finditer(b"\x0f\x84", text[win_start:lea_vma - text_vma])
                      if struct.unpack_from("<i", text, win_start + m.start() + 2)[0] < 0
                  ]
                  if len(candidates) == 1:
                      patches.append(candidates[0])

              assert len(patches) >= 1, (
                  f"Found {len(leas)} LEA(s) to souphttpsrc ({[hex(v) for v in leas]}), "
                  "but none had a unique backward je in the preceding 0x70 bytes"
              )

              for j, disp in patches:
                  patch = struct.pack("<Bi", 0xe9, disp + 1) + b"\x90"
                  print(f"Patching {path} at VMA {hex(text_vma + j)}: {text[j:j + 6].hex()} -> {patch.hex()}")
                  f.seek(text_off + j)
                  f.write(patch)
          PY
        ''}

        patchelf --add-rpath "${libphoenix}/lib" --add-needed libphoenix.so "$bin"
      '';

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

    iconName = "tools.sunbird.Sunbird";

    sunbirdIcon = pkgs.writeText "${iconName}.svg" ''
      <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120">
        <rect x="4" y="4" width="112" height="112" rx="26" fill="#2b2d31"/>
        <circle cx="74" cy="36" r="17" fill="#f2b04e"/>
        <path d="M16 82 C 35 56, 52 56, 63 74 C 74 56, 91 54, 105 66" fill="none" stroke="#f2f2f0" stroke-width="9" stroke-linecap="round" stroke-linejoin="round"/>
      </svg>
    '';

    commonDesktopAttrs = {
      icon = iconName;
      terminal = false;
      categories = [
        "Network"
        "InstantMessaging"
      ];
    };

    desktopItem = pkgs.makeDesktopItem (commonDesktopAttrs
      // {
        name = pname;
        inherit (cfg) desktopName;
        comment = "Discord Phoenix with ${cfg.desktopName}";
        exec = "${pname} %U";
        mimeTypes = ["x-scheme-handler/discord"];
      });

    discordDesktopItem = pkgs.makeDesktopItem (commonDesktopAttrs
      // {
        name = "com.discord.libdiscord";
        desktopName = "Discord";
        comment = "Discord Phoenix with ${cfg.desktopName}";
        exec = "${pname} %U";
        startupWMClass = "com.discord.libdiscord";
        noDisplay = true;
        mimeTypes = ["x-scheme-handler/discord"];
      });

    gateDesktopItem = pkgs.makeDesktopItem (commonDesktopAttrs
      // {
        name = "${pname}-gate-only";
        desktopName = "${cfg.desktopName} (access gate only)";
        comment = "Discord Phoenix past the access gate, without plugins";
        exec = "${pname} --no-runtime %U";
      });

    wrapper = pkgs.writeShellScript "sunbird-wrapper" ''
      while [ "''${1:-}" = "--no-runtime" ] || [ "''${1:-}" = "--gate-only" ]; do
        export SUNBIRD_GATE_ONLY=1
        shift
      done

      export LIBVA_DRIVERS_PATH="/run/opengl-driver/lib/dri"
      export GST_PLUGIN_SYSTEM_PATH_1_0="${lib.makeSearchPathOutput "lib" "lib/gstreamer-1.0" gstPlugins}"
      export GST_PLUGIN_SCANNER="${pkgs.gst_all_1.gstreamer.out}/libexec/gstreamer-1.0/gst-plugin-scanner"
      export GIO_EXTRA_MODULES="${pkgs.glib-networking}/lib/gio/modules"
      export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"

      bin=""
      for name in ${lib.escapeShellArgs discordBinCandidates}; do
        if [ -x "${patchedDiscord}/bin/$name" ]; then
          bin="${patchedDiscord}/bin/$name"
          break
        fi
      done
      [ -n "$bin" ] || { echo "Discord executable not found in ${patchedDiscord}/bin" >&2; exit 1; }

      exec "$bin" "$@"
    '';

    updateScript = pkgs.writeShellApplication {
      name = "update-sunbird";
      runtimeInputs = [
        pkgs.curl
        pkgs.git
        pkgs.jq
        pkgs.nix
      ];
      text = ''
        rel_pin=${lib.escapeShellArg relPin}
        configured_dir=${lib.escapeShellArg (
          if dotfilesDir != null
          then dotfilesDir
          else ""
        )}
        channels_json=${lib.escapeShellArg (builtins.toJSON channelMeta)}

        find_flake_root() {
          if [ -n "$configured_dir" ]; then
            printf '%s\n' "$configured_dir"
            return
          fi
          if [ -n "''${NH_FLAKE:-}" ] && [ -f "$NH_FLAKE/flake.nix" ]; then
            printf '%s\n' "$NH_FLAKE"
            return
          fi
          dir="$PWD"
          while [ "$dir" != "/" ]; do
            if [ -f "$dir/flake.nix" ]; then
              printf '%s\n' "$dir"
              return
            fi
            dir=$(dirname "$dir")
          done
        }

        flake_dir="$(find_flake_root)"

        if [ -n "''${1:-}" ]; then
          pin_file="$1"
        elif [ -n "$rel_pin" ] && [ -n "$flake_dir" ]; then
          pin_file="$flake_dir/$rel_pin"
        else
          pin_file="./discord-pin.json"
        fi

        if [ ! -d "$(dirname "$pin_file")" ]; then
          echo "Target directory does not exist: $(dirname "$pin_file")" >&2
          echo "Pass the target pin path explicitly: update-sunbird /path/to/discord-pin.json" >&2
          exit 1
        fi

        requested_channel="''${SUNBIRD_CHANNEL:-all}"
        discord_channel="''${DISCORD_CHANNEL:-}"
        case "''${FORCE_INPUT_UPDATE:-0}" in
          1|true|TRUE|yes|YES) force_input_update=1 ;;
          0|false|FALSE|no|NO) force_input_update=0 ;;
          *)
            echo "Invalid FORCE_INPUT_UPDATE value: ''${FORCE_INPUT_UPDATE:-} (expected 0/1, false/true, or no/yes)" >&2
            exit 1
            ;;
        esac

        if [ "$requested_channel" = "all" ]; then
          if [ -n "$discord_channel" ]; then
            echo "Set SUNBIRD_CHANNEL to a single channel when using DISCORD_CHANNEL." >&2
            exit 1
          fi
          mapfile -t selected_channels < <(printf '%s\n' "$channels_json" | jq -r 'keys[]')
        else
          if ! printf '%s\n' "$channels_json" | jq -e --arg c "$requested_channel" 'has($c)' >/dev/null; then
            echo "Unknown SUNBIRD_CHANNEL: $requested_channel" >&2
            exit 1
          fi
          selected_channels=("$requested_channel")
        fi

        existing_pins='{}'
        if [ -f "$pin_file" ]; then
          existing_pins=$(jq -c --argjson valid "$channels_json" '
            with_entries(select(.key as $k | $valid | has($k)))
          ' "$pin_file")
        fi

        updated_pins="$existing_pins"
        inputs_to_update=()
        pins_changed=0

        for ch in "''${selected_channels[@]}"; do
          input_name=$(printf '%s\n' "$channels_json" | jq -r --arg c "$ch" '.[$c].inputName')
          manifest_url=$(printf '%s\n' "$channels_json" | jq -r --arg c "$ch" '.[$c].manifestUrl')
          fallback_url=$(printf '%s\n' "$channels_json" | jq -r --arg c "$ch" '.[$c].fallbackUrl // ""')

          if [ -n "$discord_channel" ]; then
            echo "[$ch] Fetching Discord '$discord_channel' manifests from updates.discord.com..."
            ch_pins='{}'
            for pair in ${lib.escapeShellArgs discordPlatforms}; do
              IFS=':' read -r key plat arch <<< "$pair"
              url="https://updates.discord.com/distributions/phoenix/manifests/latest?platform=$plat&arch=$arch&channel=$discord_channel"
              if manifest=$(curl -fsSL "$url" 2>/dev/null); then
                entry=$(printf '%s\n' "$manifest" | jq -e '
                  .full
                  | {
                      version: (.host_version | map(tostring) | join(".")),
                      url: .url,
                      sha256: .package_sha256
                    }
                  | select(.version != "" and .url != null and .sha256 != null)
                ') || continue
                ch_pins=$(printf '%s\n' "$ch_pins" | jq --arg k "$key" --argjson v "$entry" '. + {($k): $v}')
              fi
            done
            printf '%s\n' "$ch_pins" | jq -e 'length > 0' >/dev/null
          else
            echo "[$ch] Fetching Discord pins from $manifest_url..."
            if [ -n "$fallback_url" ]; then
              json=$(curl -fsSL "$manifest_url" || curl -fsSL "$fallback_url")
            else
              json=$(curl -fsSL "$manifest_url")
            fi

            ch_pins=$(printf '%s\n' "$json" | jq -e '
              (.distros // .)
              | with_entries(
                  select(.value | type == "object" and .version != null and .url != null and .sha256 != null)
                  | .value |= {version, url, sha256}
                )
              | select(length > 0)
            ')
          fi

          old_ch_pins=$(printf '%s\n' "$existing_pins" | jq -cS --arg c "$ch" '.[$c] // null')
          new_ch_pins=$(printf '%s\n' "$ch_pins" | jq -cS '.')
          updated_pins=$(printf '%s\n' "$updated_pins" | jq --arg c "$ch" --argjson p "$ch_pins" '. + {($c): $p}')

          if [ "$new_ch_pins" != "$old_ch_pins" ]; then
            echo "[$ch] Pin changed; will update flake input '$input_name'."
            pins_changed=1
            inputs_to_update+=("$input_name")
          elif [ "$force_input_update" = "1" ]; then
            echo "[$ch] Pin unchanged, but FORCE_INPUT_UPDATE is set; will update flake input '$input_name'."
            inputs_to_update+=("$input_name")
          else
            echo "[$ch] Pin unchanged; skipping flake input '$input_name'."
          fi
        done

        if [ "$pins_changed" = "1" ] || [ ! -f "$pin_file" ]; then
          printf '%s\n' "$updated_pins" | jq -S '.' > "$pin_file"
          echo "Wrote $pin_file (channels: ''${selected_channels[*]})"

          if [ -n "$flake_dir" ] && git -C "$flake_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            git -C "$flake_dir" add -N "$pin_file" 2>/dev/null || true
          fi
        fi

        if [ "''${#inputs_to_update[@]}" -gt 0 ] && [ -n "$flake_dir" ] && [ -f "$flake_dir/flake.nix" ]; then
          nix flake update "''${inputs_to_update[@]}" --flake "$flake_dir"
        elif [ "''${#inputs_to_update[@]}" -eq 0 ]; then
          echo "No flake inputs to update."
        fi
      '';
    };
  in
    assert lib.assertMsg hostPlatform.isLinux "sunbird only packaged for Linux";
      pkgs.buildFHSEnv (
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
            mkdir -p "$out/share/applications"
            cp ${desktopItem}/share/applications/* "$out/share/applications/"
            cp ${discordDesktopItem}/share/applications/* "$out/share/applications/"
            cp ${gateDesktopItem}/share/applications/* "$out/share/applications/"

            if [ -d "${discordUnpacked}/share/icons" ]; then
              cp -r "${discordUnpacked}/share/icons" "$out/share/"
              chmod -R u+w "$out/share/icons"
            fi

            install -Dm644 ${sunbirdIcon} "$out/share/icons/hicolor/scalable/apps/${iconName}.svg"
          '';

          passthru = {
            inherit libphoenix discordUnpacked updateScript;
          };

          meta = {
            description = "Discord Phoenix preloaded with the Sunbird runtime (${channel})";
            platforms = nixPlatforms;
            mainProgram = pname;
          };
        }
      );
in {
  flake-file.inputs = builtins.listToAttrs (
    map (name: let
      cfg = channels.${name};
    in {
      name = cfg.inputName;
      value = {
        url = "github:sunbird-tools/sunbird${
          if cfg.branch != null
          then "/${cfg.branch}"
          else ""
        }";
        flake = false;
      };
    }) (builtins.attrNames channels)
  );

  perSystem = {pkgs, ...}: let
    built =
      builtins.mapAttrs (channel: _:
        mkSunbird {
          inherit pkgs channel;
        })
      channels;
  in {
    packages =
      (pkgs.lib.mapAttrs' (_: pkg: {
          name = pkg.pname;
          value = pkg;
        })
        built)
      // {
        update-sunbird = built.stable.passthru.updateScript;
      };
  };

  den.aspects.sunbird = {
    homeManager = {
      pkgs,
      config,
      ...
    }: let
      sunbird = mkSunbird {
        inherit pkgs;
        channel = "prerelease";
        enableBufferingPatch = true;
        dotfilesDir = config.dotfilesDirectory or null;
      };
    in {
      home.packages = [
        sunbird
        sunbird.passthru.updateScript
      ];
    };
  };
}
