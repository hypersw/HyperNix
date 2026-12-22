{ config, lib, pkgs, ... }:
let
  cfg = config.hypersw.containers.UserContainers.Guest;
  waylandDisplay = "wayland-0";
  plasmaShellService = "hypersw-plasmashell.service";
  # A hung graphical client must not hold user@.service, and therefore the
  # whole guest shutdown, for systemd's default 90 seconds.
  managedSessionStopTimeout = "15s";
  # Include the store hash as well as the package name. KWin's KService cache
  # then changes with each patched KWin closure, including a copied KRdp
  # desktop-entry authorization change.
  kwinCacheTag = builtins.baseNameOf (toString pkgs.kdePackages.kwin);
  kwinCacheDirName = "hypersw-kwin-ksycoca-${kwinCacheTag}";
  kwinCacheHome = "%t/${kwinCacheDirName}";
  kwinConfigHome = "%t/hypersw-kde-rdp-config";
  screenLockerConfig = pkgs.writeText "hypersw-kscreenlockerrc" ''
    [Daemon]
    Autolock=false
    Lock=false
    LockOnResume=false
    LockOnStart=false
    RequirePassword=false
  '';
  # KWin uses KService to decide which clients may use its private fake-input
  # and screencast protocols. Index every immutable application source chosen
  # for this guest, but never a user-writable application directory.
  # RDP carries the client's lock-key state in a Synchronize PDU, and KRdp
  # drops it on the floor: InputHandler::synchronizeEvent takes its flags
  # parameter commented out and uses the event only to release held keys.
  # So the guest never learns that the client has NumLock on, KWin leaves
  # its own state at the default, and the numpad emits Home/End/arrows instead
  # of digits — which an entry field silently ignores, so it reads as a
  # keyboard that will not type numbers.
  #
  # Decide it here instead of inheriting it. 0 is STATE_ON; the default 2 is
  # STATE_UNCHANGED, which is the state that produces the symptom.
  #
  # Key repeat comes from the RDP client, as on a Windows server
  # (KRdpPatches/0026), so the session must not repeat on its own:
  # with server-side repeat, a key-up delayed by a slow link keeps the key
  # repeating and letters multiply. Both settings are needed. KeyRepeat=nothing
  # only zeroes the rate announced to clients; KWin still starts its own repeat
  # timer whenever the delay is non-zero and would send compositor repeats to
  # wl_keyboard v10 clients every RepeatDelay. This is safe only because the
  # session has no local keyboard - every key arrives over RDP. A value the
  # user saves in System Settings goes to ~/.config/kcminputrc and overrides
  # these defaults, turning the multiplication back on.
  keyboardConfig = pkgs.writeText "hypersw-kcminputrc" ''
    [Keyboard]
    NumLock=0
    KeyRepeat=nothing
    RepeatDelay=0
  '';

  kServiceApplicationsMenu = pkgs.writeText "hypersw-kde-rdp-applications.menu" ''
    <!DOCTYPE Menu PUBLIC "-//freedesktop//DTD Menu 1.0//EN"
      "http://www.freedesktop.org/standards/menu-spec/1.0/menu.dtd">
    <Menu>
      <Name>Applications</Name>
      <AppDir>${config.system.path}/share/applications</AppDir>
      <AppDir>${pkgs.kdePackages.kwin}/share/applications</AppDir>
      <AppDir>${pkgs.kdePackages.krdp}/share/applications</AppDir>
      <AppDir>${pkgs.kdePackages.plasma-workspace}/share/applications</AppDir>
      <Include>
        <All/>
      </Include>
    </Menu>
  '';
  rdpOutputLifecycle = import ./RdpOutputLifecycle.nix {
    inherit pkgs;
    PlasmaShellService = plasmaShellService;
  };

  # KWin consults XDG_DATA_DIRS to authorize KRdp's private Wayland protocols.
  # The patched KWin output contains the desktop entry from the exact patched
  # KRdp output, so both locations deliberately appear here.
  kdeDataDirs = lib.makeSearchPath "share" [
    pkgs.kdePackages.kwin
    pkgs.kdePackages.krdp
    pkgs.kdePackages.plasma-workspace
  ] + ":/run/current-system/sw/share";

  # The ordinary session list, as NixOS builds it for PAM from
  # environment.profiles, but with systemd specifiers so a unit can carry it:
  # Environment= expands %h, %u and %S, never $HOME or $USER. The patched KDE
  # outputs stay in front, so KWin still resolves KRdp's authorization entry
  # from the exact patched build before any profile copy.
  regularDataDirs = lib.makeSearchPath "share" [
    pkgs.kdePackages.kwin
    pkgs.kdePackages.krdp
    pkgs.kdePackages.plasma-workspace
  ] + ":" + lib.concatMapStringsSep ":"
    (profile: lib.replaceStrings [ "$HOME" "$USER" "\${XDG_STATE_HOME}" ] [ "%h" "%u" "%S" ] profile + "/share")
    config.environment.profiles;
  sessionDataDirs = if immutableAppSet then kdeDataDirs else regularDataDirs;

  # KWin retains its generated menu in a private runtime config directory.
  # Keep that directory visible as an XDG fallback so Plasma can discover the
  # same immutable application set, while applications keep $HOME/.config as
  # their writable configuration location.
  kdeConfigDirs = "${kwinConfigHome}:${lib.makeSearchPath "etc/xdg" [
    pkgs.kdePackages.plasma-workspace
    config.system.path
  ]}";

  # KWin 6.8 screencasts only from its OpenGL renderer, so the session always
  # composites with OpenGL, and the GPU crossing decides what runs it. With a
  # render node it is the GPU, which hands KPipeWire dmabuf frames and so also
  # lets the encoder reach VA-API instead of encoding on the CPU. Without one,
  # KWin falls back to its software render device: Mesa's llvmpipe, with
  # buffers from /dev/udmabuf, which HostSide crosses in for exactly this.
  kwinRenderBackend = "O2";

  # 6.8 replaced the old flag combinations with an OperationMode enum, and its
  # default is derived from the KCM: RemoteAccess when exclusive, SharedAccess
  # otherwise. Neither fits here. AdditionalDisplay is the one that matches this
  # container: one virtual monitor sized by the client, and no session locking.
  krdpMode = "AdditionalDisplay";

  # Every connection streams KWin's own Virtual-0 and changes its mode and
  # scale in place (KRdpPatches/0020). Nothing replaces that output later, so
  # KWin has to start it at a sensible geometry, and the fallback geometry is
  # it. Its WIDTHxHEIGHT@SCALE size is logical, as KRdp's --virtual-monitor
  # took it, so the output's pixel size is the size times the scale.
  persistentOutput = "Virtual-0";
  fallbackGeometry =
    let
      sizeAndScale = lib.splitString "@" cfg.Gui.RdpFallbackVirtualMonitor;
      dimensions = lib.splitString "x" (builtins.head sizeAndScale);
      scale = if builtins.length sizeAndScale > 1 then lib.toInt (builtins.elemAt sizeAndScale 1) else 1;
    in {
      width = lib.toInt (builtins.head dimensions) * scale;
      height = lib.toInt (builtins.elemAt dimensions 1) * scale;
      inherit scale;
    };
  kwinGeometryArgs =
    " --width ${toString fallbackGeometry.width} --height ${toString fallbackGeometry.height} --scale ${toString fallbackGeometry.scale}";

  # The two RdpKde modes share every mechanism here and differ only in what
  # they let across the boundary: RdpKdeIsolated crosses nothing and runs pure
  # Wayland, RdpKdeWithDevices crosses host devices and carries an Xwayland
  # server for clients that have no Wayland path. HostSide seeds the crossing
  # flags from the mode and refuses the ones Isolated must not have, so the
  # guest only has to read the flags.
  isRdpKde = (cfg.Gui.Mode == "RdpKdeIsolated") || (cfg.Gui.Mode == "RdpKdeWithDevices");
  hasXwayland = cfg.Gui.Mode == "RdpKdeWithDevices";

  # KWin hands its private fake-input and screencast protocols - input
  # injection and screen capture - to any process whose executable has a
  # desktop entry claiming them, so the desktop entries it can see form an
  # allowlist. Isolated hosts an untrusted agent running as the session user;
  # anything able to drop a .desktop file into a user-writable directory there
  # could grant itself both. So Isolated pins KWin and Plasma to an immutable
  # application set: store paths only, through a generated menu and fixed
  # PATH/XDG_DATA_DIRS. WithDevices is the user's own workstation, where nothing
  # untrusted shares the session, so it runs Plasma the ordinary way: the NixOS
  # session lists, home-manager's profile included, and the standard menu.
  immutableAppSet = cfg.Gui.Mode == "RdpKdeIsolated";

  # startplasma-wayland exports this and we do not use startplasma-wayland, so
  # it has to be restored by hand. It is not decoration: xdg-open branches on
  # it, and with it unset takes the pre-Plasma-5 path and calls kfmclient,
  # which Plasma 6 does not ship. The failure is silent — a broken kde-config
  # version test makes xdg-open exit 0 regardless — so every attempt to open a
  # URL succeeds and opens nothing. That is what strands the Space OAuth flow:
  # it hands the authorization URL to a browser that is never launched, then
  # waits for a redirect that cannot arrive.
  kdeSessionVersion = lib.versions.major pkgs.kdePackages.plasma-workspace.version;

  # The rest of what startplasma-wayland would have exported.
  #
  # Two are deliberately not here. XDG_MENU_PREFIX=plasma- would make KDE look
  # for plasma-applications.menu, while the authorization menu this profile
  # generates is the unprefixed applications.menu — copying it would break the
  # KRdp private-protocol authorization the whole mode depends on - under an
  # immutable application set. Without one the standard prefix is restored
  # below, and the stock plasma-applications.menu takes over. XKB_DEFAULT_*
  # is skipped because startplasma queries org.freedesktop.locale1 for it rather
  # than setting fixed values, so it needs its own mechanism, not a constant.
  plasmaSessionEnvironment = [
    "KDE_FULL_SESSION=true"
    "KDE_APPLICATIONS_AS_SCOPE=1"
    # Lets Qt clients reconnect to a restarted compositor instead of dying with
    # it. It works only because kwinUnderWrapper keeps the socket alive.
    "QT_WAYLAND_RECONNECT=1"
  ]
  ++ lib.optional (!immutableAppSet) "XDG_MENU_PREFIX=plasma-"
  # Only meaningful where an X server exists, and its absence is expensive
  # exactly there: AWT ignores ConfigureNotify under a non-reparenting window
  # manager unless told, and Java applications then paint nothing at all.
  ++ lib.optional hasXwayland "_JAVA_AWT_WM_NONREPARENTING=1"
  # The one that cannot be set unconditionally: it is the numeric uid, and
  # systemd does not expand %U in Environment=, so it is available only when
  # the instance pinned one.
  ++ lib.optional (cfg.UserUid != null) "KDE_SESSION_UID=${toString cfg.UserUid}";

  virtualKwinEnvironment = [
    "XDG_SESSION_TYPE=wayland"
    "XDG_CURRENT_DESKTOP=KDE"
    "KDE_SESSION_VERSION=${kdeSessionVersion}"
    "DESKTOP_SESSION=plasma"
    "XDG_DATA_DIRS=${sessionDataDirs}"
    "XDG_CONFIG_DIRS=${kdeConfigDirs}"
    "KWIN_COMPOSE=${kwinRenderBackend}"
  ] ++ plasmaSessionEnvironment;

  # Toolkit selection. Without Xwayland there is no X server to fall back to,
  # so each variable names Wayland alone and an X11-only client fails loudly
  # rather than hunting for a display that does not exist. With Xwayland the
  # same variables become preference lists: Wayland still wins wherever the
  # toolkit supports it, and only a client with no Wayland path lands on X11.
  toolkitPlatformEnvironment =
    if hasXwayland then [
      "QT_QPA_PLATFORM=wayland;xcb"
      "GDK_BACKEND=wayland,x11"
      "SDL_VIDEODRIVER=wayland,x11"
    ] else [
      "QT_QPA_PLATFORM=wayland"
      "GDK_BACKEND=wayland"
      "SDL_VIDEODRIVER=wayland"
    ];

  waylandClientEnvironment = virtualKwinEnvironment ++ toolkitPlatformEnvironment ++ [
    "WAYLAND_DISPLAY=${waylandDisplay}"
    # Chromium and Electron keep their own selector. The ozone hints put them
    # on Wayland in both variants; they fall back on their own if it is absent.
    "MOZ_ENABLE_WAYLAND=1"
    "NIXOS_OZONE_WL=1"
    "OZONE_PLATFORM=wayland"
    "ELECTRON_OZONE_PLATFORM_HINT=wayland"
  ];

  # KWin publishes its Wayland socket, and with --xwayland an X display too.
  # Both have to reach the systemd user manager, because every other unit in
  # this session is started by it and inherits its environment rather than
  # KWin's. Nothing here crosses the container boundary: the X server is this
  # guest's own, unlike PropagatedX11 where DISPLAY names the host's.
  #
  # Its number is not known in advance, because Xwayland takes the first free
  # one. That is safe to discover by looking: /tmp/.X11-unix belongs to this
  # container alone in an Rdp* mode, no host X socket being mounted, so the
  # socket that appears there is the one KWin just started.
  waitForKwinSocket = pkgs.writeShellScript "hypersw-wait-for-kwin-socket" ''
    set -euo pipefail
    socket="$XDG_RUNTIME_DIR/${waylandDisplay}"
    for ((attempt = 0; attempt < 100; attempt += 1)); do
      if [ -S "$socket" ]; then
        export WAYLAND_DISPLAY=${waylandDisplay}
        ${pkgs.systemd}/bin/systemctl --user import-environment WAYLAND_DISPLAY
        ${lib.optionalString hasXwayland ''
          # The socket file proves nothing. KWin creates the listening socket
          # itself and hands the fd to Xwayland, so /tmp/.X11-unix/X<N> exists
          # whether or not the server behind it ever came up — and if it did
          # not, connect() still succeeds while the X11 handshake is never
          # answered. Publishing that DISPLAY is worse than publishing none:
          # a GTK client blocks inside XOpenDisplay before it can create a
          # window or print a diagnostic, so an askpass prompt becomes a hang.
          # Only a completed handshake is evidence, which is what xdpyinfo
          # gives us, under a timeout because the failure mode being probed
          # for is precisely one that never returns.
          for ((xattempt = 0; xattempt < 100; xattempt += 1)); do
            for xsocket in /tmp/.X11-unix/X*; do
              [ -S "$xsocket" ] || continue
              candidate=":''${xsocket##*/X}"
              if DISPLAY="$candidate" ${pkgs.coreutils}/bin/timeout 2 \
                   ${pkgs.xdpyinfo}/bin/xdpyinfo >/dev/null 2>&1; then
                DISPLAY="$candidate"
                export DISPLAY
                ${pkgs.systemd}/bin/systemctl --user import-environment DISPLAY
                exit 0
              fi
            done
            ${pkgs.coreutils}/bin/sleep 0.1
          done
          # Xwayland is an accessory here: Wayland clients are unaffected, so
          # report the loss and leave the session running rather than failing
          # KWin and taking the whole desktop down with it. DISPLAY stays
          # unset, so an X11 client fails at once instead of hanging.
          echo "No Xwayland display answered; X11 clients will not start" >&2
        ''}
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 0.1
    done

    echo "Timed out waiting for the virtual KWin socket: $socket" >&2
    exit 1
  '';

  # QT_WAYLAND_RECONNECT alone does not keep a Qt client alive across a KWin
  # crash. The client retries once, at the moment it loses the connection,
  # and a bare KWin takes its listening socket down with it, so that retry is
  # refused and the client exits. The 2026-12-14 crash took Konsole, Dolphin
  # and plasmashell down exactly that way.
  # kwin_wayland_wrapper owns the Wayland socket and the Xwayland sockets, and
  # it hands them to KWin as fds. When KWin crashes, the wrapper starts a new
  # KWin on the same fds, so a reconnect queues on the live socket instead.
  # Neither a GTK client such as Firefox nor an X11 client survives this,
  # because GTK cannot reconnect and the X server dies with KWin.
  #
  # The wrapper finds kwin_wayland on PATH. The session PATH resolves to the
  # /run/wrappers copy, which may not be this patched build, so put the
  # patched one first.
  # KWIN_WAYLAND_NO_XAUTHORITY keeps the X server unauthenticated, as it is
  # under a bare KWin. Without it, the xdpyinfo probe in waitForKwinSocket
  # would fail, and so would every X11 client which has no XAUTHORITY.
  kwinUnderWrapper = pkgs.writeShellScript "hypersw-kwin-under-wrapper" ''
    export PATH=${pkgs.kdePackages.kwin}/bin''${PATH:+:$PATH}
    export KWIN_WAYLAND_NO_XAUTHORITY=1
    exec ${pkgs.kdePackages.kwin}/bin/kwin_wayland_wrapper "$@"
  '';

  # Persistent-output mode creates a custom mode on Virtual-0 for every client
  # geometry, and KWin's virtual backend cannot remove one at runtime:
  # removeCustomMode merely regenerates them. They also outlive restarts now
  # that KWin keeps its output config in ~/.config, so left alone they would
  # accumulate without bound, each costing a little on every display change
  # for every client that watches outputs. Trim them while KWin is stopped.
  #
  # Deliberately narrow, so nothing else in the file can be harmed: only the
  # entry for the output named exactly Virtual-0 - a real monitor has its own
  # connector name - and only its customModes list, keeping the mode that
  # matches its saved resolution so KWin restores the last client's geometry.
  # A missing file, invalid JSON, or an entry without a saved mode is left
  # alone, nothing is written unless something changes, and the write is
  # atomic.
  pruneVirtualOutputModes = pkgs.writeShellApplication {
    name = "hypersw-prune-virtual-output-modes";
    runtimeInputs = [ pkgs.coreutils pkgs.jq ];
    text = ''
      config="''${XDG_CONFIG_HOME:-$HOME/.config}/kwinoutputconfig.json"
      [ -f "$config" ] || exit 0
      if ! jq -e . "$config" >/dev/null 2>&1; then
        echo "KWin output config is not valid JSON; custom modes left alone: $config" >&2
        exit 0
      fi
      pruned=$(jq --arg name "${persistentOutput}" '
        map(if .name == "outputs" and (.data | type) == "array" then
              .data |= map(
                if .connectorName == $name and (.customModes | type) == "array"
                   and (.mode.width | type) == "number" and (.mode.height | type) == "number" then
                  .mode as $m | .customModes |= map(select(.width == $m.width and .height == $m.height))
                else . end)
            else . end)
      ' "$config")
      if [ "$(jq -S . <<<"$pruned")" = "$(jq -S . "$config")" ]; then
        exit 0
      fi
      before=$(jq --arg name "${persistentOutput}" '[.[] | select(.name == "outputs") | .data[] | select(.connectorName == $name) | .customModes[]?] | length' "$config")
      after=$(jq --arg name "${persistentOutput}" '[.[] | select(.name == "outputs") | .data[] | select(.connectorName == $name) | .customModes[]?] | length' <<<"$pruned")
      tmp=$(mktemp "$config.XXXXXX")
      printf '%s\n' "$pruned" > "$tmp"
      chmod --reference="$config" "$tmp"
      mv -f "$tmp" "$config"
      echo "Pruned ${persistentOutput} custom modes: $before -> $after" >&2
    '';
  };

  prepareKdeSessionConfig = pkgs.writeShellScript "hypersw-prepare-kde-rdp-session-config" ''
    set -euo pipefail
    config_dir="$XDG_RUNTIME_DIR/hypersw-kde-rdp-config"
    cache_dir="$XDG_RUNTIME_DIR/${kwinCacheDirName}"
    ${pkgs.coreutils}/bin/install -d -m 700 "$config_dir/menus"
    ${pkgs.coreutils}/bin/install -m 600 ${screenLockerConfig} "$config_dir/kscreenlockerrc"
    ${pkgs.coreutils}/bin/install -m 600 ${keyboardConfig} "$config_dir/kcminputrc"
    ${lib.optionalString immutableAppSet "${pkgs.coreutils}/bin/install -m 600 ${kServiceApplicationsMenu} \"$config_dir/menus/applications.menu\""}
    # This directory is unique to the selected immutable KWin closure. Keep
    # it across ordinary KWin restarts; a changed closure selects a new cache.
    ${pkgs.coreutils}/bin/install -d -m 700 "$cache_dir"
  '';
in {
  # KRdp owns an existing Plasma Wayland session.  Unlike GNOME Remote Desktop,
  # its --address option provides a real loopback-only listener.
  config = lib.mkIf (cfg.Enable && isRdpKde) {
    assertions = [
      {
        assertion = cfg.Gui.RdpPassword != "";
        message = "An RdpKde mode cannot use an explicitly empty Gui.RdpPassword: KRdp rejects an empty password after connection. Use null for generated credentials, or provide a nonempty password / credentials file.";
      }
      {
        assertion = cfg.Gui.RdpPort != null;
        message = "An RdpKde mode needs an explicit Gui.RdpPort. There is no default, because guests sharing a network namespace would otherwise all claim the same one.";
      }
    ];

    # KWin is started with --xwayland in the WithDevices mode and needs the
    # server on PATH to exec it. Forced rather than merely set, because Plasma
    # turns this on by default: the Isolated mode promises pure Wayland, so it
    # must not even carry an X server it could be talked into starting.
    programs.xwayland.enable = lib.mkForce hasXwayland;

    # The persistent Plasma/portal session comes from this profile. The KRdp,
    # KWin, and KPipeWire packages below must be one patched package set so
    # KWin authorizes the exact KRdp executable that captures its output.
    nixpkgs.overlays = [ (import ./KRdpOverlay.nix) ];

    # KWin's OpenGL renderer needs Mesa's EGL even without a GPU: its software
    # render device is llvmpipe, found through the EGL device that Mesa marks
    # EGL_MESA_device_software. Plasma does not turn this on by itself.
    hardware.graphics.enable = true;

    services.desktopManager.plasma6.enable = true;
    environment.systemPackages = [
      # Make Kvantum styles available to the managed Plasma 6 guest and its
      # remaining Qt 5 applications, so user-installed KDE themes can apply
      # consistently without adding a VCS client to every guest.
      pkgs.kdePackages.qtstyleplugin-kvantum
      pkgs.libsForQt5.qtstyleplugin-kvantum
    ];
    # Same reasoning as xdg-document-portal in Gui/Common.nix, for the unit KDE
    # pulls in: kio-fuse exposes KIO locations (sftp:// and friends) as real
    # filesystem paths for non-KIO applications, and needs /dev/fuse to do it.
    # Dolphin browses those locations either way; only the appears-as-a-path
    # feature depends on this, so a skipped unit is the honest outcome.
    systemd.user.services.kio-fuse.unitConfig.ConditionPathExists = "/dev/fuse";

    services.pipewire.enable = true;
    xdg.portal = {
      enable = true;
      extraPortals = [ pkgs.kdePackages.xdg-desktop-portal-kde ];
      config.common.default = lib.mkForce [ "kde" ];
    };

    networking = {
      networkmanager.enable = lib.mkForce false;
      wireless.enable = lib.mkForce false;
      modemmanager.enable = lib.mkForce false;
      useDHCP = lib.mkForce false;
      dhcpcd.enable = lib.mkForce false;
    };

    users.users = lib.mkIf (cfg.User != null) {
      "${cfg.User}" = {
        linger = true;
        # /dev/udmabuf, the allocator of KWin's software render device, is
        # root:kvm 0660 on the host, and the guest's kvm group has the same id.
        # No /dev/kvm crosses, so the group grants nothing else here.
        extraGroups = lib.optional (!cfg.Gui.Gpu) "kvm";
      };
    };

    services.avahi.enable = lib.mkForce false;
    systemd.services = {
      AutoLogin.enable = lib.mkForce false;
      console-getty.enable = lib.mkForce false;
    };

    # Hand a shell the display the session is actually running on.
    #
    # WAYLAND_DISPLAY is a fixed name, but the Xwayland display number is not:
    # KWin's ExecStartPost discovers it and imports it into the systemd user
    # manager, so user *services* inherit it. A shell is not one of those — it
    # is started by login, not by the manager — so without this a terminal in
    # the desktop has no DISPLAY at all, and anything it runs that wants to
    # reach the session fails. That is how a git fetch ends up hanging: its
    # credential helper asks xdg-open for a browser, with nothing to open onto.
    #
    # shellInit rather than interactiveShellInit because a login shell that is
    # not interactive needs it too, and /etc/bashrc falls back to /etc/profile
    # for interactive non-login shells, so both are covered. It cannot reach a
    # plain `bash -c` or a script, which source neither file; those inherit
    # from their parent, which is the correct behaviour for them anyway.
    #
    # Existing values always win: ssh -X sets DISPLAY before the shell starts,
    # and clobbering it would redirect an X11 forward at the local session.
    environment.shellInit = ''
      if [ -S "''${XDG_RUNTIME_DIR:-}/systemd/private" ]; then
        for hypersw_kv in $(
          ${pkgs.systemd}/bin/systemctl --user show-environment 2>/dev/null \
            | ${pkgs.gnugrep}/bin/grep -E '^(DISPLAY|WAYLAND_DISPLAY)='
        ); do
          case "$hypersw_kv" in
            DISPLAY=*)
              if [ -z "''${DISPLAY:-}" ]; then export "$hypersw_kv"; fi
              ;;
            WAYLAND_DISPLAY=*)
              if [ -z "''${WAYLAND_DISPLAY:-}" ]; then export "$hypersw_kv"; fi
              ;;
          esac
        done
        unset hypersw_kv
      fi
    '';

    # Same toolkit policy as the session units above, for login shells and
    # anything else that reads the system environment instead of inheriting
    # the user manager's.
    environment.sessionVariables = {
      XDG_SESSION_TYPE = "wayland";
      XDG_CURRENT_DESKTOP = "KDE";
      # Shells and anything else reading the system environment need this for
      # the same reason the session units do; see kdeSessionVersion above.
      KDE_SESSION_VERSION = kdeSessionVersion;
      DESKTOP_SESSION = "plasma";
      KDE_FULL_SESSION = "true";
      KDE_APPLICATIONS_AS_SCOPE = "1";
      QT_WAYLAND_RECONNECT = "1";
      NIXOS_OZONE_WL = "1";
      OZONE_PLATFORM = "wayland";
      ELECTRON_OZONE_PLATFORM_HINT = "wayland";
      GDK_BACKEND = if hasXwayland then "wayland,x11" else "wayland";
      QT_QPA_PLATFORM = if hasXwayland then "wayland;xcb" else "wayland";
      SDL_VIDEODRIVER = if hasXwayland then "wayland,x11" else "wayland";
      MOZ_ENABLE_WAYLAND = "1";
    }
    // lib.optionalAttrs hasXwayland { _JAVA_AWT_WM_NONREPARENTING = "1"; }
    // lib.optionalAttrs (cfg.UserUid != null) { KDE_SESSION_UID = toString cfg.UserUid; };

    # This is deliberately an explicit KWin invocation, rather than
    # startplasma-wayland: the latter starts KWin with --xwayland and cannot
    # create the Virtual-0 bootstrap output needed before KRdp negotiates its
    # first Virtual-RDP-* output.
    systemd.user.services.hypersw-kwin-virtual = {
      description = "Persistent virtual KWin session for managed KRdp";
      wantedBy = [ "default.target" ];
      after = [ "dbus.service" "pipewire.service" ];
      serviceConfig = {
        Type = "simple";
        Environment = virtualKwinEnvironment
        # Under an immutable application set KWin alone gets a private,
        # runtime config and cache home, holding the generated authorization
        # menu so nothing user-writable can feed it. That home is a tmpfs, and
        # KWin keeps more than authorization there: kwinrc, and - since the
        # global-shortcut service runs inside KWin - kglobalshortcutsrc. So
        # every window-manager setting and shortcut edit made from System
        # Settings went there, was never read from ~/.config, and vanished on
        # the next restart. The ordinary workstation keeps KWin on
        # $HOME/.config and $HOME/.cache like every other client. The no-lock
        # and NumLock defaults still reach it through XDG_CONFIG_DIRS, where
        # a setting the user saves in ~/.config overrides them.
        ++ lib.optionals immutableAppSet [
          "XDG_CONFIG_HOME=${kwinConfigHome}"
          "XDG_CACHE_HOME=${kwinCacheHome}"
        ]
        ++ [
          # Without this KWin consults the NumLock setting once, at startup,
          # and every later keymap re-evaluation restores whatever state it
          # last had. With it the configured state is reasserted each time,
          # so a reconnect or a layout change cannot leave the numpad off.
          "KWIN_FORCE_NUM_LOCK_EVALUATION=1"
        ];
        ExecStartPre = [
          prepareKdeSessionConfig
          (lib.getExe pruneVirtualOutputModes)
        ] ++ lib.optional (!cfg.Gui.Gpu) (pkgs.writeShellScript "check-kwin-software-render-device" ''
          if [ ! -c /dev/udmabuf ] || ! (exec 3<>/dev/udmabuf); then
            echo "KWin software rendering requires writable /dev/udmabuf. Apply the HyperNix container host configuration and restart the container." >&2
            exit 1
          fi
        '');
        ExecStart = "${kwinUnderWrapper} --virtual${lib.optionalString hasXwayland " --xwayland"} --socket ${waylandDisplay}${kwinGeometryArgs}";
        ExecStartPost = waitForKwinSocket;
        Restart = "on-failure";
        RestartSec = 2;
        TimeoutStopSec = managedSessionStopTimeout;
      };
      # KWin execs helpers by bare name, Xwayland among them, and a systemd
      # user unit otherwise gets only the manager's minimal default PATH. The
      # failure is quiet: KWin logs "Xwayland process failed to start" and
      # carries on serving Wayland clients, so it surfaces later as X11 apps
      # not starting rather than as a broken session.
      # Outside an immutable set, no PATH at all: with neither a path nor the
      # NixOS default, the unit inherits the user manager's, which is the
      # ordinary NixOS session PATH, user profiles included.
      path = lib.optionals immutableAppSet [ config.system.path ];
      enableDefaultPath = immutableAppSet;

      # This compositor is the graphical session, so it has to be what brings
      # the target up. Nothing else does: startplasma-wayland would have, and
      # we start KWin directly instead. Without it xdg-desktop-portal never
      # activates — it requires the target — and portal-mediated file dialogs,
      # screenshots and xdg-open fail in every app while the desktop itself
      # looks healthy. The target refuses a manual start by design, so pulling
      # it in as a dependency is the supported way to do this.
      wants = [ "graphical-session.target" ];
      before = [ "graphical-session.target" ];
    };

    # Keep the small desktop shell separate from the compositor. KRdp only
    # needs the virtual KWin session to listen; plasmashell supplies the panel
    # and window-management UI when it becomes available.
    systemd.user.services.hypersw-plasmashell = {
      description = "Plasma shell for the managed virtual KWin session";
      wantedBy = [ "default.target" ];
      requires = [ "hypersw-kwin-virtual.service" ];
      after = [ "hypersw-kwin-virtual.service" ];
      serviceConfig = {
        Type = "simple";
        Environment = waylandClientEnvironment;
        ExecStart = "${pkgs.kdePackages.plasma-workspace}/bin/plasmashell --no-respawn";
        Restart = "on-failure";
        RestartSec = 2;
        TimeoutStopSec = managedSessionStopTimeout;
      };
      # Desktop files use bare Exec/TryExec commands, so this PATH decides what
      # the menu can launch. Under an immutable set it is the immutable system
      # profile, not a host or mutable user-profile PATH. Otherwise it is the
      # user manager's ordinary session PATH, so home-manager applications
      # launch as well as appear.
      path = lib.optionals immutableAppSet [ config.system.path ];
      enableDefaultPath = immutableAppSet;
    };

    systemd.user.services.hypersw-kde-rdp-setup = {
      description = "Configure KRdp credentials and TLS for this managed container";
      wantedBy = [ "default.target" ];
      before = [ "app-org.kde.krdpserver.service" ];
      after = [ "dbus.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        set -euo pipefail
        umask 077
        state="$HOME/.local/state/hypersw/kde-rdp"
        credentials="$state/credentials"
        certificate="$state/tls.crt"
        key="$state/tls.key"
        # A previous RdpGnome generation can have enabled this user unit
        # persistently through grdctl. It is invalid in the KRdp mode and must
        # not survive a managed mode switch.
        ${pkgs.systemd}/bin/systemctl --user disable --now gnome-remote-desktop-headless.service || true
        # A remote-only session cannot answer the portal's approval dialog.  KDE
        # identifies a systemd-managed host app from its unit name; authorize that
        # stable app-id before KRdp asks the Remote Desktop portal for the virtual
        # output and input injection.
        ${pkgs.flatpak}/bin/flatpak permission-set kde-authorized remote-desktop org.kde.krdpserver yes
        ${pkgs.coreutils}/bin/mkdir -p "$state"
        if [ -n ${lib.escapeShellArg cfg.Gui.RdpCredentialsFile} ]; then
          ${pkgs.coreutils}/bin/install -m 600 ${lib.escapeShellArg cfg.Gui.RdpCredentialsFile} "$credentials"
        elif ${if cfg.Gui.RdpPassword == null then "false" else "true"}; then
          printf '%s\n%s\n' ${lib.escapeShellArg cfg.Gui.RdpUsername} ${lib.escapeShellArg (if cfg.Gui.RdpPassword == null then "" else cfg.Gui.RdpPassword)} > "$credentials"
        elif [ ! -s "$credentials" ]; then
          password="$(${pkgs.openssl}/bin/openssl rand -base64 33 | ${pkgs.coreutils}/bin/tr -d '\n')"
          printf '%s\n%s\n' ${lib.escapeShellArg cfg.Gui.RdpUsername} "$password" > "$credentials"
        fi
        username=$(${pkgs.gnused}/bin/sed -n '1p' "$credentials")
        password=$(${pkgs.gnused}/bin/sed -n '2p' "$credentials")
        [ -n "$username" ] || { echo "KRdp credentials need a username" >&2; exit 1; }
        [ -n "$password" ] || { echo "KRdp credentials need a nonempty password" >&2; exit 1; }
        if [ ! -s "$key" ] || [ ! -s "$certificate" ]; then
          ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:3072 -nodes -keyout "$key" -out "$certificate" -days 3650 -subj ${lib.escapeShellArg "/CN=${cfg.Name}-kde-rdp"}
        fi
      '';
    };

    systemd.user.services."app-org.kde.krdpserver" = {
      description = "KRdp server for the managed Plasma Wayland session";
      wantedBy = [ "default.target" ];
      # KRdp's --plasma backend uses the explicit virtual KWin session below.
      # Portal services are deliberately not dependencies: without a physical
      # desktop their settings backend can time out before KRdp opens TCP.
      requires = [
        "hypersw-kde-rdp-setup.service"
        "hypersw-kwin-virtual.service"
      ];
      after = [
        "hypersw-kde-rdp-setup.service"
        "hypersw-kwin-virtual.service"
      ];
      serviceConfig = {
        Type = "simple";
        Restart = "on-failure";
        RestartSec = 2;
        TimeoutStopSec = managedSessionStopTimeout;
        Environment = waylandClientEnvironment ++ [
          "KRDP_LIFECYCLE_HANDLER=${rdpOutputLifecycle}/bin/hypersw-rdp-output-lifecycle"
          # The output every connection streams; see persistentOutput above.
          "KRDP_PERSISTENT_OUTPUT=${persistentOutput}"
          # Paired with KeyRepeat=nothing in keyboardConfig; see KRdpPatches/0026.
          "KRDP_CLIENT_KEY_REPEAT=1"
          # TODO: remove once the 6.8 patch set is known good. KCrash catches
          # SIGSEGV and, when its own handler faults, leaves an unusable core:
          # the crash seen while bringing 0016 up had no recoverable stack at
          # all. KDE_DEBUG=1 disables that handler so systemd-coredump gets the
          # real one.
          "KDE_DEBUG=1"
          # TODO: remove with KDE_DEBUG. Pacing decisions (encoder backpressure,
          # adaptive quality steps) log at debug level only, so without this there
          # is no way to see whether 0018 engages on a slow link.
          "QT_LOGGING_RULES=org.kde.krdp.debug=true"
        ];
      };
      script = ''
        set -euo pipefail
        if [ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
          echo "Virtual KWin socket is unavailable: $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" >&2
          exit 1
        fi
        state="$HOME/.local/state/hypersw/kde-rdp"
        username=$(${pkgs.gnused}/bin/sed -n '1p' "$state/credentials")
        password=$(${pkgs.gnused}/bin/sed -n '2p' "$state/credentials")
        # This is a remote-only container with no DRM/physical output. KRdp
        # streams KWin's persistent Virtual-0 (KRDP_PERSISTENT_OUTPUT) and, on
        # each connection, sets it to the client's reported size and scale.
        exec ${pkgs.kdePackages.krdp}/bin/krdpserver \
          --mode ${krdpMode} \
          --plasma \
          --address ${lib.escapeShellArg cfg.Gui.RdpListenAddress} \
          --port ${toString cfg.Gui.RdpPort} \
          --quality ${toString cfg.Gui.RdpQuality} \
          --username "$username" \
          --password "$password" \
          --certificate "$state/tls.crt" \
          --certificate-key "$state/tls.key"
      '';
    };
  };
}
