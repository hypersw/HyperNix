{ nixpkgs, microvm }:
cfg:
nixpkgs.lib.nixosSystem {
  modules = [
    microvm.nixosModules.microvm
    ({ lib, pkgs, ... }: {
      nixpkgs.hostPlatform = "x86_64-linux";
      nixpkgs.config.allowUnfreePredicate = pkg:
        builtins.elem (lib.getName pkg) [
          "nvidia-x11"
          "nvidia-kernel-modules"
        ];

      system.stateVersion = "25.11";

      microvm = {
        hypervisor = "qemu";
        qemu.machine = "q35";
        # Boot the headless worker without executing PCI device option ROMs.
        qemu.extraArgs = [ "-global" "vfio-pci.rombar=0" ];
        socket = "control.sock";
        mem = cfg.memoryMiB;
        vcpu = cfg.vcpu;

        devices = map (path: { bus = "pci"; inherit path; }) cfg.pciDevices;
        interfaces = [ { type = "user"; id = "net0"; mac = cfg.macAddress; } ];
        forwardPorts = [ {
          host.address = if cfg.sshSocketActivation then "127.0.0.1" else cfg.sshHostAddress;
          host.port = if cfg.sshSocketActivation then cfg.sshBackendPort else cfg.sshHostPort;
          guest.port = 22;
        } ];

        # Keep the writable store, Nix database, SSH identity and home on one volume.
        writableStoreOverlay = "/nix/var";
        volumes = [ {
          image = cfg.stateDiskImage;
          mountPoint = "/nix/var";
          autoCreate = false;
        } ];
      };

      networking = {
        hostName = cfg.name;
        useDHCP = true;
      };

      hardware.graphics.enable = true;
      services.xserver.videoDrivers = [ "nvidia" ];
      hardware.nvidia = {
        open = lib.mkDefault false;
        modesetting.enable = false;
        nvidiaSettings = false;
      };

      users.mutableUsers = false;
      # The guest is administered through NixOS configuration. Its sole SSH user has a key and no wheel access.
      users.allowNoPasswordLogin = true;
      users.users.${cfg.guestUser} = {
        isNormalUser = true;
        home = "/nix/var/home/${cfg.guestUser}";
        extraGroups = [ "video" "render" ];
        openssh.authorizedKeys.keys = cfg.authorizedKeys;
      };

      services.openssh = {
        enable = true;
        hostKeys = [ { path = "/nix/var/ssh_host_ed25519_key"; type = "ed25519"; } ];
        settings = {
          AllowUsers = [ cfg.guestUser ];
          PermitRootLogin = "no";
          PasswordAuthentication = false;
          KbdInteractiveAuthentication = false;
        };
      };

      nix.settings.experimental-features = [ "nix-command" "flakes" ];
      environment.systemPackages = with pkgs; [ ffmpeg git pciutils ];
    })
  ] ++ cfg.guestModules;
}
