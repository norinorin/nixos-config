{den, ...}: {
  den.aspects.multimedia = {
    includes = [
      den.aspects.obs
      den.aspects.mpv
      # den.aspects.winapps
      den.aspects.tricat
    ];

    nixos = {pkgs, ...}: {
      environment.systemPackages = with pkgs; [
        qbittorrent
        audacity
        yt-dlp
        ffmpeg-full
        scrcpy
        calibre
        libreoffice
        pinta
        kdePackages.kdenlive
        gimp
        obsidian
      ];
    };

    provides.to-users.homeManager = {
      pkgs,
      inputs,
      ...
    }: {
      home.activation.limitSpotifyCache = ''
        PREFS_HOME="$HOME/.config/spotify/prefs"
        TARGET_SIZE="storage.size=1024"

        mkdir -p "$(dirname "$PREFS_HOME")"
        touch "$PREFS_HOME"

        if grep -q '^storage.size=' "$PREFS_HOME"; then
          sed -i "s/^storage.size=.*/$TARGET_SIZE/" "$PREFS_HOME"
        else
          echo "$TARGET_SIZE" >> "$PREFS_HOME"
        fi
      '';

      home.packages = with pkgs; [
        (
          # from https://github.com/oskardotglobal/.dotfiles/blob/722192203254d842f5a55b4d28267876ab7cdeae/overlays/spotx.nix
          pkgs.spotify.overrideAttrs (old: let
            spotx = pkgs.fetchurl {
              url = "https://raw.githubusercontent.com/SpotX-Official/SpotX-Bash/a68b29fd9dafcff4dfc2fb95362de86330e658bb/spotx.sh";
              hash = "sha256-V8ayXlqL8vLaM3+5pz2l/5RPoTmu3UJidA6z91Lo/Yk=";
            };
          in {
            nativeBuildInputs =
              old.nativeBuildInputs
              ++ (with pkgs; [
                util-linux
                perl
                unzip
                zip
                curl
              ]);

            unpackPhase =
              builtins.replaceStrings
              ["runHook postUnpack"]
              [
                ''
                  patchShebangs --build ${spotx}
                  runHook postUnpack
                ''
              ]
              old.unpackPhase;

            installPhase =
              builtins.replaceStrings
              ["runHook postInstall"]
              [
                ''
                  bash ${spotx} -f -P "$out/share/spotify"
                  runHook postInstall
                ''
              ]
              old.installPhase;
          })
        )
      ];
    };
  };
}
