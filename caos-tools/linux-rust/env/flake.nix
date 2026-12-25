{
  description = "CAOS Linux Rust build environment: rustup, C toolchain and the programs of linux-dev";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    caos.url = "github:softmax-universe/daveey-caos/e6de7eaad7f25b361ab712f38e9947d8b01b8d15";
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
          programs = [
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
            # rustup, not a fixed toolchain: every repository names its own.
            pkgs.rustup
            pkgs.stdenv.cc
            pkgs.cmake
            pkgs.ninja
            pkgs.perl
            pkgs.pkg-config
          ];
          workerRoot = pkgs.runCommand "linux-rust-worker-root" { } ''
            mkdir -p $out
            install -m 755 ${./worker} $out/worker
          '';
          # Packages from PyPI and npm carry ready-made programs that name the usual
          # Linux loader (ruff in a .venv, Playwright's node). nix-ld stands there and
          # starts them with the libraries below; programs from nixpkgs don't use it.
          loader = pkgs.stdenv.cc.bintools.dynamicLinker;
          usualLoader = {
            x86_64-linux = "/lib64/ld-linux-x86-64.so.2";
            aarch64-linux = "/lib/ld-linux-aarch64.so.1";
          }.${system};
          loaderRoot = pkgs.runCommand "linux-rust-loader" { } ''
            mkdir -p "$out/$(dirname ${usualLoader})"
            ln -s ${pkgs.nix-ld}/libexec/nix-ld "$out${usualLoader}"
          '';
          # Tests and programs start others by their usual Linux paths, such as
          # /usr/bin/env, /usr/bin/python3 and /usr/bin/install.
          usrBin = pkgs.runCommand "linux-rust-usr-bin" { } ''
            mkdir -p $out/usr/bin
            for program in ${pkgs.lib.concatMapStringsSep " " (p: "${pkgs.lib.getBin p}/bin/*") programs}; do
              ln -sfn "/bin/''${program##*/}" $out/usr/bin/
            done
          '';
        in
        pkgs.dockerTools.buildLayeredImage {
          name = "linux-rust";
          tag = "latest";
          contents = [
            workerRoot
            loaderRoot
            usrBin
            pkgs.cacert
          ]
          ++ programs;
          config = {
            Env = [
              "PATH=/bin"
              "HOME=/tmp"
              "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "NIX_SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              "NIX_LD=${loader}"
              "NIX_LD_LIBRARY_PATH=${pkgs.lib.makeLibraryPath [ pkgs.stdenv.cc.cc pkgs.zlib ]}"
              "PYTHONDONTWRITEBYTECODE=1"
              "UV_CACHE_DIR=/tmp/uv-cache"
              "NPM_CONFIG_CACHE=/tmp/npm-cache"
              "CARGO_HOME=/tmp/cargo"
              "RUSTUP_HOME=/tmp/rustup"
              # A machine has 16 cores for 8 jobs.
              "CARGO_BUILD_JOBS=8"
              "CC=gcc"
              # The builder stays after a call (builder.py). Under pressure it leaves
              # once it has been idle for as long as a cold build takes.
              "CAOS_RESIDENT=1"
              "CAOS_RESIDENT_IDLE_SECS=180"
              "CAOS_RESIDENT_MAX_SECS=43200"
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
