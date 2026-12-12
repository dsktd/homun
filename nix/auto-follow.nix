# Auto-follow of the published Neomoon main, declared in Nix. Part of
# `inputs.homun.homeManagerModules.default` (nix/neomoon.nix imports it); it is on once
# programs.neomoon is enabled and autoFollow.dotfiles is set. Switch it off with
#   programs.neomoon.autoFollow.enable = false;
# and the next switch removes the marker and the timer, so the pin is the switch's again.
#
# It generates the marker ~/.config/neomoon/autofollow (read by lib/pin.nu and bin/neom-follow) and
# the user units neom-follow.service/.timer. Every Neomoon-only update after that needs no switch:
# the timer checks the published main, and once the dotfiles' CI run for the commit that pins it
# has passed, bin/neom-follow moves the pin and neomoon-host applies it.
self:
{ config, lib, pkgs, ... }:
let
  units = import ./units.nix;
  cfg = config.programs.neomoon.autoFollow;
  on = config.programs.neomoon.enable && cfg.enable && cfg.dotfiles != null;
in
{
  options.programs.neomoon.autoFollow = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Follow the published Neomoon main without a switch once the dotfiles build for it has passed.";
    };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = "How often the published main is checked (systemd time span); it is also checked a minute after the session starts.";
    };
    dotfiles = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "owner/dotfiles";
      description = "GitHub repository (owner/name) of the dotfiles whose flake.lock pins Neomoon and whose CI builds it; null leaves auto-follow off.";
    };
    branch = lib.mkOption {
      type = lib.types.str;
      default = "nixnixnix";
      description = "Branch of that repository whose head and CI run count.";
    };
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.neom-follow;
      description = "The check, with its tools (nushell, git, gh) pinned.";
    };
  };

  config = lib.mkIf on {
    xdg.configFile."neomoon/autofollow".text = builtins.toJSON { inherit (cfg) dotfiles branch; };

    # Conflicts=: a unit under its name before the rename (nix/old-units.json) never runs next to these
    systemd.user.services.neom-follow = {
      Unit = {
        Description = "Neomoon auto-follow: move the pin to the published main once its dotfiles build passed";
        Conflicts = units.old "neom-follow.service";
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/neom-follow";
      };
    };
    systemd.user.timers.neom-follow = {
      Unit = {
        Description = "Neomoon auto-follow check";
        Conflicts = units.old "neom-follow.timer";
      };
      Timer = {
        OnStartupSec = "1min";
        OnUnitActiveSec = cfg.interval;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
