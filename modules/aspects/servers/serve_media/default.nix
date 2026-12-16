{inputs, ...}: {
  perSystem = {pkgs, ...}: let
    pyEnv = pkgs.python3.withPackages (ps: [
      ps.coloredlogs
    ]);
  in {
    packages.serve_media = pkgs.writeShellScriptBin "serve_media" ''
      export PYTHONUNBUFFERED=1
      export PYTHONPATH="${inputs.anime_rpc}''${PYTHONPATH:+:$PYTHONPATH}"
      exec ${pyEnv}/bin/python3 ${./serve_media.py} "$@"
    '';
  };

  den.aspects.serve_media = {
    homeManager = {
      pkgs,
      config,
      ...
    }: {
      home.packages = [
        inputs.self.packages.${pkgs.stdenv.hostPlatform.system}.serve_media
      ];

      home.file."${config.dotfilesDirectory}/modules/aspects/servers/serve_media/pyrightconfig.json".text = builtins.toJSON {
        extraPaths = ["${inputs.anime_rpc}"];
        typeCheckingMode = "standard";
        reportMissingImports = "error";
        reportUnknownMemberType = "warning";
        reportUnknownArgumentType = "warning";
        reportUnknownVariableType = "warning";
        reportUnknownParameterType = "warning";
        reportAny = "none";
        reportExplicitAny = "none";
        reportUnnecessaryTypeIgnoreComment = "warning";
        reportIgnoreCommentWithoutRule = "warning";
      };
    };
  };
}
