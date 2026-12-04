{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.decknix.services.localLlm;
  homeDir = config.users.users.${config.system.primaryUser}.home;
  commonPath = [
    "${pkgs.decknix-cli}/bin"
    "${pkgs.uv}/bin"
    "${pkgs.curl}/bin"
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
  options.decknix.services.localLlm = {
    enable = mkEnableOption "decknix-llm local Apple Silicon MLX inference server and distillation schedules";

    model = mkOption {
      type = types.str;
      default = "mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit";
      description = "Hugging Face MLX model id served on localhost and adapted via `decknix llm train`.";
    };

    port = mkOption {
      type = types.port;
      default = 11480;
      description = "Localhost port for the OpenAI-compatible `mlx_lm.server` endpoint.";
    };

    autoStart = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Start `org.nixos.decknix-local-llm` automatically at login.
        Defaults to false (on-demand) so the 4-bit model weights only occupy
        unified memory when started via `launchctl kickstart -k gui/$(id -u)/org.nixos.decknix-local-llm`.
      '';
    };

    dailyHarvest = mkOption {
      type = types.bool;
      default = true;
      description = "Run `decknix llm harvest` daily at 06:30 local time to refresh datasets and `llm-confidence.json`.";
    };

    weeklyTrain = mkOption {
      type = types.bool;
      default = false;
      description = "Run `decknix llm train` weekly (Sunday 03:00 local time) to adapt the LoRA weights on Apple Silicon.";
    };

    trainIters = mkOption {
      type = types.int;
      default = 400;
      description = "LoRA fine-tuning iterations for scheduled weekly training.";
    };
  };

  config = mkIf cfg.enable {
    # On-demand (or always-on) OpenAI-compatible MLX inference daemon on :11480
    launchd.user.agents.decknix-local-llm = {
      command = "${pkgs.decknix-cli}/bin/decknix llm serve --model ${escapeShellArg cfg.model} --host 127.0.0.1 --port ${toString cfg.port}";
      serviceConfig = {
        RunAtLoad = cfg.autoStart;
        KeepAlive = cfg.autoStart;
        ProcessType = "Background";
        StandardOutPath = "/tmp/decknix-local-llm.log";
        StandardErrorPath = "/tmp/decknix-local-llm.log";
      };
      path = commonPath;
    };

    # Daily secret-scrubbed corpus harvest at 06:30 local time
    launchd.user.agents.decknix-llm-harvest = mkIf cfg.dailyHarvest {
      command = "${pkgs.decknix-cli}/bin/decknix llm harvest";
      serviceConfig = {
        RunAtLoad = false;
        ProcessType = "Background";
        StartCalendarInterval = [
          { Hour = 6; Minute = 30; }
        ];
        StandardOutPath = "/tmp/decknix-llm-harvest.log";
        StandardErrorPath = "/tmp/decknix-llm-harvest.log";
      };
      path = commonPath;
    };

    # Optional weekly Apple Silicon MLX LoRA retraining (Sunday 03:00 local time)
    launchd.user.agents.decknix-llm-train = mkIf cfg.weeklyTrain {
      command = "${pkgs.decknix-cli}/bin/decknix llm train --model ${escapeShellArg cfg.model} --iters ${toString cfg.trainIters}";
      serviceConfig = {
        RunAtLoad = false;
        ProcessType = "Background";
        StartCalendarInterval = [
          { Weekday = 0; Hour = 3; Minute = 0; }
        ];
        StandardOutPath = "/tmp/decknix-llm-train.log";
        StandardErrorPath = "/tmp/decknix-llm-train.log";
      };
      path = commonPath;
    };
  };
}
