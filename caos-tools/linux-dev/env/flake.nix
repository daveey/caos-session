{
  description = "CAOS Linux Python 3.12 + Node 22 + uv + ruff + git dev tool environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    caos.url = "github:softmax-universe/caos/01e8129b622ef4a18b0fd3df87d7366bd106c8ec";
  };

  outputs =
    { nixpkgs, ... }:
    let
      forSystem =
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          pyEnv = pkgs.python312.withPackages (ps: [
            ps.pytest
            ps.pyyaml
            ps.httpx
            ps.pydantic
          ]);
          workerRoot = pkgs.runCommand "linux-dev-worker-root" { } ''
            mkdir -p $out
            install -m 755 ${./worker} $out/worker
          '';
        in
        pkgs.dockerTools.buildLayeredImage {
          name = "linux-dev";
          tag = "latest";
          contents = [
            workerRoot
            pkgs.bash
            pkgs.coreutils
            pkgs.diffutils
            pkgs.gnugrep
            pkgs.gnused
            pkgs.gawk
            pkgs.gnupatch
            pkgs.gnumake
            pkgs.findutils
            pkgs.ripgrep
            pkgs.jq
            pkgs.git
            pkgs.curl
            pkgs.cacert
            pkgs.sqlite
            pkgs.postgresql_17
            pkgs.procps
            pkgs.which
            pkgs.gzip
            pkgs.gnutar
            pyEnv
            pkgs.uv
            pkgs.ruff
            pkgs.nodejs_22
          ];
          config = {
            Env = [
              "PATH=/bin"
              "HOME=/tmp"
              "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "NIX_SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "PYTHONDONTWRITEBYTECODE=1"
              "UV_CACHE_DIR=/tmp/uv-cache"
              "NPM_CONFIG_CACHE=/tmp/npm-cache"
            ];
          };
        };
    in
    {
      packages = builtins.listToAttrs (
        map
          (system: {
            name = system;
            value = {
              caosImage = forSystem system;
            };
          })
          [
            "x86_64-linux"
            "aarch64-linux"
          ]
      );
    };
}
