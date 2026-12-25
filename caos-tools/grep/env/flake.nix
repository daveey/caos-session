{
  description = "ripgrep over one tree, for caos-tools/grep";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    caos.url = "github:softmax-universe/caos/01e8129b622ef4a18b0fd3df87d7366bd106c8ec";
  };

  outputs =
    { nixpkgs, ... }:
    let
      image =
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        pkgs.dockerTools.buildLayeredImage {
          name = "grep";
          tag = "latest";
          contents = [
            (pkgs.runCommand "grep-worker-root" { } "install -Dm 755 ${./worker} $out/worker")
            pkgs.bash
            pkgs.coreutils
            pkgs.ripgrep
          ];
          config.Env = [
            "PATH=/bin"
            "HOME=/tmp"
          ];
        };
    in
    {
      packages = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ] (system: {
        caosImage = image system;
      });
    };
}
