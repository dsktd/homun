#!/bin/sh
# homeManagerModules.default: the flake's home-manager module evaluated against a minimal stub of
# home-manager's options, with sample option values. Nothing is built or switched.
# Run alone: sh tests/hm-module-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

ev() {
	nix eval --impure --json --expr "
	let
	  flake = builtins.getFlake \"path:$here\";
	  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
	  lib = pkgs.lib;
	  stub = { lib, ... }: {
	    options = {
	      home.username = lib.mkOption { type = lib.types.str; default = \"sample\"; };
	      home.homeDirectory = lib.mkOption { type = lib.types.str; default = \"/home/sample\"; };
	      home.packages = lib.mkOption { type = lib.types.listOf lib.types.package; default = [ ]; };
	      home.file = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; default = { }; };
	      home.activation = lib.mkOption { type = lib.types.attrsOf lib.types.anything; default = { }; };
	      xdg.configFile = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; default = { }; };
	      systemd.user.services = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; default = { }; };
	      systemd.user.timers = lib.mkOption { type = lib.types.attrsOf lib.types.attrs; default = { }; };
	      systemd.user.systemctlPath = lib.mkOption { type = lib.types.str; default = \"/bin/systemctl\"; };
	      lib = lib.mkOption { type = lib.types.attrs; default = { }; };
	      warnings = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
	    };
	    config.lib.file.mkOutOfStoreSymlink = p: { outOfStore = p; };
	  };
	  hm = { lib.hm.dag.entryAfter = after: data: { inherit after data; }; };
	  eval = lib.evalModules {
	    specialArgs = { inherit pkgs; };
	    modules = [ stub hm flake.homeManagerModules.default { programs.${3:-neomoon} = { enable = true; $1 }; } ];
	  };
	in $2" 2>&1
}

out=$(ev 'cpuset = "1-2"; roles = [ "mechanic" ]; ports = [ { host = 80; container = 80; } ]; autoFollow.dotfiles = "o/d";' \
	'{ cfg = builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text;
	   pin = builtins.fromJSON eval.config.xdg.configFile."neomoon/pin".text;
	   af = builtins.fromJSON eval.config.xdg.configFile."neomoon/autofollow".text;
	   host = eval.config.systemd.user.services.neomoon-host.Service.ExecStart;
	   conflicts = map (u: u.Unit.Conflicts) [ eval.config.systemd.user.services.neomoon-host
	     eval.config.systemd.user.services.neom-follow eval.config.systemd.user.timers.neom-follow ];
	   units = builtins.attrNames eval.config.systemd.user.services ++ builtins.attrNames eval.config.systemd.user.timers;
	   timer = eval.config.systemd.user.timers.neom-follow.Timer.OnUnitActiveSec; }') || fail "module does not evaluate: $out"
echo "$out" | grep -q '"cpuset":"1-2"' || fail "host config lacks cpuset: $out"
echo "$out" | grep -q '"roles":\["mechanic"\]' || fail "host config lacks roles: $out"
echo "$out" | grep -q '"user":"sample"' || fail "host config lacks the default user: $out"
echo "$out" | grep -q '"dotfiles":"o/d"' || fail "autofollow marker lacks dotfiles: $out"
echo "$out" | grep -q '"timer":"1h"' || fail "auto-follow timer missing: $out"
echo "$out" | grep -q 'neomoon-host-run"' || fail "host service ExecStart: $out"
ok "default module evaluates with sample options"
echo "$out" | grep -q '"conflicts":\[\["homun-host.service"\],\["homun-follow.service"\],\["homun-follow.timer"\]\]' \
	|| fail "the units do not conflict with their old names: $out"
echo "$out" | grep -q '"units":\["neom-follow","neomoon-host","neom-follow"\]' || fail "units other than neomoon-host and neom-follow: $out"
echo "$out" | grep -q '"allow"' && fail "the host config says allow without the option: $out"
ok "neomoon-host and neom-follow conflict with the units' old names"

out=$(ev 'allow = true;' '{ ask = eval.config.systemd.user.services.neomoon-ask.Service.ExecStart;
	   sign = eval.config.systemd.user.services.neomoon-sign.Service;
	   on = eval.config.systemd.user.services.neomoon-sign.Install.WantedBy;
	   cfg = builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text; }') || fail "the units of an allow: $out"
echo "$out" | grep -q '"allow":true' || fail "allow = true does not reach the host config: $out"
echo "$out" | grep -q '"ask":"/nix/store/[^"]*/bin/neomoon-askd %t/neomoon-ask/ask.sock"' || fail "askd does not listen in its own runtime directory: $out"
echo "$out" | grep -q '/bin/neomoon-sign watch"' || fail "the signer does not watch: $out"
echo "$out" | grep -q '"RestartPreventExitStatus":"2 3 4"' || fail "a signer that refused would be started again: $out"
echo "$out" | grep -q '"on":\["graphical-session.target"\]' || fail "the signer is not part of the graphical session: $out"
ok "allow = true installs askd and the signer as user units and sets the host config key; the default leaves them out"

out=$(ev 'localModel = { enable = true; keyFile = "/k/key"; };' 'builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text') || fail "localModel: $out"
echo "$out" | grep -q '"local_model":{"endpoint":"http://127.0.0.1:8081/v1","key_file":"/k/key","port":8081}' || fail "host config lacks local_model: $out"
echo "$out" | grep -q '"ports":\[{"container":8081,"from":"host","host":8081' || fail "the local model port is not a relay from the host: $out"
out=$(ev '' 'builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text') || fail "default config: $out"
echo "$out" | grep -q local_model && fail "local_model written while off: $out"
ok "localModel.enable writes the local_model key and a relay from the host; off leaves both out"

out=$(ev 'autoFollow.enable = false;' 'builtins.attrNames eval.config.xdg.configFile') || fail "autoFollow off: $out"
echo "$out" | grep -q autofollow && fail "autoFollow.enable = false still writes the marker: $out"
ok "autoFollow.enable = false drops the marker"

out=$(ev 'config = "/x/doom"; neomacs = true;' 'builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text') || fail "neomoon options: $out"
echo "$out" | grep -q '"neomoon":{"config":"/x/doom","neomacs":true}' || fail "host config lacks the neomoon key: $out"
ok "config and neomacs become the neomoon key"

out=$(ev 'cockpit.config = "/y/doom";' 'builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text' homun) || fail "old cockpit option: $out"
echo "$out" | grep -q '"neomoon":{"config":"/y/doom"}' || fail "the old cockpit.config option no longer reaches the host config: $out"
ok "the old programs.homun.cockpit.config option still works"

out=$(ev 'cpuset = "3-4"; mounts = [ { path = "/srv/x"; } ]; roleSettings.manager.name = "A"; autoFollow.dotfiles = "o/d";' \
	'{ cfg = builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text;
	   role = eval.config.xdg.configFile."neomoon/roles/manager.json".text;
	   af = eval.config.programs.neomoon.autoFollow.dotfiles;
	   warnings = eval.config.warnings; }' homun) || fail "old programs.homun options: $out"
echo "$out" | grep -q '"cpuset":"3-4"' || fail "old cpuset does not reach the host config: $out"
echo "$out" | grep -q '/srv/x' || fail "old mounts do not reach the host config: $out"
echo "$out" | grep -q '\\"name\\":\\"A\\"' || fail "old roleSettings not written: $out"
echo "$out" | grep -q '"af":"o/d"' || fail "old autoFollow.dotfiles not renamed: $out"
echo "$out" | grep -q "programs.homun.cpuset' defined in .* has been renamed to .programs.neomoon.cpuset" || fail "no deprecation warning for programs.homun.cpuset: $out"
ok "the old programs.homun.* options still work, each with a deprecation warning"

for spec in 'homun|neomoon.config = "/z/doom"; neomoon.neomacs = true;' 'homun|cockpit.config = "/z/doom"; cockpit.neomacs = true;' 'neomoon|neomoon.config = "/z/doom"; neomoon.neomacs = true;'; do
	prog=${spec%%|*}; opts=${spec#*|}
	out=$(ev "$opts" '{ cfg = builtins.fromJSON eval.config.xdg.configFile."claude/config.json".text; warnings = eval.config.warnings; }' "$prog") || fail "$prog $opts: $out"
	echo "$out" | grep -q '"neomoon":{"config":"/z/doom","neomacs":true}' || fail "$prog $opts does not reach the host config: $out"
	[ "$(echo "$out" | grep -o "renamed to .programs.neomoon.\(config\|neomacs\)'" | wc -l)" = 2 ] || fail "$prog $opts: expected one warning per option: $out"
done
ok "the doubled and old homun and cockpit paths reach config and neomacs, one warning each"
