{ config, lib, pkgs, hypernixGpuWorkerGuest, ... }:
let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.hypersw.services.gpuWorkerVm;
  runner = (hypernixGpuWorkerGuest cfg).config.microvm.declaredRunner;
  sshListener = "${cfg.name}-ssh";
  devicePaths = lib.concatMapStringsSep " " lib.escapeShellArg cfg.pciDevices;
  readlink = lib.getExe' pkgs.coreutils "readlink";

  # Access to a legacy VFIO node grants access to the whole IOMMU group.
  checkGroup = pkgs.writeShellScript "gpu-worker-vfio-group" ''
    shopt -s nullglob
    members=(/sys/kernel/iommu_groups/"$1"/devices/*)
    test "''${#members[@]}" -gt 0 || exit 1
    for member in "''${members[@]}"; do
      case "''${member##*/}" in
        ${lib.concatStringsSep "|" cfg.pciDevices}) ;;
        *) exit 1 ;;
      esac
    done
  '';

  checkDevices = pkgs.writeShellScript "gpu-worker-check-devices" ''
    set -eu
    for node in /dev/kvm /dev/vfio/vfio; do
      if [[ ! -r "$node" || ! -w "$node" ]]; then
        echo "Cannot access $node as $USER" >&2
        exit 1
      fi
    done
    for device in ${devicePaths}; do
      if [[ ! -e "/sys/bus/pci/drivers/vfio-pci/$device" ]]; then
        echo "$device must already be bound to vfio-pci" >&2
        exit 1
      fi
      group=$(${readlink} "/sys/bus/pci/devices/$device/iommu_group")
      group="''${group##*/}"
      if ! ${checkGroup} "$group"; then
        echo "VFIO group $group for $device includes an unconfigured PCI device" >&2
        exit 1
      fi
      node="/dev/vfio/$group"
      if [[ ! -r "$node" || ! -w "$node" ]]; then
        echo "Cannot access $node as $USER. Check the GPU worker's VFIO permissions." >&2
        exit 1
      fi
    done
  '';

  # Publish the disk only after formatting succeeds. A failed first start can be retried.
  prepareDisk = pkgs.writeShellScript "gpu-worker-prepare-disk" ''
    set -eu
    image=${lib.escapeShellArg cfg.stateDiskImage}
    if [[ -e "$image" ]]; then
      exit 0
    fi
    temporary=$(${lib.getExe' pkgs.coreutils "mktemp"} -- "$image.XXXXXX")
    trap '${lib.getExe' pkgs.coreutils "rm"} -f -- "$temporary"' EXIT
    ${lib.getExe' pkgs.coreutils "truncate"} -s ${toString cfg.stateDiskMiB}M -- "$temporary"
    ${lib.getExe' pkgs.e2fsprogs "mkfs.ext4"} -F -m 0 "$temporary"
    ${lib.getExe' pkgs.coreutils "ln"} -T -- "$temporary" "$image"
  '';

  proxySsh = pkgs.writeShellScript "gpu-worker-proxy-ssh" ''
    # SLiRP opens its listener before the guest's SSH server is ready.
    while (( SECONDS < 90 )); do
      if ${lib.getExe' pkgs.openssh "ssh-keyscan"} -T 1 -t ed25519 \
        -p ${toString cfg.sshBackendPort} 127.0.0.1 </dev/null >/dev/null 2>&1; then
        exec ${lib.getExe pkgs.socat} STDIO TCP4:127.0.0.1:${toString cfg.sshBackendPort}
      fi
      sleep 1
    done
    echo "GPU worker SSH did not become ready within 90 seconds" >&2
    exit 1
  '';
in
{
  options.hypersw.services.gpuWorkerVm = {
    enable = mkEnableOption "an on-demand NVIDIA GPU worker MicroVM";

    name = mkOption {
      type = types.strMatching "[a-z][a-z0-9-]{0,30}";
      default = "gpu-worker";
      description = "Guest hostname, system unit name and state directory name.";
    };

    serviceUser = mkOption {
      type = types.strMatching "[a-z_][a-z0-9_-]{0,30}";
      default = cfg.name;
      defaultText = lib.literalExpression "config.hypersw.services.gpuWorkerVm.name";
      description = "Dedicated host system account for the QEMU process.";
    };

    vfioGroup = mkOption {
      type = types.strMatching "[a-z_][a-z0-9_-]{0,30}";
      default = "gpu-worker-vfio";
      description = "Host Unix group granted access to the configured VFIO device groups.";
    };

    pciDevices = mkOption {
      type = types.nonEmptyListOf (types.strMatching "[0-9a-f]{4}:[0-9a-f]{2}:[01][0-9a-f]\\.[0-7]");
      description = "PCI addresses of the GPU and all devices in its IOMMU group, already bound to vfio-pci.";
    };

    guestUser = mkOption {
      type = types.str;
      default = "gpu";
      description = "Unprivileged guest SSH account.";
    };

    authorizedKeys = mkOption {
      type = types.nonEmptyListOf types.str;
      description = "Public keys authorized to log in over SSH.";
    };

    sshHostAddress = mkOption {
      type = types.strMatching "[0-9]{1,3}(\\.[0-9]{1,3}){3}";
      default = "127.0.0.1";
      description = "Host IPv4 address on which to listen for guest SSH connections.";
    };

    sshHostPort = mkOption {
      type = types.ints.between 1024 65535;
      default = 2227;
      description = "Host TCP port forwarded to guest SSH.";
    };

    sshSocketActivation = mkEnableOption "starting the GPU worker on an incoming SSH connection";

    sshBackendPort = mkOption {
      type = types.ints.between 1024 65535;
      default = 2228;
      description = "Loopback port owned by QEMU when SSH socket activation is enabled.";
    };

    macAddress = mkOption {
      type = types.strMatching "[0-9a-fA-F]{2}(:[0-9a-fA-F]{2}){5}";
      default = "02:00:00:00:22:27";
      description = "MAC address of the guest's user-mode NIC.";
    };

    vcpu = mkOption {
      type = types.ints.positive;
      default = 6;
      description = "Number of guest vCPUs.";
    };

    memoryMiB = mkOption {
      type = types.ints.positive;
      default = 16384;
      description = "Guest RAM in MiB.";
    };

    stateDiskImage = mkOption {
      type = types.strMatching "[^'\n\r]+";
      default = "state.img";
      description = "Raw state image path, absolute or relative to the system unit's state directory.";
    };

    stateDiskMiB = mkOption {
      type = types.ints.positive;
      default = 131072;
      description = "Size of the sparse state image at creation in MiB.";
    };

    guestModules = mkOption {
      type = types.listOf types.deferredModule;
      default = [ ];
      description = "Additional NixOS modules for the guest, including driver or tool overrides.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = pkgs.stdenv.hostPlatform.system == "x86_64-linux";
        message = "gpuWorkerVm requires an x86_64-linux host.";
      }
      {
        assertion = lib.length cfg.pciDevices == lib.length (lib.unique cfg.pciDevices);
        message = "gpuWorkerVm.pciDevices must contain unique PCI addresses.";
      }
      {
        assertion = !cfg.sshSocketActivation || cfg.sshHostPort != cfg.sshBackendPort;
        message = "gpuWorkerVm requires distinct frontend and backend SSH ports for socket activation.";
      }
    ];

    users.groups.${cfg.vfioGroup} = { };
    users.users.${cfg.serviceUser} = {
      isSystemUser = true;
      group = cfg.vfioGroup;
    };

    services.udev.extraRules = ''
      SUBSYSTEM=="vfio", KERNEL=="[0-9]*", PROGRAM=="${checkGroup} %k", GROUP="${cfg.vfioGroup}", MODE="0660"
    '';

    # Refresh the specific group before claiming it, including after libvirt used it.
    systemd.services."${cfg.name}-vfio-permissions" = {
      description = "Refresh permissions on the GPU worker's VFIO groups";
      wants = [ "systemd-udev-trigger.service" ];
      after = [ "systemd-udevd.service" "systemd-udev-trigger.service" ];
      serviceConfig.Type = "oneshot";
      script = ''
        declare -A refreshed=()
        for device in ${devicePaths}; do
          link="/sys/bus/pci/devices/$device/iommu_group"
          if [[ -L "$link" ]]; then
            group=$(${readlink} "$link")
            group="''${group##*/}"
            if [[ ! -v refreshed[$group] ]]; then
              ${pkgs.systemd}/bin/udevadm trigger --settle --action=change \
                --subsystem-match=vfio --sysname-match="$group"
              refreshed[$group]=1
            fi
          fi
        done
      '';
    };

    systemd.services.${cfg.name} = {
      description = "GPU worker MicroVM";
      requires = [ "${cfg.name}-vfio-permissions.service" ];
      after = [ "${cfg.name}-vfio-permissions.service" ];
      serviceConfig = {
        Type = "exec";
        User = cfg.serviceUser;
        SupplementaryGroups = [ "kvm" ];
        # VFIO pins guest RAM for DMA, which exceeds systemd's default memlock limit.
        LimitMEMLOCK = "infinity";
        StateDirectory = cfg.name;
        StateDirectoryMode = "0700";
        WorkingDirectory = "/var/lib/${cfg.name}";
        UMask = "0077";
        ExecStartPre = [ checkDevices prepareDisk ];
        ExecStart = "${runner}/bin/microvm-run";
        ExecStop = "${runner}/bin/microvm-shutdown";
        TimeoutStopSec = "90s";
      };
    };

    systemd.sockets.${sshListener} = mkIf cfg.sshSocketActivation {
      description = "Wake the GPU worker for SSH";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${cfg.sshHostAddress}:${toString cfg.sshHostPort}" ];
      socketConfig.Accept = true;
    };

    # One instance per accepted connection. If the GPU is busy and the VM
    # fails to start, systemd closes that connection and keeps listening.
    systemd.services."${sshListener}@" = mkIf cfg.sshSocketActivation {
      description = "Proxy an SSH connection to the GPU worker";
      bindsTo = [ "${cfg.name}.service" ];
      after = [ "${cfg.name}.service" ];
      partOf = [ "${sshListener}.socket" ];
      serviceConfig = {
        DynamicUser = true;
        StandardInput = "socket";
        StandardOutput = "inherit";
        StandardError = "journal";
        ExecStart = proxySsh;
      };
    };
  };
}
