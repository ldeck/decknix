{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.decknix.services.conductor;
  homeDir = config.users.users.${config.system.primaryUser}.home;
in
{
  options.decknix.services.conductor = {
    enable = mkEnableOption "decknix-conductor background worker-pool daemon (Topic Composer & Pipeline DAG dispatch)";

    intervalSecs = mkOption {
      type = types.int;
      default = 15;
      description = ''
        Poll interval in seconds for `decknix conductor daemon` (default: 15s, minimum 5s).
        Polls uncommitted `directives` packets and `ready` Pipeline DAG phases from
        `~/.local/state/decknix/conductor/bus.db`, routes each item across the 3-tier
        hybrid execution ladder (deterministic CLI, confidence-gated local MLX LLM,
        ephemeral/warm ACP agents), and refreshes `~/.config/decknix/hub/conductor-summary.json`.
      '';
    };
  };

  config = mkIf cfg.enable {
    launchd.user.agents.decknix-conductor = {
      command = "${pkgs.decknix-cli}/bin/decknix conductor daemon --interval ${toString cfg.intervalSecs}";

      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-conductor.log";
        StandardErrorPath = "/tmp/decknix-conductor.log";
      };

      path = [
        "${pkgs.decknix-cli}/bin"
        "${homeDir}/.nix-profile/bin"
        "/run/current-system/sw/bin"
        "/nix/var/nix/profiles/default/bin"
        "/usr/bin"
        "/bin"
      ];
    };
  };
}
