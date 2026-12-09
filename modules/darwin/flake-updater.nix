{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.decknix.services.flakeUpdater;
  homeDir = config.users.users.${config.system.primaryUser}.home;

  flakeInputType = types.submodule {
    options = {
      policy = mkOption {
        type = types.enum [ "live" "scheduled" "notify" "pinned" ];
        default = "notify";
        description = ''
          Update policy for this flake input:
          - `live`: poll on `liveIntervalSecs`, bump `flake.lock` with rollback safety,
            and run `liveSyncCmd` to provision editable artifacts in-place before the next switch.
          - `scheduled`: bump `flake.lock` on the daily schedule (`scheduledHour:scheduledMinute`)
            and pre-warm `switch-warm.json`.
          - `notify`: poll upstream drift and record in `~/.config/decknix/hub/flake-inputs.json`
            without mutating `flake.lock`.
          - `pinned`: frozen; still reported in `decknix inputs status`.
        '';
      };

      liveSyncCmd = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional shell command invoked after a `live`-policy input updates to sync editable artifacts in-place.";
      };

      verifyCmd = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Optional verification command run after `nix flake update` (defaults to `nix flake metadata --no-write-lock-file`).";
      };
    };
  };

  flakeEntryType = types.submodule {
    options = {
      path = mkOption {
        type = types.str;
        description = "Filesystem path to the flake repository directory containing `flake.lock`.";
      };

      inputs = mkOption {
        type = types.attrsOf flakeInputType;
        default = {};
        description = "Per-input update policies for this flake.";
      };
    };
  };

  serializedConfig = {
    flakes = mapAttrsToList (name: f: {
      inherit name;
      inherit (f) path;
      inputs = mapAttrs (_: r:
        { inherit (r) policy; }
        // optionalAttrs (r.liveSyncCmd != null) { live_sync_cmd = r.liveSyncCmd; }
        // optionalAttrs (r.verifyCmd != null) { verify_cmd = r.verifyCmd; }
      ) f.inputs;
    }) cfg.flakes;
  };

  commonPath = [
    "${pkgs.decknix-cli}/bin"
    "${pkgs.gh}/bin"
    "${pkgs.git}/bin"
    "${pkgs.nix}/bin"
    "${pkgs.jq}/bin"
    "${homeDir}/.nix-profile/bin"
    "/run/current-system/sw/bin"
    "/nix/var/nix/profiles/default/bin"
    "/usr/local/bin"
    "/usr/bin"
    "/bin"
    "/usr/sbin"
    "/sbin"
  ];
in
{
  options.decknix.services.flakeUpdater = {
    enable = mkEnableOption "declarative flake input auto-updater and upstream drift monitor (`decknix inputs`)";

    flakes = mkOption {
      type = types.attrsOf flakeEntryType;
      default = {};
      description = "Map of flake name -> `{ path, inputs }` policy declarations.";
    };

    liveIntervalSecs = mkOption {
      type = types.int;
      default = 1800;
      description = "Polling interval in seconds for `live`-policy flake inputs (default: 1800s = 30m).";
    };

    scheduledHour = mkOption {
      type = types.int;
      default = 6;
      description = "Local hour (0..23) for daily `scheduled`-policy flake updates (default: 6).";
    };

    scheduledMinute = mkOption {
      type = types.int;
      default = 15;
      description = "Local minute (0..59) for daily `scheduled`-policy flake updates (default: 15).";
    };

    statusIntervalSecs = mkOption {
      type = types.int;
      default = 3600;
      description = "Interval in seconds for hourly upstream status refreshes into `~/.config/decknix/hub/flake-inputs.json`.";
    };
  };

  config = mkIf cfg.enable {
    environment.etc."decknix/flake-inputs.json".text = builtins.toJSON serializedConfig;

    # 1. Watch `live`-policy inputs (e.g. AI rules/skills/plugins) and provision in-place
    launchd.user.agents.decknix-flake-live = {
      command = "${pkgs.decknix-cli}/bin/decknix inputs update --policy live --apply-live --warm";
      serviceConfig = {
        RunAtLoad = false;
        StartInterval = cfg.liveIntervalSecs;
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-flake-live.log";
        StandardErrorPath = "/tmp/decknix-flake-live.log";
      };
      path = commonPath;
    };

    # 2. Daily update of `scheduled`-policy inputs + background switch pre-warm
    launchd.user.agents.decknix-flake-scheduled = {
      command = "${pkgs.decknix-cli}/bin/decknix inputs update --policy scheduled --warm";
      serviceConfig = {
        RunAtLoad = false;
        StartCalendarInterval = [
          { Hour = cfg.scheduledHour; Minute = cfg.scheduledMinute; }
        ];
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-flake-scheduled.log";
        StandardErrorPath = "/tmp/decknix-flake-scheduled.log";
      };
      path = commonPath;
    };

    # 3. Hourly upstream drift audit across all flakes (`~/.config/decknix/hub/flake-inputs.json`)
    launchd.user.agents.decknix-flake-status = {
      command = "${pkgs.decknix-cli}/bin/decknix inputs status --quiet";
      serviceConfig = {
        RunAtLoad = true;
        StartInterval = cfg.statusIntervalSecs;
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-flake-status.log";
        StandardErrorPath = "/tmp/decknix-flake-status.log";
      };
      path = commonPath;
    };
  };
}
