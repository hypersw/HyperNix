{
  description = "HyperNix — personal nix tools, modules, and machine configs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixos-hardware.url = "github:NixOS/nixos-hardware";

    # External flake dependencies only — no path: sub-flakes.
    # Internal modules/packages are plain nix files imported directly.
    microvm.url = "github:astro/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";

    sops-nix.url = "github:Mic92/sops-nix";
    sops-nix.inputs.nixpkgs.follows = "nixpkgs";

    # Pi 4 + Pi 5 NixOS support. Carries Pi-vendor kernels
    # (linuxPackages_rpi{4,5}) plus a bootloader module that
    # supports direct EEPROM kernel boot
    # (`boot.loader.raspberry-pi.bootloader = "kernel"`) with
    # multi-generation retention in the firmware partition.
    #
    # Required for Pi 5 specifically: upstream u-boot's Pi 5
    # USB-MSD support is broken (RP1/PCIe issues — SUSE engineers'
    # explicit position 2025-11), so any USB-booting Pi 5 must
    # skip u-boot. We use the same loader uniformly on Pi 4 too
    # for fleet consistency.
    #
    # Follow our nixpkgs (nixos-unstable) rather than nvmd's
    # pinned 25.11. Cost: we miss nvmd's binary cache for the
    # Pi-vendor kernel (their cache is keyed on 25.11 builds), so
    # the kernel rebuilds from source on each nixpkgs bump — the
    # same property we used to avoid by going mainline. We accept
    # the rebuild cost in exchange for not having to track two
    # nixpkgs versions across the fleet; telemetry alerts on
    # rebuild failure already cover us if a kernel rev breaks.
    # NOTE: we DO NOT follow `nixos-raspberrypi.inputs.nixpkgs` to our
    # `nixpkgs` — leaving nvmd on its own pinned nixpkgs (nixos-25.11)
    # is what makes the vendor-kernel derivation hash match nvmd's CI
    # build and substitutable from https://nixos-raspberrypi.cachix.org.
    # Each `nixos-raspberrypi.lib.nixosSystem` call below explicitly
    # passes `nixpkgs = nixpkgs` so the SYSTEM eval (userland) still
    # comes from our fresh nixos-unstable; only `boot.kernelPackages`
    # is reached through a separately-built `vendorPkgs` set anchored
    # to `nixos-raspberrypi.inputs.nixpkgs` (i.e. nvmd's 25.11), which
    # is the input the cache is keyed on.
    # FORKED to hypersw/nixos-raspberrypi (develop branch). The
    # upstream nvmd flake carries a `boot.loader.kernelFile` setter
    # in modules/system/boot/loader/raspberrypi/default.nix that
    # reads either `config.boot.kernelPackages.kernel.target` (on
    # release >= 26.11) or `pkgs.stdenv.hostPlatform.linux-kernel.target`
    # (older) — both attribute paths have been unstable across
    # rolling nixpkgs revs. Our fork just hardcodes `"Image"` in
    # that setter, which is correct for the entire bcm27{11,12}
    # fleet. See the fork's commit for full context.
    #
    # Unpin path: watch for nvmd landing their own fix on develop
    # (or accepting an override option), rebase our fork onto it,
    # then either delete the fork and point back at
    # `github:nvmd/nixos-raspberrypi/develop`, or ff-forward the
    # fork silently.
    nixos-raspberrypi.url = "github:hypersw/nixos-raspberrypi/develop";
  };

  outputs = { self, nixpkgs, nixos-hardware, microvm, sops-nix, nixos-raspberrypi }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" ];
      # The Pi vendor kernels ship their matching ZFS kernel module through
      # boot.kernelPackages. Keep userspace on that exact ZFS release too;
      # current nixpkgs rejects mixed module/userspace versions.
      vendorKernelZfs = { config, lib, pkgs, ... }:
        let
          vendorZfs = config.boot.kernelPackages.${pkgs.zfs.kernelModuleAttribute};
        in {
          # Vendor kernels do not expose nixpkgs' buildDTBs passthru. Give
          # image variants the staging-safe value while leaving each machine's
          # explicit device-tree policy authoritative.
          hardware.deviceTree.enable = lib.mkDefault true;

          boot.zfs = {
            package = vendorZfs;
            modulePackage = vendorZfs;
          };
        };
    in
    {
      # ── Packages ──
      # Each package lives in its own sibling package.nix and is imported here.
      # Not flake `path:` inputs (those need lock entries and break `nix flake
      # check`); plain `import` of a .nix file is just a function call.
      packages = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          closefrom3 = import ./Util/CloseFrom3/package.nix { inherit pkgs; };
          printScanShared = import ./Modules/PrintersScanners/Shared/package.nix { inherit pkgs; };
          printScanDaemon = import ./Modules/PrintersScanners/Daemon/package.nix { inherit pkgs; sharedPackage = printScanShared; };
          printScanBot = import ./Modules/PrintersScanners/TelegramBot/package.nix { inherit pkgs; sharedPackage = printScanShared; };
          printScanRenderer = import ./Modules/PrintersScanners/Renderer/package.nix { inherit pkgs; };
          wsl1Exec = pkgs.callPackage ./Modules/Programs/Wsl1Exec/package.nix { };
        in {
          Util-CloseFrom3 = closefrom3;
          Git-SshAskpassCredentialHelper = import ./Git/SshAskpassCredentialHelper/package.nix { inherit pkgs closefrom3; };
          Git-SpaceGitCredential = import ./Git/SpaceGitCredential/package.nix { inherit pkgs; };
          Git-AskpassSafe = import ./Git/AskpassSafe/package.nix { inherit pkgs closefrom3; };
          # git that mines commit hashes with a chosen prefix (`git config
          # mine.prefix 0000000`), bundled with its CPU/GPU miner. Also exposed
          # separately so a consumer can pair them differently.
          # See Git/CommitMiner/README.md.
          Git-CommitMiner = import ./Git/CommitMiner/package.nix { inherit pkgs; };
          Git-CommitMiner-Git = import ./Git/CommitMiner/git.nix { inherit pkgs; };
          Git-CommitMiner-Miner = pkgs.callPackage ./Git/CommitMiner/Miner/package.nix { };
          Modules-PrintersScanners-Shared = printScanShared;
          Modules-PrintersScanners-Daemon = printScanDaemon;
          Modules-PrintersScanners-TelegramBot = printScanBot;
          Modules-PrintersScanners-Renderer = printScanRenderer;
          # Bottom (`btm`) patched for strict-overcommit hosts: per-process
          # PrivCmt + Fp columns and a Committed_AS/CommitLimit gauge,
          # auto-shown when vm.overcommit_memory == 2. Same derivation the
          # NixOS module installs. Run directly via:
          #   nix run github:hypersw/HyperNix#Modules-System-Btm-Fork
          Modules-System-Btm-Fork = import ./Modules/System/Btm/package.nix { inherit pkgs; };
          # Builds a JetBrains IDE from a Linux tarball given by path, no nix-ld, and starts it:
          #   nix run github:hypersw/HyperNix#Modules-Programs-JetBrainsTarballIde -- ~/Downloads/ide.tar.gz
          # See Modules/Programs/JetBrainsTarballIde/README.md.
          Modules-Programs-JetBrainsTarballIde = import ./Modules/Programs/JetBrainsTarballIde/run.nix { inherit pkgs nixpkgs; };
          # `zfs-tpm-key` — gen-key / seal / test TPM-sealed ZFS keys.
          # Paired with the `hypersw.services.zfs-tpm-unlock` module:
          # `seal --name foo` produces blobs that `keys.foo` unseals.
          # Run directly via:
          #   nix run github:hypersw/HyperNix#Modules-System-ZfsTpmUnlock-KeyTool -- --help
          Modules-System-ZfsTpmUnlock-KeyTool = import ./Modules/System/ZfsTpmUnlock/package.nix { inherit pkgs; };
          # Remmina patched for Looking-Glass / mstsc-style focus-driven
          # Mirror Margin — local, side-by-side FB2 reading prototype. Its
          # launcher serves static assets only on 127.0.0.1 and opens a browser.
          Modules-Programs-MirrorMargin = import ./Modules/Programs/MirrorMargin/package.nix {
            inherit pkgs;
            sourceRevision = self.rev or null;
          };
          # Minimal, pinned WSL 1 exec-rescue preload. The Home Manager module
          # provisions this under ~/.local/lib; export it for manual use too.
          Modules-Programs-Wsl1Exec = wsl1Exec;
          # keyboard capture (transient grab toggle, type-to-regrab,
          # Ctrl+Alt+Home release chord, floating-toolbar cue). Same
          # derivation the hypersw.programs.remminaAutograb module installs.
          # Run directly via:
          #   nix run github:hypersw/HyperNix#Modules-Programs-RemminaAutograb
          Modules-Programs-RemminaAutograb = import ./Modules/Programs/RemminaAutograb/package.nix { inherit pkgs; };
          # Machine runner packages
          Machines-MicroVM-VmSshFront =
            self.nixosConfigurations.VmSshFront.config.microvm.declaredRunner or null;
          Machines-PhysicalServers-PrintScanServerPi4-sdImage =
            self.nixosConfigurations.PrintScanServerPi4-sdImage.config.system.build.sdImage or null;
          Machines-PhysicalServers-PrintScanServerPi4-provisioning-sdImage =
            self.nixosConfigurations.PrintScanServerPi4-provisioning-sdImage.config.system.build.sdImage or null;
          Machines-PhysicalServers-GhostHome-sdImage =
            self.nixosConfigurations.GhostHome-sdImage.config.system.build.sdImage or null;
          Machines-PhysicalServers-GhostHome-provisioning-sdImage =
            self.nixosConfigurations.GhostHome-provisioning-sdImage.config.system.build.sdImage or null;
        } // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") {
          Modules-Images-UbuntuLive = import ./Modules/Images/UbuntuLive { inherit pkgs; };
        });

      # Build another isolated SshFront instance by passing a different name,
      # MAC, IPv4 address, and optional gateway/hostname. The name also scopes
      # all host-local sockets and persistent vTPM/PKCS#11 state.
      lib."Machines-MicroVM-VmSshFront" = args:
        import ./Machines/MicroVM/VmSshFront/nixos.nix ({ inherit nixpkgs microvm; } // args);
      # A Cloudflare One (WARP) proxy microVM; it has no default instance,
      # since the team name and the guest subnet are the consumer's.
      lib."Machines-MicroVM-VmWarpProxy" = args:
        import ./Machines/MicroVM/VmWarpProxy/nixos.nix ({ inherit nixpkgs microvm; } // args);
      # The builder behind Modules-Programs-JetBrainsTarballIde: `{ pkgs, src, ... }` to a JetBrains IDE package.
      lib."Modules-Programs-JetBrainsTarballIde" = import ./Modules/Programs/JetBrainsTarballIde/package.nix;
      # Configure the Ubuntu live VM builder from a consumer flake.
      lib."Modules-Images-UbuntuLive" = import ./Modules/Images/UbuntuLive;

      # A drop-in flake for a folder holding one JetBrains IDE tarball:
      #   nix flake init -t github:hypersw/HyperNix#Modules-Programs-JetBrainsTarballIde && nix run path:.
      templates."Modules-Programs-JetBrainsTarballIde" = {
        path = ./Modules/Programs/JetBrainsTarballIde/Template;
        description = "A JetBrains IDE built from the newest *.tar.gz next to flake.nix";
      };

      # ── NixOS Modules ──
      # Single entry point: `default` imports the
      # `Modules/default.nix` module-list which transitively loads
      # every module HyperNix ships. Mirrors nixpkgs' pattern
      # (everything reachable through one well-known import,
      # consumers activate via option-setting, no enumeration on
      # the consumer side).
      #
      # See `Modules/default.nix` for the full discussion of why
      # we expose only the bundle rather than a per-module map.
      nixosModules = {
        default = {
          imports = [ ./Modules ];
          _module.args.hypernixGpuWorkerGuest =
            import ./Modules/System/GpuWorkerVm/guest.nix { inherit nixpkgs microvm; };
        };
      };

      # ── Home-Manager Modules ──
      # Counterpart to `nixosModules.default`, with the same
      # single-entry-point rationale: `Modules/Home/default.nix` is
      # the module-list, consumers import the bundle and activate by
      # setting options. See that file for the discussion.
      homeModules = {
        default = {
          imports = [ ./Modules/Home ];
          # VmWarpProxy's units need its builder, which needs this flake's
          # nixpkgs and microvm; a path import of Modules/Home passes it itself.
          services.warp-proxy.builder = nixpkgs.lib.mkDefault self.lib."Machines-MicroVM-VmWarpProxy";
        };
      };

      # home-manager renamed this output `hmModules` -> `homeModules`.
      # Channel-based consumers still reach for the old name (the
      # `import-flake` flake-compat helper looks up `defaultNix.hmModules`),
      # so keep it as an alias rather than forcing them to update in step.
      hmModules = self.homeModules;

      # ── Checks (automated tests) ──
      # `nix build .#checks.x86_64-linux.first-boot-log` boots a
      # NixOS VM with the provisioning profile enabled, triggers
      # a deliberately-failing first-boot-switch (bogus readiness
      # ref), then curls the status HTTP endpoint and asserts
      # it returns the failure journal. Catches regressions in
      # the endpoint without a Pi roundtrip.
      checks = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in {
          first-boot-log = pkgs.testers.nixosTest {
            name = "first-boot-log-endpoint";
            nodes.machine = { lib, ... }: {
              imports = [ ./Modules ];
              hypersw.profiles.physicalServerProvisioning = {
                enable = true;
                # Deliberately bogus ref — first-boot-switch
                # tries the rebuild, fails, the failure lands in
                # the journal where the endpoint can serve it.
                targetFlakeUri = "github:hypersw/HyperNix?ref=does-not-exist-test-marker";
                targetConfigName = "GhostHome";
              };
              # Override the real-world 4 GB swap file to
              # something the test VM's sandbox disk can fit.
              # 256 MB is enough to exercise the swap-creation
              # code path without blowing past the disk image.
              swapDevices = lib.mkForce [{
                device = "/var/swapfile";
                size = 256;
              }];
              # Default test VM disk is 1 GB which barely fits
              # the closure + swap; bump for headroom.
              virtualisation.diskSize = 4096;
            };
            testScript = ''
              machine.wait_for_unit("first-boot-log.service")
              machine.wait_for_open_port(80)

              # Trigger first-boot-switch synchronously (no
              # `--no-block`). systemctl `start` on a Type=oneshot
              # blocks until the unit exits. We pipe through
              # `|| true` because we EXPECT it to fail (bogus
              # ref / sandboxed test VM has no network anyway).
              # The point is to land SOMETHING in the journal/log
              # that the endpoint can serve back.
              machine.execute("systemctl start first-boot-switch.service || true", timeout=120)
              machine.execute("journalctl --sync")

              output = machine.succeed("${pkgs.curl}/bin/curl --silent --max-time 5 http://localhost/")
              print("=== endpoint output ===")
              print(output)
              print("=== end ===")

              # HTML structure assertions.
              assert "<!DOCTYPE html>" in output, \
                f"endpoint should return HTML, got: {output[:500]}"
              assert "first-boot-switch.service journal" in output, \
                f"endpoint should label the journal pane, got: {output[:500]}"
              assert "/var/log/first-boot-switch.log" in output, \
                f"endpoint should label the log pane, got: {output[:500]}"

              # SSH host key + age conversion must appear in the
              # header — the whole point is the operator can
              # grab the age recipient straight off the page.
              assert "SSH host key (raw)" in output, \
                f"endpoint should label the raw SSH key section, got: {output[:1000]}"
              assert "SSH host key (age)" in output, \
                f"endpoint should label the age key section, got: {output[:1000]}"
              assert "ssh-ed25519 AAAA" in output, \
                f"endpoint should embed the raw SSH ed25519 host key, got: {output[:1500]}"
              assert "age1" in output, \
                f"endpoint should embed the age-converted host key (prefix `age1`), got: {output[:1500]}"

              # Liveness/health stats must all surface in the
              # header — they're the "is this box alive and
              # making progress" signal during a long build.
              for label in (
                  "Uptime:", "Load avg:", "Memory:",
                  "CPU temp:", "Network RX:",
              ):
                  assert label in output, \
                    f"endpoint should surface {label!r}, got: {output[:1500]}"

              # The readiness-ref + repo + target-config must
              # also surface so the operator knows what to push.
              assert "Target GitHub repo" in output, \
                f"endpoint should label the target repo, got: {output[:1500]}"
              assert "hypersw/HyperNix" in output, \
                f"endpoint should show the target repo, got: {output[:1500]}"
              assert "Readiness ref" in output, \
                f"endpoint should label the readiness ref, got: {output[:1500]}"
              assert "does-not-exist-test-marker" in output, \
                f"endpoint should embed the readiness ref name parsed from targetFlakeUri, got: {output[:1500]}"
              assert "Target nixosConfiguration" in output, \
                f"endpoint should label the target configuration name, got: {output[:1500]}"
              assert "GhostHome" in output, \
                f"endpoint should show the target config name (`GhostHome`), got: {output[:1500]}"

              # After triggering the service, either the journal
              # has entries OR the tee'd log file does — at
              # least one must show evidence of activity. Pure
              # "no content anywhere" means the wiring is broken.
              has_journal_content = "-- No entries --" not in output
              has_log_content = "(no log file yet" not in output
              assert has_journal_content or has_log_content, \
                f"after triggering first-boot-switch, neither journal nor log file has content; endpoint wiring is broken. Got: {output[:1500]}"
            '';
          };
        });

      # ── NixOS Configurations ──
      nixosConfigurations = {
        VmSshFront = import ./Machines/MicroVM/VmSshFront/nixos.nix {
          inherit nixpkgs microvm;
        };

        # ── PrintScanServerPi4 — Pi 4 print/scan deployment.
        # Currently not running (the original board took 5 V damage
        # 2026-04-21 and was retired) but the configuration is
        # actively maintained — a fresh-flashed Pi 4 boots straight
        # into the same role via the provisioning image below.
        PrintScanServerPi4 = nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # Pass OUR nixpkgs (fresh nixos-unstable) for the system eval
          # so userland tracks rolling. nvmd's wrapper otherwise defaults
          # to `self.inputs.nixpkgs` which — now that we don't follows-
          # redirect it — is nvmd's pinned nixos-25.11 (= autumn-stale).
          # See the `nixos-raspberrypi` input declaration above for why
          # the follows directive was removed.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-4.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            ./Modules/Hardware/RaspberryPiNonProvisioningBase
            sops-nix.nixosModules.sops
            {
              system.configurationRevision = self.rev or self.dirtyRev or "dirty";
              # Forward the revision strings into the alerts profile
              # surface — those values come out of the flake (where
              # `self.rev` is available) and nowhere else.
              hypersw.profiles.anyMachineBase.alerts.configRevision =
                self.rev or self.dirtyRev or "dirty";
              hypersw.profiles.anyMachineBase.alerts.nixpkgsRevision = nixpkgs.rev;
              # Pin the local-flake bootstrap's upstream entry to
              # the rev that built this system. Activation writes
              # /etc/nixos/flake.lock from this; the first
              # auto-rebuild tick then reads it instead of
              # cold-fetching the full transitive input closure
              # from GitHub. Only set on clean trees — dirty
              # builds have no canonical narHash and fall back to
              # lazy resolution.
              hypersw.profiles.anyMachineBase.localFlake.upstreamPin =
                if self ? rev then {
                  rev          = self.rev;
                  narHash      = self.narHash;
                  lastModified = self.lastModified;
                  sourcePath   = self;
                } else null;
            }
            ./Machines/PhysicalServers/PrintScanServerPi4/configuration.nix
          ];
        };
        PrintScanServerPi4-sdImage = nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # See PrintScanServerPi4 above for the `nixpkgs = nixpkgs;`
          # rationale.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-4.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            sops-nix.nixosModules.sops
            # nvmd's sd-image module, not stock sd-image-aarch64.nix:
            # it bumps the firmware partition to 1 GB (kernel +
            # initrd + multiple generations live there), wires
            # `boot.loader.raspberry-pi.{firmware,boot}PopulateCmd`
            # into `sdImage.populate{Firmware,Root}Commands`, and
            # imports the underlying `sd-image.nix` partition-layout
            # module from nixpkgs. Replaces the upstream module
            # 1-for-1, no need to keep both.
            nixos-raspberrypi.nixosModules.sd-image
            ./Machines/PhysicalServers/PrintScanServerPi4/configuration.nix
          ];
        };

        # ── PrintScanServerPi4-provisioning — first-boot image for a
        # fresh Pi 4 SD card. Mirrors GhostHome's provisioning
        # pattern; see the long comment above the GhostHome variant
        # below for the complete workflow rationale. Bakes
        # `printscan-ready-<shortRev>` as the readiness ref, flips
        # into `PrintScanServerPi4`. Kernel + boot loader come from
        # nvmd (`linuxPackages_rpi4`, direct-EEPROM-kernel boot via
        # `bootloader = "kernel"` — see the live config for the
        # full rationale).
        PrintScanServerPi4-provisioning-sdImage = let
          printScanReadySuffix = self.shortRev or self.dirtyShortRev or "dirtyManual";
          printScanReadyRef = "printscan-ready-${printScanReadySuffix}";
        in nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # See PrintScanServerPi4 above for the `nixpkgs = nixpkgs;`
          # rationale.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-4.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            # nvmd's sd-image module, not stock sd-image-aarch64.nix:
            # it bumps the firmware partition to 1 GB (kernel +
            # initrd + multiple generations live there), wires
            # `boot.loader.raspberry-pi.{firmware,boot}PopulateCmd`
            # into `sdImage.populate{Firmware,Root}Commands`, and
            # imports the underlying `sd-image.nix` partition-layout
            # module from nixpkgs. Replaces the upstream module
            # 1-for-1, no need to keep both.
            nixos-raspberrypi.nixosModules.sd-image
            ./Modules
            ({ lib, ... }: {
              networking.hostName = "printscan-provisioning";
              system.stateVersion = "25.05";

              # Match the live Pi 4 config: direct EEPROM kernel
              # boot with N-generation retention. sd-image-aarch64
              # turns on extlinux unconditionally; override.
              boot.loader.generic-extlinux-compatible.enable = lib.mkForce false;
              boot.loader.raspberry-pi.bootloader = lib.mkForce "kernel";
              boot.loader.raspberry-pi.configurationLimit = 3;

              # `__ref=…__` (double-underscore bracketing) is a
              # bash-safe stand-in for the parens we'd reach for —
              # parens leak through `image.fileName` into stdenv
              # build hooks that `eval` filenames unquoted and
              # break with "syntax error near unexpected token `('".
              # Underscores have no special meaning in any shell
              # and don't appear elsewhere in the rev → still
              # extracts cleanly: `grep -oP '(?<=__ref=)[^_]+'`.
              image.baseName = lib.mkForce
                "printscan-provisioning__ref=${printScanReadyRef}__";

              hypersw.profiles.physicalServerProvisioning = {
                enable = true;
                targetFlakeUri =
                  "github:hypersw/HyperNix?ref=${printScanReadyRef}";
                targetConfigName = "PrintScanServerPi4";
              };
            })
          ];
        };

        # ── GhostHome — Pi 5 home-automation server. Inherits the
        # print/scan stack as a guest workload until a dedicated
        # home-automation role takes its place as the headline.
        GhostHome = let
          # vendorPkgs is built against nvmd's OWN pinned nixpkgs
          # (= nixos-25.11), with nvmd's overlays applied — exactly
          # what their CI evaluates when populating
          # https://nixos-raspberrypi.cachix.org. Reading
          # `linuxPackages_rpi5` out of this pkgs set therefore lands
          # on the same store path nvmd's cache holds. `boot.kernel-
          # Packages` is overridden below to use that, while the rest
          # of the system (userland, services, every other package)
          # continues to evaluate against our fresh nixpkgs that
          # `lib.nixosSystem` is fed via the explicit `nixpkgs = nixpkgs;`
          # argument. Net effect: kernel substitutes from nvmd's
          # cache, userland substitutes from cache.nixos.org, only
          # the HyperNix-private packages still build locally.
          # Going through `legacyPackages.aarch64-linux` (instead of
          # constructing the pkgs set ourselves via `import nvmd.inputs.
          # nixpkgs { overlays = …; }`) is what makes the kernel store
          # path bit-identical to nvmd's CI build. Manual reconstruction
          # was tried first and produced a different deriv hash — the
          # subtle difference (config attribute, overlay ordering, or
          # similar) wasn't worth pinning down when nvmd's flake already
          # exposes the canonical pkgs set as a flake output.
          vendorPkgs = nixos-raspberrypi.legacyPackages.aarch64-linux;
        in nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # System uses our fresh nixos-unstable; kernel is forced
          # out of vendorPkgs by the module below.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-5.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            ./Modules/Hardware/RaspberryPiNonProvisioningBase
            sops-nix.nixosModules.sops
            # Kernel override — lib.mkForce so we win against any
            # default nvmd's raspberry-pi-5.base sets. Out-of-tree
            # kernel modules (boot.extraModulePackages) MUST be built
            # against the same pkgs as the kernel they bind to, so
            # they're force-set here too — empty by default; add
            # vendorPkgs-built modules here if introduced later.
            ({ lib, ... }: {
              boot.kernelPackages = lib.mkForce vendorPkgs.linuxPackages_rpi5;
              boot.extraModulePackages = lib.mkForce [];
            })
            {
              system.configurationRevision = self.rev or self.dirtyRev or "dirty";
              hypersw.profiles.anyMachineBase.alerts.configRevision =
                self.rev or self.dirtyRev or "dirty";
              hypersw.profiles.anyMachineBase.alerts.nixpkgsRevision = nixpkgs.rev;
              # See PrintScanServerPi4 above for the rationale on
              # baking the upstream pin into the local-flake
              # bootstrap.
              hypersw.profiles.anyMachineBase.localFlake.upstreamPin =
                if self ? rev then {
                  rev          = self.rev;
                  narHash      = self.narHash;
                  lastModified = self.lastModified;
                  sourcePath   = self;
                } else null;
            }
            ./Machines/PhysicalServers/GhostHome/configuration.nix
          ];
        };
        GhostHome-sdImage = nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # See PrintScanServerPi4 above for the `nixpkgs = nixpkgs;`
          # rationale. sd-image variant intentionally NOT given the
          # GhostHome dual-pkgs kernel override — the SD image carries
          # the default-system path, and the kernel override applies
          # at the runtime nixosConfiguration level (GhostHome) which
          # uses this image only as a seed.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-5.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            sops-nix.nixosModules.sops
            # nvmd's sd-image module, not stock sd-image-aarch64.nix:
            # it bumps the firmware partition to 1 GB (kernel +
            # initrd + multiple generations live there), wires
            # `boot.loader.raspberry-pi.{firmware,boot}PopulateCmd`
            # into `sdImage.populate{Firmware,Root}Commands`, and
            # imports the underlying `sd-image.nix` partition-layout
            # module from nixpkgs. Replaces the upstream module
            # 1-for-1, no need to keep both.
            nixos-raspberrypi.nixosModules.sd-image
            # Imported only when an sd-image module is in scope;
            # not in the universal `./Modules` bundle because the
            # `sdImage.*` options it references don't exist on
            # live (non-sd-image) machine configs. Inert by
            # default — gated on
            # `hypersw.hardware.raspberryPi5SdImage.enable`.
            ./Modules/Hardware/RaspberryPi5SdImage
            ./Machines/PhysicalServers/GhostHome/configuration.nix
          ];
        };

        # ── GhostHome-provisioning — minimalist first-boot image
        # the operator flashes to a fresh Pi 5 SD card. Boots,
        # generates ssh host keys, retries `nixos-rebuild boot`
        # against the readiness ref every minute until upstream
        # has it, then reboots into the full GhostHome config.
        #
        # The readiness ref is pinned to the COMMIT THAT BUILT THE
        # IMAGE — name `ghosthome-ready-<shortRev>`. That gives
        # each image a unique ref name so old images flashed
        # months ago don't accidentally pick up a fresh
        # `ghosthome-ready` branch the operator pushed for a
        # different image. Workflow:
        #
        #   1. Commit on master, pushed → CI (or manual) builds
        #      the image. The image bakes
        #      `?ref=ghosthome-ready-<shortRev>` and its filename
        #      embeds the same shortRev so the operator can grep
        #      images by ref.
        #   2. Operator flashes that specific image, boots, gets
        #      the host age key, encrypts secrets, commits.
        #   3. Operator pushes a branch (or tag) named exactly
        #      `ghosthome-ready-<shortRev>` pointing at the new
        #      commit. The image's first-boot service then finds
        #      it on its next retry.
        #
        # Manual / dirty-tree builds get `<shortRev>` →
        # `dirtyManual` so they're easy to spot and won't collide
        # with a real CI-built image.
        GhostHome-provisioning-sdImage = let
          ghostReadySuffix = self.shortRev or self.dirtyShortRev or "dirtyManual";
          ghostReadyRef = "ghosthome-ready-${ghostReadySuffix}";
        in nixos-raspberrypi.lib.nixosSystem {
          system = "aarch64-linux";
          # See PrintScanServerPi4 above for the `nixpkgs = nixpkgs;`
          # rationale.
          nixpkgs = nixpkgs;
          specialArgs = { inherit nixos-raspberrypi; };
          modules = [
            nixos-raspberrypi.nixosModules.raspberry-pi-5.base
            ./Modules/Hardware/RaspberryPiVendorKernelCompat
            # This provisioning image targets GhostHome's confirmed BCM2712 D0
            # board, but does not import its full machine configuration.
            ./Modules/Hardware/RaspberryPi5D0
            # nvmd's sd-image module, not stock sd-image-aarch64.nix:
            # it bumps the firmware partition to 1 GB (kernel +
            # initrd + multiple generations live there), wires
            # `boot.loader.raspberry-pi.{firmware,boot}PopulateCmd`
            # into `sdImage.populate{Firmware,Root}Commands`, and
            # imports the underlying `sd-image.nix` partition-layout
            # module from nixpkgs. Replaces the upstream module
            # 1-for-1, no need to keep both.
            nixos-raspberrypi.nixosModules.sd-image
            # Imported only here (sd-image scope), not in the
            # universal `./Modules` bundle — its `sdImage.*`
            # option references would otherwise blow up live
            # configs. Inert by default.
            ./Modules/Hardware/RaspberryPi5SdImage
            ./Modules
            ({ lib, ... }: {
              # Match the live Pi 5 config: direct EEPROM kernel
              # boot via nvmd's loader. No need for u-boot or
              # extlinux on Pi 5 USB (u-boot's RP1/USB support
              # isn't there in upstream 2026.01); EEPROM loads
              # the kernel directly from the firmware partition.
              # sd-image-aarch64 turns on extlinux unconditionally;
              # override.
              boot.loader.generic-extlinux-compatible.enable = lib.mkForce false;
              boot.loader.raspberry-pi.bootloader = "kernel";
              boot.loader.raspberry-pi.configurationLimit = 3;

              networking.hostName = "ghosthome-provisioning";
              system.stateVersion = "25.05";

              # Bake the expected ref name into the image filename
              # so an operator looking at downloaded artifacts
              # knows exactly which branch/tag they need to push
              # for the first-boot switch to succeed. The new
              # `image.baseName` option (sd-image renamed it from
              # `sdImage.imageBaseName` in 25.05) feeds
              # `image.fileName` — final filename ends up as
              # `<base>.img.zst`.
              #
              # Format: `__ref=<value>__` so the value extracts
              # unambiguously regardless of how many dashes either
              # side carries — `grep -oP '(?<=__ref=)[^_]+'` lifts
              # it out cleanly. Double-underscore brackets rather
              # than parens because parens leak through into
              # stdenv build hooks that `eval` filenames unquoted
              # and break with "syntax error near unexpected
              # token `('"; underscores are special-meaning-free
              # in every shell.
              image.baseName = lib.mkForce
                "ghosthome-provisioning__ref=${ghostReadyRef}__";

              hypersw.profiles.physicalServerProvisioning = {
                enable = true;
                targetFlakeUri =
                  "github:hypersw/HyperNix?ref=${ghostReadyRef}";
                targetConfigName = "GhostHome";
                # 60 s default retry interval. Bump on slower
                # networks if needed; not a tight loop anyway.
              };
            })
          ];
        };
      };
    };
}
