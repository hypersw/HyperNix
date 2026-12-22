{ config, lib, pkgs, ... }:

let
  backup = "/var/lib/ghosthome-backup";
  git = lib.getExe pkgs.git;
  zigbee = config.services.zigbee2mqtt;
in
{
  systemd.tmpfiles.rules = [
    "d ${backup} 0700 root root -"
    "d /var/lib/ghosthome-zigbee 0700 root root -"
  ];

  systemd.services.ghosthome-backup-init = {
    # TODO: Clone the designated recovery repository once a source is selected.
    description = "Initialize a fresh GhostHome recovery repository";
    serviceConfig.Type = "oneshot";
    script = ''
      set -eu
      umask 077
      if test -d ${backup}/.git; then
        exec ${git} -C ${backup} rev-parse --verify HEAD
      fi
      if test -n "$(${lib.getExe' pkgs.findutils "find"} ${backup} -mindepth 1 -maxdepth 1 -print -quit)"; then
        echo "Recovery directory already contains files. Restore its Git history explicitly." >&2
        exit 1
      fi
      ${git} init -b main ${backup}
      ${git} -C ${backup} -c user.name=GhostHome -c user.email=ghosthome@localhost \
        commit --allow-empty -m "Initialize local recovery repository"
    '';
  };

  assertions = lib.optionals zigbee.enable [
    {
      assertion = lib.hasPrefix "tcp://" (zigbee.settings.serial.port or "")
        && (zigbee.settings.serial.adapter or null) == "zstack"
        && (zigbee.settings.advanced.channel or null) != null
        && builtins.isInt (zigbee.settings.advanced.pan_id or null)
        && builtins.isList (zigbee.settings.advanced.ext_pan_id or null)
        && builtins.length zigbee.settings.advanced.ext_pan_id == 8
        && (zigbee.settings.advanced.network_key or null) == "!secret.yaml network_key"
        && (zigbee.settings.mqtt.password or null) == "!secret.yaml mqtt_password";
      message = "GhostHome Zigbee requires an explicit TCP Z-Stack endpoint, network settings and runtime secrets.";
    }
  ];

  systemd.services.zigbee2mqtt = lib.mkIf zigbee.enable {
    requires = [ "mosquitto.service" ];
    after = [ "mosquitto.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig.ReadWritePaths = [ "/var/lib/ghosthome-zigbee" ];
    # Run as root to verify the private Git repository and consume the one-time approval.
    serviceConfig.ExecStartPre = lib.mkBefore [
      "+${pkgs.writeShellScript "ghosthome-zigbee-preflight" ''
        set -eu
        fail() { echo "GhostHome Zigbee provisioning: $*" >&2; exit 1; }
        ${git} -C ${backup} rev-parse --verify HEAD >/dev/null ||
          fail "initialize or restore the recovery repository first"
        mode_file="/var/lib/ghosthome-zigbee/commissioning-mode"
        test -s "$mode_file" || fail "record a new or existing network decision first"
        secret_file="/var/lib/ghosthome-zigbee/secret.yaml"
        test -s "$secret_file" || fail "install Zigbee network and MQTT secrets first"
        ${lib.getExe' pkgs.coreutils "install"} -m 0600 -o zigbee2mqtt -g zigbee2mqtt \
          "$secret_file" "${zigbee.dataDir}/secret.yaml"
        case "$(${lib.getExe' pkgs.coreutils "cat"} "$mode_file")" in
          new)
            if test -e "${zigbee.dataDir}/database.db" || test -e "${zigbee.dataDir}/coordinator_backup.json"; then
              fail "existing state requires existing mode"
            fi
            echo existing > "$mode_file"
            ;;
          existing)
            test -s "${zigbee.dataDir}/database.db" && test -s "${zigbee.dataDir}/coordinator_backup.json" ||
              fail "restore the device database and coordinator backup before starting"
            ;;
          *) fail "commissioning-mode must contain new or existing" ;;
        esac
      '' }"
    ];
  };
}
