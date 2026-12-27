{inputs, ...}: {
  flake-file.inputs.iets = {
    url = "github:numtide/iets";
  };

  den.aspects.iets = {
    nixos = {
      imports = [inputs.iets.nixosModules.default];
      iets.classic.enable = true;
      nix.settings = {
        extra-substituters = ["https://cache.numtide.com"];
        extra-trusted-public-keys = ["niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="];
      };
    };
  };
}
