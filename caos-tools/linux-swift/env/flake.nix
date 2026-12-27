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
      # nixpkgs has only an old Swift. This is docker.io/library/swift:6.4.4 on Ubuntu.
      swift = pkgs.dockerTools.pullImage {
        imageName = "swift";
        imageDigest = "sha256:59c13ac6d7906b5e6ce9a8c2173c561ff8e21b9a0da3273a4953d880b3c89b1e";
        hash = "sha256-ViVbczepbNXlCP+67CbqYhknRJd7IEBG5bqd7xyKIHs=";
        finalImageName = "swift";
        finalImageTag = "6.4.4";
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
