# The home-manager module of Neomoon: `inputs.homun.homeManagerModules.default`. Everything specific
# to a host is an option of programs.neomoon; the defaults name no one.
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.neomoon;
  units = import ./units.nix;
  home = config.home.homeDirectory;

  # The wrapper reads this one file for everything specific to the machine
  # (lib/hostcfg.nu in the wrapper); unset options are left out.
  hostConfig = lib.filterAttrs (_: v: v != null && v != [ ] && v != false) {
    inherit (cfg) user settop cpuset gpu kvm roles;
    wayland_unfiltered = cfg.waylandUnfiltered;
    inherit (cfg) allow;
    report = if cfg.reportRepo == null then null else { repo = cfg.reportRepo; };
    neomoon = lib.mapNullable (c: if c == { } then null else c)
      (lib.filterAttrs (_: v: v != null && v != false) { inherit (cfg) config neomacs; avatar = cfg.userAvatar; });
    # the local model's port is one more relay from the host (lib/ports.nu), declared like the others
    ports = map (p: lib.filterAttrs (_: v: v != null) p)
      (cfg.ports ++ lib.optional cfg.localModel.enable { host = cfg.localModel.port; container = cfg.localModel.port; from = "host"; });
    local_model = if !cfg.localModel.enable then null else lib.filterAttrs (_: v: v != null) {
      inherit (cfg.localModel) endpoint model port;
      key_file = cfg.localModel.keyFile;
    };
    inherit (cfg) mounts;
    edge = if cfg.edgeDomain == null then null else { domain = cfg.edgeDomain; };
  };

  mountType = lib.types.submodule {
    options = {
      path = lib.mkOption { type = lib.types.str; description = "Host path, mounted at the same path in the container."; };
      mode = lib.mkOption { type = lib.types.enum [ "ro" "rw" ]; default = "ro"; };
    };
  };

  # What the host service runs with; podman and systemd come from the host.
  toolPath = lib.concatStringsSep ":" (
    map (p: "${p}/bin") (with pkgs; [ nushell just git chafa imagemagick xdg-dbus-proxy ])
    ++ [ "${home}/.local/bin" "${home}/.nix-profile/bin" "/run/current-system/sw/bin" "/run/wrappers/bin" "/usr/local/bin" "/usr/bin" "/bin" ]
  );

  # neomoon-sign and neomoon-askd, the host half of an allow
  allowPkg = self.packages.${pkgs.stdenv.hostPlatform.system}.neomoon-sign;

  url = cfg.url;
  rev = self.rev or self.dirtyRev or "unknown";

  # Before each start of the host service: clone on a first switch, and bring a clone from
  # before the service existed to the pin once (bootstrap.sh)
  bootstrap = pkgs.writeShellScript "homun-bootstrap" (builtins.readFile ./bootstrap.sh);

  # The launcher's directory: the option, but the default's old name while only that exists, until
  # the launcher moves it (rename step 8, lib/migrate.nu). Sets $d.
  defaultDir = "${home}/.local/share/neomoon";
  oldDir = "${home}/.local/share/homun";
  resolveDir = ''
    d=${cfg.dir}
  '' + lib.optionalString (cfg.dir == defaultDir) ''
    if [ ! -e "$d" ] && [ -e ${oldDir}/run.nu ]; then d=${oldDir}; fi
  '';
  hostPre = pkgs.writeShellScript "neomoon-host-pre" "${resolveDir}exec ${bootstrap} \"$d\" ${rev} ${url}\n";
  hostRun = pkgs.writeShellScript "neomoon-host-run" "${resolveDir}exec \"$d/run.nu\" host run\n";
  # ~/.local/bin/neom: a link to run.nu, or for the default directory a script that finds it
  launcher = if cfg.dir == defaultDir
    then { source = pkgs.writeShellScript "neom" "${resolveDir}exec \"$d/run.nu\" \"$@\"\n"; }
    else { source = config.lib.file.mkOutOfStoreSymlink "${cfg.dir}/run.nu"; };

  portType = lib.types.submodule {
    options = {
      host = lib.mkOption { type = lib.types.port; description = "Port on the host."; };
      container = lib.mkOption { type = lib.types.port; description = "Port in the container."; };
      proto = lib.mkOption { type = lib.types.enum [ "tcp" "udp" ]; default = "tcp"; };
      from = lib.mkOption {
        type = lib.types.enum [ "container" "host" ];
        default = "container";
        description = "container: the host port reaches the container's; host: the container reaches the host's.";
      };
      scope = lib.mkOption {
        type = lib.types.enum [ "host" "lan" ];
        default = "host";
        description = "host: listen on 127.0.0.1; lan: on every IPv4 interface (put something that authenticates in front).";
      };
    };
  };
in
{
  imports = [
    (import ./auto-follow.nix self)
    ./compat.nix
  ];

  options.programs.neomoon = {
    url = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/dsktd/homun.git";
      description = "Where the host service clones the launcher from, and the pin's source.";
    };
    enable = lib.mkEnableOption "the host side of the Neomoon launcher (the launcher): `neom` on PATH, its config file and its host service";

    dir = lib.mkOption {
      type = lib.types.str;
      default = defaultDir;
      defaultText = lib.literalExpression ''"''${home}/.local/share/neomoon"'';
      example = "${home}/claude/_tools/homun";
      description = "Directory the launcher runs from: a git clone the host service makes when it is missing. The service checks it out at the commit the flake lock pins (input `homun`) while it has no local changes or commits, then builds the image for that commit and recreates the containers, all in the background (`neom host show` says how far it is). Or point at a checkout to run live: its own commits are left alone.";
    };
    user = lib.mkOption {
      type = lib.types.str;
      default = config.home.username;
      description = "The host user the containers act for.";
    };
    userAvatar = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "🙂";
      description = "The avatar in the header of the user's own messages in Neomoon: an emoji, or the path of an image. Null shows the icon of the device each message was sent from.";
    };
    settop = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "user@host the screensaver's settop poll connects to; null disables the poll.";
    };
    reportRepo = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "owner/inbox";
      description = "Private repository (owner/name) `neom report` files bug reports into; null leaves reporting off.";
    };
    edgeDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "example.net";
      description = "The public domain of the edge service (host config key `edge.domain`): it serves file.share.<domain>, page.share.<domain> and test.<domain> through the relay box. Null turns the edge off: its commands refuse and the manager's guide does not mention it.";
    };
    cpuset = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "12-15,28-31";
      description = "CPUs the Manager's container is pinned to; null keeps the launcher's default.";
    };
    gpu = lib.mkEnableOption "/dev/dri inside the Manager's container";
    kvm = lib.mkEnableOption "/dev/kvm inside the Manager's container (accelerated emulators)";
    waylandUnfiltered = lib.mkEnableOption "the compositor's own Wayland socket in the containers, for a compositor without wp_security_context_v1 (a container can then make input and read the screen)";
    roles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "mechanic" ];
      description = "Side roles whose containers always start with the Manager's.";
    };
    roleSettings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      example = lib.literalExpression ''
        {
          manager = { name = "Ada"; pronouns = "she/her"; emoji = "🧮"; colour = [ 240 200 90 ]; };
          reviewer = { name = "Reviewer"; job = "Reviews branches."; identity = "You are the reviewer role."; container = true; };
        }
      '';
      description = "Host-local roles, one per key: the fields of a role file (docs/custom-roles.md), written to the role's file in the config directory. A built-in key overrides the fields it sets; any other key is a new role. A key not set here keeps its hand-written file.";
    };
    ports = lib.mkOption {
      type = lib.types.listOf portType;
      default = [ ];
      description = "Port relays that are always open, next to those added with `neom port add`; `neom port del` refuses them.";
    };
    localModel = {
      enable = lib.mkEnableOption "the local model backend: an OpenAI-compatible server on the host (llama-server) that roles and jobs reach with `neomoon-ask-local`. Its port is relayed from the host into every container";
      endpoint = lib.mkOption {
        type = lib.types.str;
        default = "http://127.0.0.1:8081/v1";
        description = "The server's OpenAI-compatible base URL on the host. Inside a container the same path is reached at 127.0.0.1:<port>, through the relay.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8081;
        description = "The server's port on the host; relayed to the same port on the containers' loopback.";
      };
      model = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "qwen3-30b-a3b";
        description = "Model name sent with each request; null takes the first one the server lists at /models.";
      };
      keyFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "File holding the server's API key, read at each call (never copied or logged). It must sit under a path mounted into the containers (`mounts`); null sends no key.";
      };
    };
    mounts = lib.mkOption {
      type = lib.types.listOf mountType;
      default = [ ];
      example = [ { path = "/srv/data"; } { path = "/srv/scratch"; mode = "rw"; } ];
      description = "Host paths mounted into the Manager's container at every start, with no expiry, next to those added with `neom mount add`; `neom mount del` refuses them.";
    };
    config = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/me/.config/doom";
      description = "Directory of your own Emacs configuration for Neomoon, loaded over its plain one; a Doom directory makes Neomoon a Doom build. null keeps Neomoon as it is (plain on a new host).";
    };
    neomacs = lib.mkEnableOption "Neomoon in Neomacs too (the claude-neomacs service, which builds Neomacs in the container on its first start); `neom editor use neo` then makes it the default";
    units = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable the host service neomoon-host, which answers the containers' requests, keeps them up and follows the pin (`neom host systemd add` otherwise, which never moves the clone).";
    };
    allow = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow permission requests in a popup on the host (docs/ask-sign.md): with `units`, the user units neomoon-ask (askd, the verifier the permission hook asks) and neomoon-sign (the popup that answers, `neom sign watch`, in the graphical session), and the host config key `allow`, which the doctor reads. false leaves the terminal prompt as the only way to allow.";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [ {
    # The host-local roles (lib/roles.nu), mounted into the containers
    xdg.configFile = lib.mapAttrs' (key: role:
      lib.nameValuePair "neomoon/roles/${key}.json" { text = builtins.toJSON role; }) cfg.roleSettings;
  } {
    # the launcher builds its image with just on first start
    # neomoon-term is the host terminal (`neom term`, docs/host-term.md), neomoon-wayland the
    # containers' filtered Wayland socket (the user unit run.nu writes) and neomoon-sign the
    # host signer (`neom sign`, docs/ask-sign.md)
    home.packages = [ pkgs.just ] ++ (with self.packages.${pkgs.stdenv.hostPlatform.system}; [ neomoon-term neomoon-wayland neomoon-sign ]);

    # Same as `just install`: a link to the launcher
    home.file.".local/bin/neom" = launcher;
    # the old name
    home.file.".local/bin/homun" = launcher;

    # The pin: the commit of the flake lock's input `homun`. The host service brings the clone to
    # it (only while the clone holds no local changes or commits), then builds the image and rolls
    # the containers, all in the background.
    xdg.configFile."neomoon/pin".text = builtins.toJSON { inherit rev url; };

    # A switch only tells the service to look again; `neom host show` says how far it is. Its
    # Conflicts= stops the unit under its old name, so the service never runs twice.
    home.activation.restartNeomoonHost = lib.mkIf cfg.units (lib.hm.dag.entryAfter [ "reloadSystemd" ] ''
      run ${config.systemd.user.systemctlPath} --user restart --no-block neomoon-host.service \
        || echo "warning: could not restart neomoon-host.service; see: systemctl --user status neomoon-host" >&2
    '');

    xdg.configFile."claude/config.json".text = builtins.toJSON hostConfig;

    # The one host process next to the containers: it answers their requests, keeps them up and
    # follows the pin (bin/neom-host in the launcher)
    systemd.user.services.neomoon-host = lib.mkIf cfg.units {
      Unit = {
        Description = "Neomoon host service: requests from the containers, supervision, updates";
        Conflicts = units.old "neomoon-host.service";
      };
      Service = {
        Type = "simple";
        # Containers started from here must outlive a restart of the service
        KillMode = "process";
        WorkingDirectory = home;
        Environment = [
          "PATH=${toolPath}"
          "GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        ];
        ExecStartPre = "${hostPre}";
        ExecStart = "${hostRun}";
        Restart = "always";
        RestartSec = 30;
      };
      Install.WantedBy = [ "default.target" ];
    };

    # The host half of an allow (docs/ask-sign.md). askd listens in a runtime directory of its own,
    # which the launcher mounts read-only into the container that runs the permission hook
    # (run.nu, ask-mounts), next to its state; systemd/neomoon-ask.service and
    # systemd/neomoon-sign.service are the same two units for `neom host systemd add allow`.
    systemd.user.services.neomoon-ask = lib.mkIf (cfg.units && cfg.allow) {
      Unit.Description = "Neomoon's askd: the verifier of permission asks";
      Service = {
        Environment = [ "NEOMOON_ASK_STATE=%h/.local/state/neomoon/ask" ];
        ExecStart = "${allowPkg}/bin/neomoon-askd %t/neomoon-ask/ask.sock";
        Restart = "always";
        RestartSec = 2;
      };
      Install.WantedBy = [ "default.target" ];
    };
    # The popup. It refuses to start (exit 4) while a container could make input on the desktop,
    # and then stays down: the terminal prompt is what is left.
    systemd.user.services.neomoon-sign = lib.mkIf (cfg.units && cfg.allow) {
      Unit = {
        Description = "Neomoon's host signer: the popup that allows or denies a permission ask";
        PartOf = [ "graphical-session.target" ];
        After = [ "graphical-session.target" ];
      };
      Service = {
        Environment = [ "NEOMOON_ASK_STATE=%h/.local/state/neomoon/ask" ];
        ExecStart = "${allowPkg}/bin/neomoon-sign watch";
        Restart = "on-failure";
        RestartSec = 5;
        RestartPreventExitStatus = "2 3 4";
      };
      Install.WantedBy = [ "graphical-session.target" ];
    };
  } ]);
}
