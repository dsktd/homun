{
  description = "Claude Code isolated in a podman container, driven from the host";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      forAllSystems = f: nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ]
        (system: f nixpkgs.legacyPackages.${system});

      claude-ns = pkgs: pkgs.stdenv.mkDerivation {
        pname = "claude-ns";
        version = "0.1.0";
        src = ./ns;
        nativeBuildInputs = [ pkgs.zig.hook ];
        meta.mainProgram = "claude-ns";
      };

      deps = pkgs: with pkgs; [ nushell wl-clipboard xdg-dbus-proxy just git gh (claude-ns pkgs) (homund pkgs) (neomoon-term pkgs) (neomoon-wayland pkgs) (neomoon-sign pkgs) ];

      # The compiled tools of container/, as the Containerfile builds them: Rust as static
      # musl binaries, Go with cgo off, so they run from /usr/local/bin without the store
      digest = pkgs: pkgs.pkgsStatic.rustPlatform.buildRustPackage {
        pname = "claude-digest";
        version = "0.1.0";
        src = ./container/digest;
        cargoLock.lockFile = ./container/digest/Cargo.lock;
        # The tests pipe a fake tracker's output through jq, which the sandbox lacks
        nativeCheckInputs = [ pkgs.buildPackages.jq ];
      };
      tracker = pkgs: pkgs.pkgsStatic.rustPlatform.buildRustPackage {
        pname = "tracker";
        version = "0.1.0";
        src = ./container/tracker;
        cargoLock.lockFile = ./container/tracker/Cargo.lock;
      };
      homund = pkgs: pkgs.pkgsStatic.rustPlatform.buildRustPackage {
        pname = "homund";
        version = "0.1.0";
        # The unit tests read tests/contract/*.json beside the crate (../../tests/contract)
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [ ./core ./tests/contract ];
        };
        sourceRoot = "source/core/homund";
        cargoLock.lockFile = ./core/homund/Cargo.lock;
        # The integration tests read more of the repo checkout (tests/golden, container/channels);
        # they run as checks.homund-parity on the whole repo.
        cargoTestFlags = [ "--lib" "--bins" ];
        # The build directory is too deep for a unix socket path (SUN_LEN)
        preCheck = "export TMPDIR=/tmp";
      };
      scheduler-channel = pkgs: pkgs.buildGoModule {
        pname = "scheduler-channel";
        version = "0.1.0";
        src = ./container/channels/scheduler-go;
        vendorHash = null;
        env.CGO_ENABLED = 0;
        ldflags = [ "-s" ];
      };
      neomoon-gateway = pkgs: pkgs.buildGoModule {
        pname = "neomoon-gateway";
        version = "0.1.0";
        # The tests read the client's Elisp, the contract recordings, a session fixture and the
        # homun-msg scripts beside the module (../emacs, ../../tests/contract, ...)
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            ./container/neomoon-gateway
            ./container/emacs
            ./container/emacs-next
            ./container/homun-msg
            ./container/homun-msg-legacy
            ./tests/contract
            (pkgs.lib.fileset.fileFilter (f: f.name == "plain.state.json") ./core)
          ];
        };
        sourceRoot = "source/container/neomoon-gateway";
        nativeCheckInputs = [ pkgs.jq pkgs.util-linux ];
        vendorHash = null;
        env.CGO_ENABLED = 0;
        ldflags = [ "-s" ];
      };
      # The host terminal (docs/host-term.md): on the host through deps and the home-manager module
      neomoon-term = pkgs: pkgs.buildGoModule {
        pname = "neomoon-term";
        version = "0.1.0";
        src = ./core/neomoon-term;
        vendorHash = "sha256-18bm2s2mOxCVtm9EVzHEkfhgFhIcS84MDQ3Tc9ClQ1I=";
        env.CGO_ENABLED = 0;
        ldflags = [ "-s" ];
        # The tests need a pty and nu; they run with `go test` from the checkout
        doCheck = false;
      };
      # The containers' filtered Wayland socket (wp_security_context_v1), run on the host by the
      # user unit neomoon-wayland (run.nu, wayland-relink)
      neomoon-wayland = pkgs: pkgs.pkgsStatic.rustPlatform.buildRustPackage {
        pname = "neomoon-wayland";
        version = "0.1.0";
        src = ./core/neomoon-wayland;
        cargoLock.lockFile = ./core/neomoon-wayland/Cargo.lock;
      };
      # The host signer (docs/ask-sign.md): on the host through deps and the home-manager module,
      # never in the image
      neomoon-sign = pkgs: pkgs.rustPlatform.buildRustPackage {
        pname = "neomoon-sign";
        version = "0.1.0";
        # It uses the ask store of the session daemon's crate beside it, so the source is core/
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = ./core;
        };
        sourceRoot = "source/core/neomoon-sign";
        cargoLock.lockFile = ./core/neomoon-sign/Cargo.lock;
        # The popup's font: a store path in the binary, so the package keeps the font alive
        env.NEOMOON_SIGN_FONT_DEFAULT = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSansMono.ttf";
      };
      claude-issues = pkgs: pkgs.buildGoModule {
        pname = "claude-issues";
        version = "0.1.0";
        src = ./container/issues;
        vendorHash = null;
        env.CGO_ENABLED = 0;
        ldflags = [ "-s" ];
      };

      # What a container needs before (or without) the Nix profile: the entrypoint's shell
      # and tools, nix itself for the first `nix profile install`, and the compiled tools.
      # At runtime the claude-nix volume covers /nix, so none of this may live there: the
      # whole closure is copied to /opt/store and every /nix/store/ reference rewritten to
      # /opt/store/ (same length, so ELF interpreters, rpaths and compiled-in data paths
      # stay valid). The bare "/nix/store" constant (nix's default store directory) has no
      # trailing slash and is left alone, so nix still uses the volume. This keeps every
      # package the cached dynamic build from nixpkgs; static nix and nushell would be
      # long uncached builds.
      bootstrapEnv = pkgs: pkgs.buildEnv {
        name = "claude-bootstrap";
        paths = with pkgs; [ bashInteractive coreutils util-linuxMinimal gnugrep gnused gawk findutils diffutils which curl gitMinimal cacert tzdata.out nix nushell jq runit gh python3 ]
          ++ [ (digest pkgs) (tracker pkgs) (homund pkgs) (scheduler-channel pkgs) (claude-issues pkgs) (neomoon-gateway pkgs) ];
      };
      relocated = path: "/opt/store/${baseNameOf (toString path)}";
      bootstrap = pkgs: pkgs.runCommand "claude-bootstrap-root" {
        closure = pkgs.closureInfo { rootPaths = [ (bootstrapEnv pkgs) ]; };
      } ''
        mkdir -p $out/opt/store
        for p in $(cat $closure/store-paths); do cp -a $p $out/opt/store/; done
        chmod -R u+w $out/opt/store
        grep -rlZF /nix/store/ $out/opt/store | xargs -0 -r sed -i 's|/nix/store/|/opt/store/|g'
        find $out/opt/store -type l | while read -r l; do
          t=$(readlink "$l")
          case $t in /nix/store/*) ln -sfn "/opt/store/''${t#/nix/store/}" "$l" ;; esac
        done
        ln -s ${relocated (bootstrapEnv pkgs)} $out/opt/bootstrap
      '';

      # The rest of the root filesystem the Containerfile sets up
      imageRoot = pkgs: pkgs.runCommand "claude-image-root" { } ''
        mkdir -p $out/bin $out/usr/bin $out/usr/local/bin $out/usr/share $out/etc/nix $out/etc/ssl/certs $out/etc/claude-code \
          $out/opt $out/lib $out/lib64 $out/root $out/tmp $out/var/tmp $out/var/empty $out/nix $out/proc $out/sys $out/dev $out/run $out/home
        ln -s /opt/bootstrap/bin/bash $out/bin/sh
        ln -s /opt/bootstrap/bin/bash $out/bin/bash
        ln -s /opt/bootstrap/bin/false $out/bin/false
        ln -s /opt/bootstrap/bin/env $out/usr/bin/env
        ln -s /opt/bootstrap/bin/nu $out/usr/local/bin/nu
        for t in claude-digest tracker homund scheduler-channel claude-issues neomoon-gateway; do ln -s /opt/bootstrap/bin/$t $out/usr/local/bin/$t; done
        ln -s /opt/bootstrap/share/zoneinfo $out/usr/share/zoneinfo
        ln -s /opt/bootstrap/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
        # Claude Code's own binary (curl | bash in entrypoint.sh) is linked against glibc at the usual place
        ld=$(basename ${pkgs.stdenv.cc.bintools.dynamicLinker})
        ln -s ${relocated pkgs.glibc}/lib/$ld $out/lib64/$ld
        ln -s ${relocated pkgs.glibc}/lib/$ld $out/lib/$ld
        # root with nu as login shell; the nixbld users nix builds as (Containerfile)
        {
          echo 'root:x:0:0:root:/root:/usr/local/bin/nu'
          echo 'nobody:x:65534:65534:nobody:/var/empty:/bin/false'
          for i in 1 2 3 4 5 6 7 8; do echo "nixbld$i:x:$((30000 + i)):30000:Nix build user $i:/var/empty:/bin/false"; done
        } > $out/etc/passwd
        printf '%s\n' 'root:x:0:' 'nogroup:x:65534:' 'nixbld:x:30000:nixbld1,nixbld2,nixbld3,nixbld4,nixbld5,nixbld6,nixbld7,nixbld8' > $out/etc/group
        printf '%s\n' /bin/sh /bin/bash /usr/local/bin/nu > $out/etc/shells
        printf '%s\n' 'passwd: files' 'group: files' 'hosts: files dns' > $out/etc/nsswitch.conf
        printf '%s\n' 'build-users-group = nixbld' 'experimental-features = nix-command flakes' 'sandbox = false' 'extra-substituters = https://eval-exec.cachix.org' 'extra-trusted-public-keys = eval-exec.cachix.org-1:xvopUI7X7+Vt1gaSsWJ0PQFPP66vs8v5iIaz6boxf64=' > $out/etc/nix/nix.conf
        printf '.claude/\n' > $out/etc/gitignore
        printf '%s\n' '[core]' '	excludesFile = /etc/gitignore' '[credential "https://github.com"]' '	helper = !gh auth git-credential' > $out/etc/gitconfig
        cp ${./managed-settings.json} $out/etc/claude-code/managed-settings.json
        cp -r ${./container} $out/opt/homun
        ln -s homun $out/opt/claude-wrapper
        # The shims of the Containerfile, verbatim
        cd $out/usr/local/bin
        printf '#!/bin/sh\nexec sh /opt/homun/services.sh "$@"\n' > claude-services
        printf '#!/bin/sh\ncommand -v python3 >/dev/null || { echo "claude-busy: no python3" >&2; exit 0; }\nexec python3 /opt/homun/claude-busy "$@"\n' > claude-busy
        printf '#!/bin/sh\nexec sh /opt/homun/homun-msg "$@"\n' > homun-msg
        printf '#!/bin/sh\nexec python3 /opt/homun/claude-question "$@"\n' > claude-question
        printf '#!/bin/sh\nexec sh /opt/homun/claude-shot "$@"\n' > claude-shot
        printf '#!/bin/sh\nexec sh /opt/homun/wayland-run "$@"\n' > wayland-run
        chmod 0755 homun-msg claude-services claude-busy claude-question claude-shot wayland-run
      '';

      # The image: experimental, step 1 of docs/nix-base-image.md. `nix run .#image | podman load`
      # (just build-nix). Nothing under /nix: the volume is the store (includeStorePaths = false).
      image = pkgs: pkgs.dockerTools.streamLayeredImage {
        name = "claude-nix";
        tag = "latest";
        includeStorePaths = false;
        extraCommands = ''
          cp -r ${bootstrap pkgs}/. .
          chmod -R u+w .
          cp -r ${imageRoot pkgs}/. .
          chmod -R u+w .
        '';
        fakeRootCommands = "chmod 1777 tmp var/tmp";
        config = {
          Entrypoint = [ "sh" "/opt/homun/entrypoint.sh" ];
          Cmd = [ "sh" "/opt/homun/start.sh" ];
          Env = [
            "PATH=/opt/homun/shims:/nix/var/nix/profiles/default/bin:/usr/local/bin:/opt/bootstrap/bin:/usr/bin:/bin"
            "SHELL=/usr/local/bin/nu"
            "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
            "NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"
          ];
        };
      };
    in
    {
      # The home-manager module: programs.neomoon.* (host service, config, pin), autoFollow included
      homeManagerModules.default = import ./nix/neomoon.nix self;

      apps = forAllSystems (pkgs: {
        release = { type = "app"; program = "${self.packages.${pkgs.stdenv.hostPlatform.system}.release}/bin/homun-release"; };
      });

      checks = forAllSystems (pkgs: {
        homund-parity = (homund pkgs).overrideAttrs (old: {
          pname = "homund-parity";
          src = self;
          sourceRoot = "source/core/homund";
          cargoTestFlags = [ ];
          nativeCheckInputs = [ pkgs.python3 pkgs.nushell pkgs.git ];
        });
      });

      packages = forAllSystems (pkgs: {
        claude-ns = claude-ns pkgs;
        digest = digest pkgs;
        tracker = tracker pkgs;
        homund = homund pkgs;
        scheduler-channel = scheduler-channel pkgs;
        claude-issues = claude-issues pkgs;
        neomoon-gateway = neomoon-gateway pkgs;
        neomoon-term = neomoon-term pkgs;
        neomoon-wayland = neomoon-wayland pkgs;
        neomoon-sign = neomoon-sign pkgs;
        image = image pkgs;

        # Everything run.nu needs on PATH; run.nu itself runs through this when something is missing
        deps = pkgs.buildEnv { name = "homun-deps"; paths = deps pkgs; };

        # Auto-follow's check (bin/neom-follow), tools pinned by Nix; run by neom-follow.service of homeManagerModules.default
        neom-follow = pkgs.writeShellApplication {
          name = "neom-follow";
          runtimeInputs = with pkgs; [ nushell git gh cacert ];
          text = ''
            export GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            exec nu ${self}/bin/neom-follow "$@"
          '';
        };

        # `homun release` (bin/homun-release): the maintainer's publish, bump, CI wait and inbox close
        release = pkgs.writeShellApplication {
          name = "homun-release";
          runtimeInputs = with pkgs; [ nushell git gh just python3 nix (homund pkgs) ];
          text = ''
            export GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            exec nu ${self}/bin/homun-release "$@"
          '';
        };

        # `neom`, and `homun` (its old name) as a second command of the same package
        default = let
          neom = pkgs.writeShellApplication {
            name = "neom";
            runtimeInputs = deps pkgs;
            text = ''
              export NEOMOON_FLAKE=1 HOMUN_FLAKE=1
              exec nu ${self}/run.nu "$@"
            '';
          };
        in pkgs.symlinkJoin {
          name = "neom";
          paths = [ neom ];
          postBuild = "ln -s neom $out/bin/homun";
          meta.mainProgram = "neom";
        };
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell { packages = deps pkgs ++ [ pkgs.zig ]; };
      } // nixpkgs.lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
        # The Neomoon APK's toolchain (container/android/build.sh): the NDK ships x86_64 hosts only
        android = let
          apkPkgs = import nixpkgs {
            system = "x86_64-linux";
            config.allowUnfree = true;
            config.android_sdk.accept_license = true;
          };
          sdk = apkPkgs.androidenv.composeAndroidPackages {
            platformVersions = [ "36" ];
            buildToolsVersions = [ "36.0.0" ];
            includeNDK = true;
            includeEmulator = false;
            includeSystemImages = false;
          };
        in apkPkgs.mkShell {
          packages = with apkPkgs; [ jdk17 zip unzip gnumake autoconf automake texinfo pkg-config ncurses gcc file git ];
          ANDROID_HOME = "${sdk.androidsdk}/libexec/android-sdk";
          # GNU Emacs as released on its emacs-31 branch, pristine: the build rebrands a copy
          EMACS_SRC = apkPkgs.fetchFromGitHub {
            owner = "emacsmirror";
            repo = "emacs";
            rev = "084d9a516f3709a2384902f51d9c580a1fa314e5";
            hash = "sha256-/VkizCXm6kbHS8A4J5F6/kW6oyUoDEmX+PTZAju5MuU=";
          };
        };
      });
    };
}
