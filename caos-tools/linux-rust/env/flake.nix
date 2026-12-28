{
  description = "CAOS Linux Rust build environment: rustup, C toolchain, the programs of linux-dev and its browser libraries";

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
            ps.pytest-xdist
          ]);
          # gcc with mold as its `ld`, inside nixpkgs' wrapper, which gives a program the
          # paths of the /nix/store libraries it links. mold-unwrapped: pkgs.mold is itself
          # such a wrapper.
          moldCc = pkgs.stdenv.cc.override {
            bintools = pkgs.stdenv.cc.bintools.overrideAttrs {
              ld = "${pkgs.mold-unwrapped}/bin/ld.mold";
            };
          };
          # Since 1.90, rustc on x86_64 asks `cc` for the lld of its own toolchain
          # (`-B<toolchain>/.../gcc-ld -fuse-ld=lld`), which would pass `ld` by. This `cc`
          # drops both. A link whose arguments rustc puts in an @file stays with lld.
          ccWithMold = pkgs.runCommand "linux-rust-cc" { } ''
            mkdir -p $out/bin
            ln -s ${moldCc}/bin/* $out/bin/
            rm $out/bin/cc
            cat > $out/bin/cc <<'END'
            #!${pkgs.bash}/bin/bash
            own_lld=
            for arg; do
              if [[ "$arg" = -B*/lib/rustlib/*/bin/gcc-ld ]]; then own_lld=yes; fi
            done
            if [ -n "$own_lld" ]; then
              args=()
              for arg; do
                case "$arg" in
                  -B*/lib/rustlib/*/bin/gcc-ld | -fuse-ld=lld) ;;
                  *) args+=("$arg") ;;
                esac
              done
              set -- "''${args[@]}"
            fi
            exec ${moldCc}/bin/cc "$@"
            END
            chmod +x $out/bin/cc
          '';
          # Chromium's own sandbox needs user namespaces, which a job doesn't have. Playwright
          # starts it without; this is for programs that start it themselves.
          chromiumNoSandbox = pkgs.writeShellScriptBin "chromium-no-sandbox" ''
            browsers="''${PLAYWRIGHT_BROWSERS_PATH:-/tmp/.cache/ms-playwright}"
            chrome="$(printf '%s\n' "$browsers"/chromium-*/chrome-linux*/chrome | sort -V | tail -n 1)"
            if [ ! -x "$chrome" ]; then
              echo "chromium-no-sandbox: no Chromium in $browsers: run \`npx playwright install chromium\` first" >&2
              exit 127
            fi
            exec "$chrome" --no-sandbox "$@"
          '';
          # Single programs of packages that would collide with others here: util-linux with
          # coreutils and procps (kill, uptime), and glibc and binutils bring much that no
          # job needs. Tests use setsid to leave a process group and flock to lock a file.
          singlePrograms = pkgs.runCommand "linux-rust-single-programs" { } ''
            mkdir -p $out/bin
            ln -s ${pkgs.lib.getBin pkgs.util-linux}/bin/{setsid,flock} $out/bin/
            ln -s ${pkgs.lib.getBin pkgs.openssh}/bin/ssh-keygen $out/bin/
            ln -s ${pkgs.lib.getBin pkgs.glibc}/bin/ldd $out/bin/
          '';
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
            singlePrograms
            pkgs.gzip
            pkgs.zip
            pkgs.unzip
            pkgs.gnutar
            pyEnv
            pkgs.uv
            pkgs.ruff
            pkgs.nodejs_22
            # rustup, not a fixed toolchain: every repository names its own.
            pkgs.rustup
            pkgs.cargo-nextest
            ccWithMold
            pkgs.cmake
            pkgs.ninja
            pkgs.perl
            pkgs.pkg-config
            chromiumNoSandbox
          ];
          # What Playwright's own Chromium loads. The browser itself isn't here: each
          # version of Playwright wants its own build and downloads it.
          browserLibraries = [
            pkgs.alsa-lib
            pkgs.at-spi2-core
            pkgs.cairo
            pkgs.cups.lib
            pkgs.dbus.lib
            pkgs.expat
            pkgs.fontconfig.lib
            pkgs.freetype
            pkgs.glib
            pkgs.libdrm
            pkgs.libgbm
            pkgs.libGL
            pkgs.libx11
            pkgs.libxcb
            pkgs.libxcomposite
            pkgs.libxcursor
            pkgs.libxdamage
            pkgs.libxext
            pkgs.libxfixes
            pkgs.libxi
            pkgs.libxkbcommon
            pkgs.libxrandr
            pkgs.libxrender
            pkgs.nspr
            pkgs.nss
            pkgs.pango
            pkgs.systemdLibs
          ];
          # nix-ld's libraries, where it looks when NIX_LD and NIX_LD_LIBRARY_PATH aren't set:
          # tests start servers and browsers with an environment of their own.
          loaderLibraries = pkgs.buildEnv {
            name = "linux-rust-loader-libraries";
            paths = map pkgs.lib.getLib ([ pkgs.stdenv.cc.cc pkgs.zlib ] ++ browserLibraries);
            pathsToLink = [ "/lib" ];
            ignoreCollisions = true;
          };
          fonts = pkgs.makeFontsConf {
            fontDirectories = [
              pkgs.dejavu_fonts.minimal
              pkgs.liberation_ttf
              pkgs.noto-fonts-color-emoji
              pkgs.wqy_zenhei
            ];
          };
          # Liberation has the widths of Arial, Times and Courier, so pages wrap as they do on
          # a Mac. The usual first choice, DejaVu, is wider. conf.d has the names that
          # Liberation stands in for.
          fontsLikeMac = pkgs.writeText "fonts.conf" ''
            <?xml version="1.0"?>
            <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
            <fontconfig>
              <match><test name="family"><string>sans-serif</string><string>sans</string></test>
                <edit name="family" mode="prepend" binding="strong"><string>Liberation Sans</string></edit></match>
              <match><test name="family"><string>serif</string></test>
                <edit name="family" mode="prepend" binding="strong"><string>Liberation Serif</string></edit></match>
              <match><test name="family"><string>monospace</string></test>
                <edit name="family" mode="prepend" binding="strong"><string>Liberation Mono</string></edit></match>
              <include>${fonts}</include>
              <include>${pkgs.fontconfig.out}/etc/fonts/conf.d</include>
            </fontconfig>
          '';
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
            libraries="$out/run/current-system/sw/share/nix-ld/lib"
            mkdir -p "$libraries" "$out/etc/fonts"
            ln -s ${loaderLibraries}/lib/* "$libraries/"
            ln -s ${loader} "$libraries/ld.so"
            ln -s ${fontsLikeMac} "$out/etc/fonts/fonts.conf"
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
              # Where nix-ld looks anyway; commands may copy it to LD_LIBRARY_PATH.
              "NIX_LD_LIBRARY_PATH=/run/current-system/sw/share/nix-ld/lib"
              "CHROMIUM_PATH=/bin/chromium-no-sandbox"
              # Playwright looks for apt's packages and names no build for this system.
              "PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=1"
              "PLAYWRIGHT_HOST_PLATFORM_OVERRIDE=${
                {
                  x86_64-linux = "ubuntu24.04-x64";
                  aarch64-linux = "ubuntu24.04-arm64";
                }.${system}
              }"
              "PYTHONDONTWRITEBYTECODE=1"
              "UV_CACHE_DIR=/tmp/uv-cache"
              "NPM_CONFIG_CACHE=/tmp/npm-cache"
              "CARGO_HOME=/tmp/cargo"
              "RUSTUP_HOME=/tmp/rustup"
              # A machine has 16 cores for 10 jobs.
              "CARGO_BUILD_JOBS=8"
              "PYTEST_XDIST_AUTO_NUM_WORKERS=8" # `pytest -n auto`, likewise
              "CC=gcc"
              # The builder stays after a call (builder.py). A job that finds no place
              # may take its place once it has been idle this long: longer than the usual
              # pause between two calls of one agent, as a cold build takes 4 to 5 minutes.
              "CAOS_RESIDENT=1"
              "CAOS_RESIDENT_IDLE_SECS=900"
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
