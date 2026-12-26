# E-ink lifecycle status screens.
#
# Shows a full-screen frame on the panel at each lifecycle moment (power-on:
# NixOS logo; sleeping, shutting down, rebooting, low battery: the vendor's
# artwork), by drawing through einkbridge with the tiny `eink-show` rm2fb
# client (source in the hardware layer). Frames are fed as RGB888 sized to
# the device profile's panel geometry.
#
# Proprietary line: the CLIENT is public; the vendor PNGs are NOT
# redistributable, so they come from `remarkable.eink.screens` (a path into
# the user's private tree), never vendored in a public repo.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.remarkable.eink;
  device = config.remarkable.device;
  geometry = "${toString device.panel.width}x${toString device.panel.height}";

  # Every draw and frame save goes through the shared helper (eink.nix).
  panel = "${cfg.panel}/bin/remarkable-panel";

  # Convert a PNG → headerless RGB888 raw sized to the panel, alpha flattened
  # onto white. Built on the host (raw pixels are arch-neutral).
  mkFrame = name: png:
    pkgs.runCommandLocal "eink-frame-${name}" {
      nativeBuildInputs = [pkgs.buildPackages.imagemagick];
    } ''
      magick ${png} -background white -flatten \
        -resize ${geometry} -extent ${geometry} -depth 8 rgb:$out
    '';

  # Power-on splash: the NixOS snowflake centered on white, from nixpkgs'
  # freely licensed nixos-icons — no vendor art involved.
  nixosSplash =
    pkgs.runCommandLocal "eink-frame-poweron" {
      nativeBuildInputs = [pkgs.buildPackages.imagemagick];
    } ''
      magick ${pkgs.nixos-icons}/share/icons/hicolor/1024x1024/apps/nix-snowflake.png \
        -background white -flatten -resize 600x600 \
        -gravity center -extent ${geometry} -depth 8 rgb:$out
    '';

  frames = {
    poweron = nixosSplash;
    suspend = mkFrame "suspend" "${cfg.screens}/suspended.png";
    poweroff = mkFrame "poweroff" "${cfg.screens}/poweroff.png";
    reboot = mkFrame "reboot" "${cfg.screens}/rebooting.png";
    lowbatt = mkFrame "lowbatt" "${cfg.screens}/batteryempty.png";
  };

  finalFrameMarker = cfg.finalFrameMarker;
  showLanded = frame: "${panel} show --wait ${frame}";
in {
  options.remarkable.eink.screens = lib.mkOption {
    type = lib.types.nullOr lib.types.path;
    default = null;
    description = ''
      Directory of vendor lifecycle PNGs (suspended.png, poweroff.png,
      rebooting.png, batteryempty.png), extracted from the vendor rootfs
      (/usr/share/remarkable). Not redistributable — set to a path in your
      private config. Until set, the lifecycle screens are inactive (the
      power-on splash included: it draws through the same gated stack).
    '';
  };

  # Command that draws the low-battery frame — consumed by power.nix's battery
  # guard just before it powers off. null (default) when screens are disabled,
  # so power.nix simply skips it.
  options.remarkable.eink.lowBatteryShow = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    internal = true;
    description = "Internal: command to display the low-battery frame.";
  };

  options.remarkable.eink.finalFrameMarker = lib.mkOption {
    type = lib.types.str;
    default = "/run/remarkable-final-frame";
    readOnly = true;
    internal = true;
    description = "Internal: present when the frame on the panel is the last one before power-off; the shutdown screen then draws nothing.";
  };

  config = lib.mkIf (cfg.enable && cfg.screens != null) {
    remarkable.eink.lowBatteryShow = showLanded frames.lowbatt;
    # Stage 1, once the disk is open: the splash, in place of the pad (ask-password.nix)
    # The bridge is stopped right after this. A stop in the middle of a frame crashed the
    # vendor's engine (seen on the device), so the frame must have landed first.
    remarkable.askPassword.unlocked = pkgs.writeShellScript "remarkable-screen-unlocked" "exec ${showLanded frames.poweron}";
    # A power-off of stage 1, when nobody opens the disk
    remarkable.askPassword.powerOff = pkgs.writeShellScript "remarkable-screen-poweroff" "exec ${showLanded frames.poweroff}";

    systemd.services = {
      # KoReader starts only after the splash has drawn: without this it races
      # the splash (its first paint lands ~1 s after the draw and clobbers it),
      # and its early start-attempts restart-churn against the not-yet-ready
      # bridge anyway. After= on the oneshot means "after it exited (drew)".
      koreader.after = ["remarkable-screen-poweron.service"];

      # Power-on splash: replace the bridge boot banner with the NixOS logo
      # once the bridge is up. Stays until the first app draws.
      # `after=remarkable-eink.service` only orders after the unit STARTS, not
      # after the bridge has created /dev/shm/swtfb + /tmp/swtfb.ipc — so wait
      # for the socket first, or the draw races the bridge and fails.
      remarkable-screen-poweron = {
        description = "e-ink power-on splash";
        wantedBy = ["multi-user.target"];
        after = ["remarkable-eink.service"];
        requires = ["remarkable-eink.service"];
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Retry the DRAW, not just the socket's existence: the bridge binds
          # the socket before its Qt engine can render, so a draw right at
          # socket-appearance can fail; on a fresh store the engine takes ~10 s.
          # A failed splash leaves the stale bootloader image on the bistable
          # panel over a healthy system.
          ExecStart = "${panel} try 60 ${frames.poweron}";
        };
      };

      # Shutdown/reboot: ExecStop runs at teardown. Ordered After the bridge,
      # so systemd stops THIS first (reverse order) — the bridge is still
      # alive to draw. The panel is bistable, so the frame persists through
      # power-off.
      remarkable-screen-shutdown = {
        description = "e-ink shutdown/reboot screen";
        wantedBy = ["multi-user.target"];
        after = ["remarkable-eink.service"];
        before = [
          "koreader.service"
          "remarkable-lock-boot.service"
          "remarkable-lock-resume.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/true";
          ExecStop = pkgs.writeShellScript "remarkable-screen-shutdown" ''
            [ -e ${finalFrameMarker} ] && exit 0
            if ${config.systemd.package}/bin/systemctl list-jobs 2>/dev/null | grep -q 'reboot.target'; then
              ${showLanded frames.reboot}
            else
              ${showLanded frames.poweroff}
            fi
          '';
        };
      };

      # Sleep: draw the sleep frame on the way down, restore the app's frame
      # on resume. Three subtleties:
      #  - The draw must land before the freeze (this is Before=sleep.target),
      #    or the system freezes mid-refresh and the app stays on the panel.
      #  - The EPD regulator holds panel power for `vpdd_length` ms after
      #    every refresh (vendor engine sets 30000) and REFUSES to suspend
      #    while that timer runs ("Can't suspend, vpdd timer running" →
      #    -EAGAIN → suspend fails). Write vpdd_length=0 BEFORE the draw: the
      #    draw's enable path cancels any pending timer and val=0 arms no new
      #    one, so the suspend proceeds. ExecStop restores 30000 (VPDD hold
      #    keeps back-to-back page turns fast while reading).
      #  - The sleep frame clobbers the shared framebuffer, and the app
      #    doesn't know a suspend happened, so the app's frame is covered
      #    (`panel cover`) and revealed again on resume. With the lock on,
      #    the lock reveals it after unlock instead (its own `cover` is then a
      #    no-op). StopWhenUnneeded stops the unit when sleep.target
      #    deactivates after resume.
      #  - A suspend taken while a keyguard pad is still up (power pressed on
      #    the pad) leaves that lock job running, so the wake starts no new
      #    pad and nothing would repaint over the sleep art: the pad stays
      #    live but invisible. So the pad's frame is stashed and put back.
      remarkable-screen-sleep = {
        description = "e-ink sleep screen";
        before = ["sleep.target"];
        wantedBy = ["sleep.target"];
        unitConfig.StopWhenUnneeded = true;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writeShellScript "remarkable-screen-sleep" ''
            if ${config.systemd.package}/bin/systemctl show -P ActiveState \
                remarkable-lock-boot.service remarkable-lock-resume.service | grep -qx activating; then
              ${panel} stash pad
            else
              ${panel} cover
            fi
            echo 0 > ${device.eink.vpddSysfsPath}/vpdd_length 2>/dev/null || true
            ${showLanded frames.suspend}
          '';
          ExecStop = pkgs.writeShellScript "remarkable-screen-wake" ''
            echo 30000 > ${device.eink.vpddSysfsPath}/vpdd_length 2>/dev/null || true
            ${panel} unstash pad
            ${lib.optionalString (!config.remarkable.lock.enable) "${panel} reveal"}
          '';
        };
      };
    };
  };
}
