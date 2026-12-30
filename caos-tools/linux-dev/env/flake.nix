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
          # The Chromium, headless shell and video encoder of nixpkgs' Playwright. worker.sh
          # puts them where Playwright looks, so that version downloads nothing.
          # nixpkgs' Chromium starts with a font configuration without fonts, unless
          # FONTCONFIG_FILE is set. Tests start browsers with an environment of their own, so
          # the image's configuration is built in instead.
          playwright = pkgs.callPackage "${pkgs.path}/pkgs/development/web/playwright/driver.nix" {
            makeFontsConf = _: "/etc/fonts/fonts.conf";
          };
          browsers = playwright.playwright-core.selectBrowsers {
            withFirefox = false;
            withWebkit = false;
          };
          # Chromium's own sandbox needs user namespaces, which a job doesn't have. Playwright
          # starts it without; this is for programs that start it themselves.
          chromiumNoSandbox = pkgs.writeShellScriptBin "chromium-no-sandbox" ''
            for chrome in ${browsers}/chromium-*/chrome-linux*/chrome; do
              exec "$chrome" --no-sandbox "$@"
            done
          '';
          # Single programs of packages that would collide with others here: util-linux with
          # coreutils and procps (kill, uptime), and glibc and binutils bring much that no
          # job needs. Tests use setsid to leave a process group and flock to lock a file.
          singlePrograms = pkgs.runCommand "linux-dev-single-programs" { } ''
            mkdir -p $out/bin
            ln -s ${pkgs.lib.getBin pkgs.util-linux}/bin/{setsid,flock} $out/bin/
            ln -s ${pkgs.lib.getBin pkgs.openssh}/bin/ssh-keygen $out/bin/
            ln -s ${pkgs.lib.getBin pkgs.glibc}/bin/ldd $out/bin/
            ln -s ${pkgs.lib.getBin pkgs.binutils-unwrapped}/bin/strings $out/bin/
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
            pkgs.ffmpeg-headless
            pkgs.xvfb-run
            chromiumNoSandbox
          ];
          # What a Chromium that Playwright downloads loads: other versions of Playwright
          # want their own build.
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
          # What Blender as a Python module (PyPI `bpy`) loads besides the browser libraries,
          # also without a display.
          blenderLibraries = [
            pkgs.libice
            pkgs.libsm
          ];
          # nix-ld's libraries, where it looks when NIX_LD and NIX_LD_LIBRARY_PATH aren't set:
          # tests start servers and browsers with an environment of their own.
          loaderLibraries = pkgs.buildEnv {
            name = "linux-dev-loader-libraries";
            paths = map pkgs.lib.getLib (
              [ pkgs.stdenv.cc.cc pkgs.zlib ] ++ browserLibraries ++ blenderLibraries
            );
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
          chromeDirectory =
            {
              x86_64-linux = "chrome-linux64";
              aarch64-linux = "chrome-linux-arm64";
            }.${system};
          chromiumRevision = playwright.playwright-core.browsersJSON.chromium.revision;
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
              # What worker.sh links into PLAYWRIGHT_BROWSERS_PATH, which stays writable
              # for the builds of other versions.
              "LINUX_DEV_BROWSERS=${browsers}"
              "PLAYWRIGHT_BROWSERS_PATH=/tmp/.cache/ms-playwright"
              # Installing an npm or PyPI package downloads no browser.
              "PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1"
              # Installing another version's browser keeps the linked ones.
              "PLAYWRIGHT_SKIP_BROWSER_GC=1"
              # For `executablePath`; Playwright doesn't read it by itself.
              "PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=${browsers}/chromium-${chromiumRevision}/${chromeDirectory}/chrome"
              # xvfb-run otherwise sets a configuration of its own, without our fonts.
              "FONTCONFIG_FILE=/etc/fonts/fonts.conf"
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
              # worker.sh), also where xdist counts all of the machine's.
              "PYTEST_XDIST_AUTO_NUM_WORKERS=8"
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
