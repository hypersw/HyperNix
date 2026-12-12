{ config, lib, pkgs, utils, ... }:
let
  cfg = config.hypersw.system.wifiRecovery;
  telemetry = config.hypersw.services.telegram-alerts;
  interfaceName = lib.types.strMatching "[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}";
  check = pkgs.writeShellApplication {
    name = "wifi-recovery";
    runtimeInputs = [ pkgs.coreutils pkgs.iw pkgs.systemd pkgs.util-linux ];
    text = builtins.readFile ./check.sh;
  };
in
{
  options.hypersw.system.wifiRecovery = {
    enable = lib.mkEnableOption ''
      cooldown-limited graceful recovery reboots during sustained Wi-Fi outages.
      Create /var/lib/wifi-recovery/inhibit to suspend monitoring during
      maintenance, and remove it to start a fresh observation window
    '';
    interface = lib.mkOption {
      type = interfaceName;
      default = "wlan0";
      description = "Wi-Fi interface managed by wpa_supplicant.service.";
    };
    wiredInterface = lib.mkOption {
      type = lib.types.nullOr interfaceName;
      default = null;
      description = "Ethernet interface whose carrier suppresses recovery reboots.";
    };
    outageSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "Minimum duration of confirmed Wi-Fi disconnection before requesting a reboot.";
    };
    cooldownSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 21600;
      description = "Minimum time between automatic reboot requests. After a boot, uptime is used as a conservative lower bound.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !config.boot.isContainer && config.networking.wireless.enable;
        message = "wifiRecovery requires a host using networking.wireless (wpa_supplicant).";
      }
      {
        assertion = telemetry.enable;
        message = "wifiRecovery requires Telegram telemetry for persistent offline logging.";
      }
    ];

    systemd.timers.wifi-recovery = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "1min";
        AccuracySec = "5s";
      };
    };

    systemd.services.wifi-recovery = {
      description = "Request a bounded reboot if the Wi-Fi link stays disconnected";
      after = [ "wpa_supplicant.service" "sops-nix.service" ];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "45s";
        RuntimeDirectory = "wifi-recovery";
        RuntimeDirectoryPreserve = "yes";
        RuntimeDirectoryMode = "0700";
        StateDirectory = "wifi-recovery";
        StateDirectoryMode = "0700";
        ExecStart = utils.escapeSystemdExecArgs [
          (lib.getExe check)
          cfg.interface
          (if cfg.wiredInterface == null then "-" else cfg.wiredInterface)
          (toString cfg.outageSeconds)
          (toString cfg.cooldownSeconds)
          (if telemetry.enable then toString telemetry.enqueueLog else lib.getExe' pkgs.coreutils "true")
        ];
      };
    };
  };
}
