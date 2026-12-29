{ config, lib, pkgs, ... }:
#
# GhostHome — Raspberry Pi 5 home-automation server.
#
# The print/scan stack is a temporary guest service on this host
# until a dedicated home-automation workload (Home Assistant /
# Zigbee2MQTT / etc.) takes its place as the headline role; the
# branding (hostname, mDNS publication, log header) is GhostHome
# regardless.
#
# Most of the configuration lives in three profile modules
# (PhysicalServerBase / PrintScanServer / MultiHomedNetworking).
# What stays here is genuinely Pi-5-specific or specific to this
# physical box:
#   - Pi-5 SD-card layout
#   - kernel choice (rationale below)
#   - WiFi network details
#   - the administrator's ssh key
#   - sops file + the per-machine age key
#
{
  imports = [
    # GhostHome is a BCM2712 D0 Pi 5 (Rev 1.1). Select its D0-specific
    # base device tree in every normal GhostHome generation.
    ../../../Modules/Hardware/RaspberryPi5D0
    # The whole HyperNix module-list: every sub-module + every
    # profile, loaded once. Activation is via option-setting
    # below (`hypersw.profiles.X.enable = true`, etc.). See
    # `Modules/default.nix` for the rationale on this shape.
    ../../../Modules
    ./mqtt-lan.nix
    ./zigbee-rollout.nix
  ];

  networking.hostName = "GhostHome";
  system.stateVersion = "25.05";

  services.mosquitto = {
    enable = true;
    persistence = true;
    listeners = [
      {
        address = "127.0.0.1";
        port = 1883;
        settings.allow_anonymous = false;
        users.ghosthome-smoke = {
          passwordFile = config.sops.secrets.GhostHomeMqttSmokePassword.path;
          acl = [ "readwrite #" ];
        };
        users.zigbee2mqtt = {
          passwordFile = "/var/lib/ghosthome-zigbee/mqtt-password";
          acl = [ "readwrite zigbee2mqtt/#" ];
        };
      }
      {
        # Certificate-authenticated clients connect through SSH forwarding.
        address = "127.0.0.1";
        port = 8883;
        omitPasswordAuth = true;
        acl = [ "user home-tpm" "topic readwrite #" ];
        settings = {
          allow_anonymous = false;
          cafile = "/var/lib/ghosthome-mqtt-tpm/ca.crt";
          certfile = "/var/lib/ghosthome-mqtt-tpm/server.crt";
          keyfile = "/var/lib/ghosthome-mqtt-tpm/server.key";
          require_certificate = true;
          use_identity_as_username = true;
        };
      }
    ];
  };

  services.zigbee2mqtt = {
    enable = true;
    settings = {
      serial = {
        adapter = "zstack";
        port = "tcp://tubeszb-cc2652p7-poe-2023.local:6638";
      };
      mqtt = {
        server = "mqtt://127.0.0.1:1883";
        user = "zigbee2mqtt";
        password = "!secret.yaml mqtt_password";
      };
      advanced = {
        channel = 25;
        pan_id = 52349;
        ext_pan_id = [ 54 148 225 73 166 4 120 213 ];
        network_key = "!secret.yaml network_key";
      };
      frontend.enabled = false;
      homeassistant.enabled = false;
    };
  };

  # Filesystems — RPi5 SD-card layout (same NIXOS_SD / FIRMWARE
  # labels the sd-image-aarch64 module emits as on Pi 4). Switch
  # to NVMe-by-uuid once we move off SD.
  fileSystems."/" = {
    device = "/dev/disk/by-label/NIXOS_SD";
    fsType = "ext4";
  };
  fileSystems."/boot/firmware" = {
    device = "/dev/disk/by-label/FIRMWARE";
    fsType = "vfat";
  };

  # Bootloader: direct EEPROM kernel boot via nvmd's loader
  # (`boot.loader.raspberry-pi.bootloader = "kernel"`). The
  # firmware partition holds the kernel image + initrd + cmdline
  # directly; the Pi 5 EEPROM loads them and jumps into Linux
  # with no u-boot in the chain.
  #
  # Why no u-boot: upstream u-boot's Pi 5 USB-MSD support is
  # broken — RP1/PCIe driver isn't there, so u-boot hangs trying
  # to enumerate the USB SSD on Pi 5 (SUSE engineers' explicit
  # 2025-11 statement). The Pi 5 EEPROM itself reads USB fine, so
  # skipping u-boot dodges the only problem layer.
  #
  # Generation retention: 3 (last three system generations are
  # kept under /boot/firmware/nixos/<N>/ for manual rollback —
  # mount the FAT partition on another box, copy a previous gen's
  # files over the FAT root to recover from a bad upgrade).
  boot.loader.raspberry-pi.bootloader = "kernel";
  boot.loader.raspberry-pi.configurationLimit = 3;

  # (Second workaround for nvmd's linux-kernel.target read at
  # loader/raspberrypi/default.nix:535 was reverted — attempts via
  # mkForce and via stdenv-hostPlatform overlay both surfaced a
  # downstream "expected a set but found null" error in the module
  # system. Reverting for now to isolate whether that null error
  # was ours or was already latent; the linux-kernel error will
  # re-surface on the next eval and we can chase it fresh.)

  # Kernel comes from nvmd's Pi-5-vendor package
  # (linuxPackages_rpi5, Foundation patch series) — set by
  # raspberry-pi-5.base in flake.nix. Their binary cache at
  # nixos-raspberrypi.cachix.org has it prebuilt, so we don't
  # pay the rebuild cost we'd have paid going through
  # nixpkgs' uncached linuxPackages_rpi5.

  # Headless boot tweaks — same rationale as the Pi 4 config but
  # without the brownout-mitigation bundle. Pi 5's PMIC + 5 V power
  # path are well-behaved out of the box, so we don't ship the
  # boot-stability-probe staged peripheral bring-up nor the
  # vcgencmd throttle-history sampler. Re-add if we actually
  # observe brownout symptoms.
  boot.kernelParams = [
    # vc4-drm hang workaround (Pi 5). The Pi-vendor kernel's vc4
    # GPU driver has a non-deterministic init-order race on
    # BCM2712 that wedges in initrd at IOMMU attach time when
    # parallel service init creates enough pressure (matched
    # exactly by nvmd/nixos-raspberrypi#57 + several other open
    # upstream issues; no kernel-side fix as of mid-2026).
    # Provisioning image worked because its service set was
    # small enough to win the race by luck; the live config
    # consistently loses it. Disable the vc4 / V3D stack at
    # module-load time — headless server, we don't need the
    # GPU. Crucially we do NOT blacklist drm / drm_kms_helper:
    # those are the DRM core that simpledrm rides on, and we
    # want simpledrm to take over the firmware framebuffer so
    # HDMI text output keeps working without vc4.
    "modprobe.blacklist=vc4,vc4_kms_v3d,v3d"

    # ramoops kernel-cmdline reservation removed. The address
    # `0x08000000` (128 MB) was Pi-4-inherited; on Pi 5 it sits
    # adjacent to firmware-patched reserved-memory nodes
    # (`blconfig`, `blpubkey`) whose runtime placement we don't
    # control, and the kernel's own ramoops documentation pairs
    # this canonical address with `mem=128M` (which caps RAM
    # below the reservation) — a pairing we never had. Plausible
    # contributor to the vc4 race in addition to the GPU driver
    # bug itself. Re-add later via the device-tree
    # `reserved-memory` node form (which participates in early
    # memblock setup) or at a high address well clear of Pi 5
    # firmware reservations.
  ];

  # Disable the BT/camera kernel modules. Pi 5 uses a similar
  # BCM43xx WiFi/BT silicon and the same camera-ribbon CSI on
  # bcm2835_v4l2; blacklisting BT trims a small amount of init
  # work and protects against any camera-ribbon probing on a
  # board with no camera attached.
  #
  # vc4 / v3d additions are the workaround discussed in
  # boot.kernelParams above; redundant with `modprobe.blacklist=`
  # there but ensures the running system also refuses to load
  # them if something tries via modprobe later.
  boot.blacklistedKernelModules = [
    "btbcm" "hci_uart" "bluetooth"
    "bcm2835_v4l2" "bcm2835_mmal_vchiq"
    "vc4" "vc4_kms_v3d" "v3d"
  ];
  hardware.bluetooth.enable = false;

  # With vc4 blacklisted we lose the full KMS path, so HDMI text
  # output would go dark. simpledrm rides on the firmware-set
  # framebuffer (the one the EEPROM/start.elf programmed before
  # Linux took over) and exposes it as /dev/fb0 + DRM, which is
  # all the kernel console and getty need. Load it early so the
  # console is live from initrd; we don't get mode-set, resize,
  # or hot-plug, but for a headless server that's only ever
  # looked at via HDMI as a recovery probe, that's exactly the
  # tradeoff we want — no GPU driver, no race, but a readable
  # console if you plug a monitor in.
  boot.initrd.kernelModules = [ "simpledrm" ];

  # Wireless: the AP we attach to. Pi 5's BCM4345 onboard radio
  # supports the same WPA2-PPSK / 5 GHz the Pi 4 uses — same
  # network entry, same hidden-SSID quirk.
  networking.wireless = {
    enable = true;
    secretsFile = config.sops.templates."wpa-secrets".path;
    extraConfig = "p2p_disabled=1";
    networks."HyperAir.IotPsk" = {
      pskRaw = "ext:psk_iot";
      hidden = true;
    };
  };
  systemd.services.wpa_supplicant = {
    after = [ "sops-nix.service" ];
    wants = [ "sops-nix.service" ];
  };

  # Expand root partition to fill the SD card on first boot.
  boot.growPartition = true;

  # ── Secrets (sops-nix) ──
  # Per-machine sops file. The template was seeded from the Pi 4
  # config but needs to be re-encrypted to GhostHome's age key
  # (derived from the host's ssh ed25519 key, available after
  # first boot). Until that's done, the bot / alerts / wpa_
  # supplicant services will fail to start with sops decrypt
  # errors — expected before initial provisioning.
  sops = {
    defaultSopsFile = ./secrets/secrets.yaml;
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

    # Naming convention: UpperCamelCase, <Owner><LocalName> — see
    # the matching block in PrintScanServerPi4's configuration.nix
    # for the full reasoning. Keep the same names across machines
    # so the profile wiring is uniform.
    secrets.MonitoringTelegramBotToken = {};
    # Always-channel: bot's C# normaliser accepts bare positive id
    # and prepends "-100" if missing.
    secrets.MonitoringTelegramAlertsChatId = {};
    secrets.MonitoringTelegramLogChatId = {};
    secrets.PrintScanTelegramBotToken = {};
    secrets.MachineWifiPsk = {};
    secrets.GhostHomeMqttSmokePassword = {
      sopsFile = ./secrets/mqtt-smoke.json;
      format = "binary";
      restartUnits = [ "mosquitto.service" ];
    };

    templates."wpa-secrets" = {
      # `psk_iot` is the wpa_supplicant-internal variable name
      # referenced by `pskRaw = "ext:psk_iot"`, not the sops key.
      content = "psk_iot=${config.sops.placeholder."MachineWifiPsk"}";
      owner = "wpa_supplicant";
    };
  };

  # ── Profile wiring ──
  # AnyMachineBase carries everything every NixOS host we run
  # wants — auto-rebuild, telegram-alerts, sshd, the admin user,
  # and on non-container hosts also redistributable firmware,
  # zram, swap, /tmp on tmpfs, noatime on /. The container-only
  # gate means it imports cleanly into nspawn configs too;
  # everything below the gate auto-skips for them.
  hypersw.profiles.anyMachineBase = 
  {
    enable = true;
    administrator =
    {
      name = "administrator";
      authorizedKeys =
      [
        "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBLESV1KGuOruuV5JdUr8wS8iQyIfEeYdJz2MC5zNCOjoTqzJpA3j5e3kdXbyFczRK25o5bFlThHzK2kmwmCE4zE= HyperJetHv/Work/GhostPrint"
        "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBG5/SEdsatV3BOqKozTva77onboIdrQpd5RNZrIqZx07ax3i5sisPs12B0CmjCrbfVrRS6Oomr3MUi06hVpCIgU= HyperJetHv/Home"
      ];
    };
    alerts =
    {
      tokenFile        = config.sops.secrets.MonitoringTelegramBotToken.path;
      alertsChatIdFile = config.sops.secrets.MonitoringTelegramAlertsChatId.path;
      logChatIdFile    = config.sops.secrets.MonitoringTelegramLogChatId.path;
    };
    autoUpgrade.cadence = "weekly";
    localFlake.configurationName = "GhostHome";
  };

  # Pi-host-side networking — networkd, per-interface DHCP/
  # routing, ARP-strict sysctls + iptables CONNMARK source
  # routing for the end0+wlan0 dual-interface bridge case, Avahi
  # mDNS publication of `ghosthome.local`, resolved as stub
  # resolver. Re-enabled here because the first phase-1 attempt
  # disabled it along with printScanServer; that was overzealous
  # — multiHomedNetworking has no x86_64 build dependencies and
  # is genuinely required for the Pi to be reachable on the LAN
  # by hostname.
  hypersw.profiles.multiHomedNetworking.enable = true;
  hypersw.system.wifiRecovery = {
    enable = true;
    interface = "wld0";
    wiredInterface = "end0";
  };

  # `sudo nixos-rebuild-boot-once --flake /etc/nixos#default` —
  # stages a candidate kernel via Pi 5 tryboot, power-cycle reverts.
  # First use will be the mainline-kernel migration; see the module
  # header for the full workflow rationale.
  hypersw.system.bootOnceRaspberryPi.enable = true;

  # Weekly upgrade uses the sandbox-first transactional flow — never
  # advances /etc/nixos/flake.lock unless the sandbox actually builds.
  # Replaces stock nixos-upgrade. See the module docstring for the
  # full failure-mode analysis + why we don't reuse the candidate
  # quartet (operator-owned).
  hypersw.system.autoUpgradeTransactional.enable = true;

  # ── PrintScanServer (workload, not infrastructure) ─────────
  # Activated in two stages — see commit history for the
  # rationale, but in short: the EpkowaScanner module pulls in
  # x86_64-linux plugin derivations that aren't cached on
  # cache.nixos.org (unfree, Hydra skips them), so the first
  # activation needs qemu-x86_64 binfmt pre-registered. Stage 1
  # set `registerX86_64Binfmt = true` on its own; stage 2 (this
  # commit) flips the full profile. The explicit binfmt opt-in
  # is no longer needed (it defaults to the scanner's `enable`
  # value, which is true once the profile is on) — drop it once
  # this lands cleanly.
  hypersw.profiles.printScanServer = {
    enable = true;
    bot = {
      tokenFile = config.sops.secrets.PrintScanTelegramBotToken.path;
      allowedUsers = [
        { id = 1398173959; name = "hypersw"; }
        { id = 2074641026; name = "ol"; }
        { id = 6935307009; name = "alice"; }
      ];
    };
  };

  # No `hypersw.services.laserjet-printer.serial` set — the
  # CUPS queue binds by model only (HP/LaserJet P2015 Series),
  # so any P2015 attached via USB on this host just works. Pin
  # to a serial here if a second identical printer ever joins
  # the bus and needs disambiguating.
}
