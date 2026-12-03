{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.decknix.services.router;
  homeDir = config.users.users.${config.system.primaryUser}.home;
in
{
  options.decknix.services.router = {
    enable = mkEnableOption "decknix-router model-free event router and pipeline feed daemon";

    intervalSecs = mkOption {
      type = types.int;
      default = 120;
      description = ''
        Poll interval in seconds for `decknix router daemon` (default: 120s).
        Evaluates hub feeds and session state, writes `~/.config/decknix/hub/pipeline.json`
        atomically, and dispatches transition messages (falling back to shadow-summary-only
        outside active hours `07:00..19:00` local time).
      '';
    };
  };

  config = mkIf cfg.enable {
    launchd.user.agents.decknix-router = {
      command = "${pkgs.decknix-cli}/bin/decknix router daemon --interval ${toString cfg.intervalSecs}";

      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-router.log";
        StandardErrorPath = "/tmp/decknix-router.log";
      };

      path = [
        "${pkgs.decknix-cli}/bin"
        "${homeDir}/.nix-profile/bin"
        "/run/current-system/sw/bin"
        "/nix/var/nix/profiles/default/bin"
        "/usr/local/bin"
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
    };
  };
}
