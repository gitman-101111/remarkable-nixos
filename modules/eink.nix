# E-ink display stack.
#
# The panel has no conventional driver — the vendor's libqsgepaper waveform
# engine (proprietary) drives it via a Qt `epaper` platform plugin.
# `einkbridge` (source in the device's hardware layer) wraps that engine and
# exposes an rm2fb-compatible shared-memory + socket protocol so ordinary
# apps can draw.
#
# The proprietary bits (libqsgepaper.so + the epaper/qsgepaper plugins, and
# the per-lot waveform tables) are NOT redistributable — point the options
# below at a directory you extracted from your own device / firmware image
# (see the hardware layer's docs/obtaining-vendor-blobs.md).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.remarkable.eink;
  device = config.remarkable.device;
  einkSrc = "${device.hardwareLayer}/eink";

  # The environment every rm2fb client of this panel needs (the bridge, the
  # fb shim in KoReader, eink-show, the keyguard pad, app sessions): the
  # panel geometry from the device profile (the C defaults are the Move, set
  # regardless so nothing relies on compiled-in values) and the refresh
  # counter that `--wait` style clients watch. One definition, exported to
  # the other modules as cfg.panelEnv / cfg.panelExports.
  panelEnv = {
    SWTFB_WIDTH = toString device.panel.width;
    SWTFB_HEIGHT = toString device.panel.height;
    SWTFB_REFRESH_COUNT = "${device.eink.vpddSysfsPath}/refresh_count";
  };
  panelExports = lib.concatStrings (lib.mapAttrsToList (n: v: "export ${n}=${v}\n") panelEnv);

  # einkbridge, built FROM SOURCE — reproducible, so no prebuilt binary rides
  # in the vendor bundle. The catch: the vendor `epaper`/`qsgepaper` Qt
  # plugins have ABI deps on reMarkable's PATCHED Qt 6.8.2, and stock nixpkgs
  # Qt hard-segfaults them. So: COMPILE against nixpkgs Qt6 HEADERS (newer is
  # fine — the source avoids >6.8 APIs), but LINK against the VENDOR Qt 6.8.2
  # `.so` stubs in the bundle with `--allow-shlib-undefined`, so the binary
  # references only symbols that exist at runtime in vendor Qt 6.8.2.
  # Explicit -I/-L (no qt in buildInputs) keeps nixpkgs Qt libs OUT of the
  # link path. patchelf then repoints the ELF interpreter + rpath at the
  # nix-store bundle. DT_RPATH, not RUNPATH: it also serves the vendor libs'
  # deps and dlopen()ed plugins, so no LD_LIBRARY_PATH (which would leak the
  # vendor libc into the shells libqsgepaper spawns).
  einkbridge = pkgs.stdenv.mkDerivation {
    pname = "einkbridge";
    version = "3";
    src = "${einkSrc}/src";
    nativeBuildInputs = [pkgs.patchelf];
    dontWrapQtApps = true;
    # fixup's --shrink-rpath would turn the DT_RPATH into RUNPATH.
    dontPatchELF = true;
    buildPhase = ''
      runHook preBuild
      $CXX -O2 -fPIE -std=c++17 \
        -I${pkgs.qt6.qtbase}/include \
        -I${pkgs.qt6.qtbase}/include/QtCore \
        -I${pkgs.qt6.qtbase}/include/QtGui \
        -I${pkgs.qt6.qtdeclarative}/include \
        -I${pkgs.qt6.qtdeclarative}/include/QtQuick \
        -I${pkgs.qt6.qtdeclarative}/include/QtQml \
        -L${cfg.vendorRuntime}/lib \
        -Wl,--allow-shlib-undefined \
        einkbridge.cpp \
        -lQt6Core -lQt6Gui -lQt6Quick -lQt6Qml \
        -o einkbridge
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      install -Dm755 einkbridge $out/bin/einkbridge
      patchelf --set-interpreter ${cfg.vendorRuntime}/lib/ld-linux-aarch64.so.1 \
               --force-rpath --set-rpath ${cfg.vendorRuntime}/lib $out/bin/einkbridge
      runHook postInstall
    '';
  };

  launcher = pkgs.writeShellScript "remarkable-eink-bridge" ''
    # Kill anything holding the DRM device (stale from an unclean exit).
    # fuser scans /proc in C; an equivalent per-fd shell loop costs ~8 s of
    # fork/exec on this CPU and dominated the bridge's start-to-render time.
    for c in /sys/class/drm/card[0-9]*; do
      case "''${c##*/}" in *-*) continue ;; esac # connectors (card0-LVDS-1)
      [ "$(${pkgs.coreutils}/bin/basename "$(${pkgs.coreutils}/bin/readlink -f "$c/device")")" = vkms ] && continue
      ${pkgs.psmisc}/bin/fuser -k "/dev/dri/''${c##*/}" 2>/dev/null || true
    done
    rm -f /tmp/epframebuffer.lock /tmp/swtfb.ipc /dev/shm/swtfb
    [ -f /tmp/epd.lock ] || { touch /tmp/epd.lock; chmod +x /tmp/epd.lock; }

    ${panelExports}

    # ALL Qt paths point into the vendor bundle (its own Qt 6.8.2 + plugins +
    # qml). Do NOT mix in nixpkgs Qt plugins/qml.
    export QT_QPA_PLATFORM=epaper
    export QT_QUICK_BACKEND=epaper
    unset LD_LIBRARY_PATH # libraries come from the binary's DT_RPATH
    export QT_PLUGIN_PATH=${cfg.vendorRuntime}/plugins
    export QT_QPA_PLATFORM_PLUGIN_PATH=${cfg.vendorRuntime}/plugins/platforms
    export QML2_IMPORT_PATH=${cfg.vendorRuntime}/qml
    export QML_IMPORT_PATH=${cfg.vendorRuntime}/qml
    export QT_QPA_FONTDIR=${cfg.vendorRuntime}/fonts
    export RM_WAVEFORM_DIR=${cfg.waveforms}
    # libqsgepaper calls `devconfig serial_number_epd` via popen()
    export PATH=${cfg.vendorRuntime}/bin:$PATH
    exec ${einkbridge}/bin/einkbridge ${einkSrc}/bridge.qml
  '';

  # The one front door to the panel for every system script (lifecycle
  # screens, lock, app sessions): geometry and the refresh counter set once,
  # plus the frame bookkeeping they all share.
  #   show [--wait] FILE   draw a full frame (--wait: until it has landed)
  #   try SECS FILE        retry `show` until the bridge can render (it binds
  #                        its socket before the engine can draw)
  #   cover / reveal       keep the app's frame while something else is on
  #                        the panel, and put it back. One slot, first cover
  #                        wins: sleep and lock nest without passing files.
  #   stash / unstash NAME the same for a named extra frame
  # Slots live in $REMARKABLE_PANEL_DIR (default /run/remarkable-panel).
  panel = pkgs.writeShellScriptBin "remarkable-panel" ''
    ${panelExports}
    show=${cfg.showPackage}/bin/eink-show
    dir=''${REMARKABLE_PANEL_DIR:-/run/remarkable-panel}
    save() { mkdir -p "$dir" && cp /dev/shm/swtfb "$dir/$1" 2>/dev/null; }
    restore() {
      [ -f "$dir/$1" ] || return 0
      $show "$dir/$1" 2>/dev/null
      rm -f "$dir/$1"
    }
    case "$1" in
      show) shift; exec $show "$@" ;;
      try)
        for _ in $(${pkgs.coreutils}/bin/seq 1 "$2"); do
          [ -S /tmp/swtfb.ipc ] && $show "$3" 2>/dev/null && exit 0
          ${pkgs.coreutils}/bin/sleep 1
        done
        exit 1 ;;
      cover) [ -e "$dir/app" ] || save app ;;
      reveal) restore app ;;
      stash) save "$2" ;;
      unstash) restore "$2" ;;
      *) echo "usage: remarkable-panel show|try|cover|reveal|stash|unstash" >&2; exit 2 ;;
    esac
    exit 0
  '';
in {
  options.remarkable.eink = {
    enable = lib.mkEnableOption "e-ink display bridge" // {default = true;};

    vendorRuntime = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Directory holding the extracted vendor Qt/eink runtime:
        `lib/libqsgepaper.so` (+ Qt6 deps) and
        `plugins/platforms/libepaper.so` + `plugins/scenegraph/libqsgepaper.so`.
        Extract from your own device — not redistributable. Until set, the
        e-ink service stays inactive.
      '';
    };

    waveforms = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Directory with the panel's waveform / colortable tables (→ /usr/share/remarkable).";
    };

    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = einkbridge;
      description = "The built einkbridge package.";
    };

    showPackage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = pkgs.stdenv.mkDerivation {
        pname = "remarkable-eink-show";
        version = "1";
        src = "${einkSrc}/src";
        dontConfigure = true;
        buildPhase = "$CC -O2 -o chiappa-eink-show chiappa-eink-show.c";
        installPhase = "install -Dm755 chiappa-eink-show $out/bin/eink-show";
      };
      description = "The rm2fb full-frame show client (used through `panel`).";
    };

    panel = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      default = panel;
      description = "Internal: the remarkable-panel helper every system script draws and saves frames through.";
    };

    panelEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      internal = true;
      default = panelEnv;
      description = "Internal: the environment every rm2fb client of the panel needs (geometry, refresh counter), for systemd units.";
    };

    panelExports = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      internal = true;
      default = panelExports;
      description = "Internal: panelEnv as shell export lines, for launcher scripts.";
    };
  };

  config = lib.mkMerge [
    # Warn (don't fail) if enabled but the vendor blobs aren't wired up yet.
    (lib.mkIf (cfg.enable && (cfg.vendorRuntime == null || cfg.waveforms == null)) {
      warnings = [
        "remarkable.eink is enabled but remarkable.eink.vendorRuntime/waveforms are unset — the e-ink display will not start. Extract them from your device (see the hardware layer's docs/obtaining-vendor-blobs.md) and set the options."
      ];
    })

    (lib.mkIf (cfg.enable && cfg.vendorRuntime != null && cfg.waveforms != null) {
      # SWTCON hardcodes /usr/share/remarkable regardless of RM_WAVEFORM_DIR,
      # so symlink the waveform dir there.
      systemd.tmpfiles.rules = [
        "L+ /usr/share/remarkable - - - - ${cfg.waveforms}"
      ];

      # Stage 1's PIN pad draws through the same bridge (ask-password.nix).
      # SWTCON reads its tables at a fixed place, as above.
      remarkable.askPassword = {
        environment = lib.mkDefault panelEnv;
        bridge = lib.mkDefault launcher;
        bridgeBinds = ["/sysroot${cfg.waveforms}:/usr/share/remarkable"];
        # A white panel, unless the lifecycle screens have a picture (eink-screens.nix)
        powerOff = lib.mkDefault (pkgs.writeShellScript "remarkable-panel-blank" ''
          ${pkgs.coreutils}/bin/head -c ${toString (device.panel.width * device.panel.height * 3)} /dev/zero \
            | ${pkgs.coreutils}/bin/tr '\0' '\377' > /run/remarkable-blank-frame
          exec ${panel}/bin/remarkable-panel show --wait /run/remarkable-blank-frame
        '');
      };

      # Warm the bridge's pages before/while it links: the vendor Qt runtime
      # is ~90 MB and demand-paging it during dynamic linking costs seconds of
      # random eMMC reads on a cold cache; one sequential pass through the
      # runtime + binary populates the page cache much faster. Runs in
      # parallel from local-fs — the bridge does not wait for it.
      systemd.services.remarkable-eink-readahead = {
        description = "e-ink bridge library readahead";
        wantedBy = ["multi-user.target"];
        after = ["local-fs.target"];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "remarkable-eink-readahead" ''
            ${pkgs.findutils}/bin/find -L ${cfg.vendorRuntime} ${einkbridge} \
              -type f -exec ${pkgs.coreutils}/bin/cat {} + > /dev/null 2>&1 || true
          '';
        };
      };

      systemd.services.remarkable-eink = {
        description = "e-ink display bridge";
        wantedBy = ["multi-user.target"];
        # Never give up, but back off. The vendor engine sometimes aborts at
        # start ("Failed to initialize SWTCON", seen on the first boot after a
        # flash) and a later try succeeds. A start limit left the panel dead
        # until reboot: no splash, keyguard, reader or sleep art. The backoff
        # (8 s up to 2 min) keeps a real crash loop off the CPU and battery.
        startLimitIntervalSec = 0;
        serviceConfig = {
          ExecStart = launcher;
          Restart = "on-failure";
          RestartSec = 8;
          RestartSteps = 5;
          RestartMaxDelaySec = 120;
          # SWTCON's generator thread wants SCHED_FIFO → needs CAP_SYS_NICE (run as root).
          User = "root";
        };
      };
    })
  ];
}
