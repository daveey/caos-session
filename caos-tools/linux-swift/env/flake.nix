{
  description = "CAOS Linux Swift build environment: swift.org's own image and the programs that tests use";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    caos.url = "github:softmax-universe/daveey-caos/e6de7eaad7f25b361ab712f38e9947d8b01b8d15";
  };

  outputs =
    { nixpkgs, ... }:
    let
      pkgs = import nixpkgs { system = "x86_64-linux"; };
      # Match the Apple Swift 6.3.2 interfaces in MacOSX26.5.sdk (Ubuntu 24.04).
      swift = pkgs.dockerTools.pullImage {
        imageName = "swift";
        imageDigest = "sha256:d02671b53bebdf3be9dd82f51d2912d462fc9a017535272a266480c016e27f07";
        hash = "sha256-d+mw0MRm8H/HCuRoytD2TFZBIs8QtHdZLa1UF3hXB1c=";
        finalImageName = "swift";
        finalImageTag = "6.3.2";
      };
      programs = [
        pkgs.bash
        pkgs.coreutils
        pkgs.diffutils
        pkgs.findutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.gnused
        pkgs.gnumake
        pkgs.gnutar
        pkgs.gzip
        pkgs.zstd
        pkgs.xz
        pkgs.llvm
        pkgs.procps
        pkgs.which
        pkgs.curl
        pkgs.jq
        pkgs.ripgrep
        pkgs.python312
      ];
      # In Ubuntu /bin is a link to usr/bin, but the layer that Chaos adds makes it a
      # directory. So /bin gets programs of its own here. Only /bin: a /lib or /etc from
      # nixpkgs would hide Ubuntu's.
      root = pkgs.runCommand "linux-swift-root" { } ''
        mkdir -p $out/bin $out/usr/bin
        for program in ${pkgs.lib.concatMapStringsSep " " (p: "${pkgs.lib.getBin p}/bin/*") programs}; do
          ln -sfn "$program" $out/bin/
        done
        # Programs that Ubuntu's image lacks, by their usual paths.
        for program in curl jq python3 rg; do ln -s "/bin/$program" $out/usr/bin/; done
        # clang's -use-ld=lld searches next to /usr/bin/clang. Use upstream LLVM,
        # not the Swift distribution's Linux-only linker. No toolset linker.path.
        ln -s ${pkgs.lld}/bin/ld64.lld $out/usr/bin/ld64.lld
        # SwiftPM's Linux build engine calls the librarian with ar's `crs` syntax,
        # even for Darwin. llvm-ar understands Mach-O; direct libtool callers keep
        # the full Darwin interface (including -filelist and deterministic mode).
        rm $out/bin/llvm-libtool-darwin
        cat > $out/bin/llvm-libtool-darwin <<'END'
        #!${pkgs.bash}/bin/bash
        case "$1" in
          -*) exec ${pkgs.llvm}/bin/llvm-libtool-darwin "$@" ;;
          *) exec ${pkgs.llvm}/bin/llvm-ar "$@" ;;
        esac
        END
        chmod 755 $out/bin/llvm-libtool-darwin
        mkdir -p $out/share/darwin-builtins
        cp ${pkgs.llvmPackages.compiler-rt.src}/compiler-rt/lib/builtins/os_version_check.c \
          $out/share/darwin-builtins/os_version_check.c
        install -m 755 ${./worker} $out/worker
      '';
    in
    {
      packages.x86_64-linux.caosImage = pkgs.dockerTools.buildLayeredImage {
        name = "linux-swift";
        tag = "latest";
        fromImage = swift;
        contents = [ root ];
        config.Env = [
          # Ubuntu's programs first: the compiler and its linker come from there.
          "PATH=/usr/bin:/bin"
          "HOME=/tmp"
          "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
          "GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
          "PYTHONDONTWRITEBYTECODE=1"
          # SwiftPM's downloads, which the builder keeps between calls (builder.py).
          "XDG_CACHE_HOME=/tmp/swiftpm-cache"
          # The builder stays after a call. A job that finds no place may take its place
          # once it has been idle this long, as in linux-rust.
          "CAOS_RESIDENT=1"
          "CAOS_RESIDENT_IDLE_SECS=900"
          "CAOS_RESIDENT_MAX_SECS=43200"
        ];
      };
    };
}
