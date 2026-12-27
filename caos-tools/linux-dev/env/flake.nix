{
  description = "CAOS Linux Python 3.12 + Node 22 + uv + ruff + git + browser libraries dev tool environment";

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
            ps.pytest-xdist
            ps.pyyaml
            ps.httpx
            ps.pydantic
          ]);
          # Chromium's own sandbox needs user namespaces, which a job doesn't have. Playwright
          # starts it without; this is for programs that start it themselves.
          chromiumNoSandbox = pkgs.writeShellScriptBin "chromium-no-sandbox" ''
            browsers="''${PLAYWRIGHT_BROWSERS_PATH:-/tmp/ms-playwright}"
            chrome="$(printf '%s\n' "$browsers"/chromium-*/chrome-linux*/chrome | sort -V | tail -n 1)"
            if [ ! -x "$chrome" ]; then
              echo "chromium-no-sandbox: no Chromium in $browsers: run \`npx playwright install chromium\` first" >&2
              exit 127
            fi
            exec "$chrome" --no-sandbox "$@"
          '';
          # Tests use these to leave a process group and to lock a file. The rest of
          # util-linux would collide with coreutils and procps (kill, uptime).
          fromUtilLinux = pkgs.runCommand "linux-dev-util-linux" { } ''
            mkdir -p $out/bin
            ln -s ${pkgs.lib.getBin pkgs.util-linux}/bin/{setsid,flock} $out/bin/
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
            fromUtilLinux
            pkgs.gzip
            pkgs.gnutar
            pyEnv
            pkgs.uv
            pkgs.ruff
            pkgs.nodejs_22
            pkgs.ffmpeg-headless
            pkgs.xvfb-run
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
            name = "linux-dev-loader-libraries";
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
          workerRoot = pkgs.runCommand "linux-dev-worker-root" { } ''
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
          loaderRoot = pkgs.runCommand "linux-dev-loader" { } ''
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
          usrBin = pkgs.runCommand "linux-dev-usr-bin" { } ''
            mkdir -p $out/usr/bin
            for program in ${pkgs.lib.concatMapStringsSep " " (p: "${pkgs.lib.getBin p}/bin/*") programs}; do
              ln -sfn "/bin/''${program##*/}" $out/usr/bin/
            done
          '';
        in
        pkgs.dockerTools.buildLayeredImage {
          name = "linux-dev";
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
              # Compiled parts of PyPI packages (numpy) in the image's own Python: nix-ld
              # doesn't start that one.
              "LD_LIBRARY_PATH=${pkgs.lib.makeLibraryPath [ pkgs.stdenv.cc.cc pkgs.zlib ]}"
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
              # `pytest -n auto` starts as many workers as a command gets processors (see
              # builder.py), also where xdist counts all of the machine's.
              "PYTEST_XDIST_AUTO_NUM_WORKERS=8"
              "UV_CACHE_DIR=/tmp/uv-cache"
              "NPM_CONFIG_CACHE=/tmp/npm-cache"
              "PLAYWRIGHT_BROWSERS_PATH=/tmp/ms-playwright"
              # A link into the cache would let a change in one .venv reach every later one.
              "UV_LINK_MODE=copy"
              # A slot stays after a call (builder.py). A job that finds no place may take
              # its place once it has been idle this long.
              "CAOS_RESIDENT=1"
              "CAOS_RESIDENT_IDLE_SECS=300"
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
