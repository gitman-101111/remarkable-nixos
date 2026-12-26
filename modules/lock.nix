# PIN keyguard: stops stray input (in a bag, a pocket) from turning pages or
# opening things on a woken device. Not a security boundary and not
# encryption: disk contents remain readable over SDP / with physical eMMC
# access, and a pad that cannot run fails open (see displayWait).
#
# swtfb-pinpad (hardware layer source) draws a numeric pad through einkbridge
# and reads the touchscreen directly; it blocks until the PIN matching the
# salted hash in pinFile is entered. With no pinFile present the lock is
# inactive. Set the PIN once, on the device:
#   sudo remarkable-lock-setpin <digits>
#
# Lock points: boot (before the reader UI starts) and resume from suspend.
# On resume the reader app is already running and repaints the panel, so the
# lock freezes it (SIGSTOP) while the pad is up and thaws it (SIGCONT) after —
# otherwise the app draws over the pad, leaving it invisible but still live.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.remarkable.lock;
  device = config.remarkable.device;
  systemctl = "${config.systemd.package}/bin/systemctl";
  panel = "${config.remarkable.eink.panel}/bin/remarkable-panel";
  freezeCmds = op:
    lib.concatMapStrings (u: "${systemctl} kill -s ${op} ${u} 2>/dev/null || true\n") cfg.freezeUnits;

  pinpad = pkgs.stdenv.mkDerivation {
    pname = "swtfb-pinpad";
    version = "1";
    src = "${device.hardwareLayer}/eink/src";
    buildInputs = [pkgs.libxcrypt];
    dontConfigure = true;
    buildPhase = "$CC -O2 -o swtfb-pinpad swtfb-pinpad.c -lcrypt";
    installPhase = "install -Dm755 swtfb-pinpad $out/bin/swtfb-pinpad";
  };

  setpin = pkgs.writeShellScriptBin "remarkable-lock-setpin" ''
    [ -n "$1" ] || { echo "usage: remarkable-lock-setpin <digits>"; exit 2; }
    ${pkgs.coreutils}/bin/install -d -m 0700 "$(dirname ${cfg.pinFile})"
    exec ${pinpad}/bin/swtfb-pinpad --set ${cfg.pinFile} "$1"
  '';

  lockScript = pkgs.writeShellScript "remarkable-lock" ''
    # The pad clobbers the shared framebuffer and the frozen app never learns
    # of it, so keep the app's frame (a no-op when the sleep screen already
    # did) and put it back on unlock. Without this the panel keeps showing
    # the pad after unlock (it is bistable, and the app only repaints on
    # input), so the reader stays hidden until the screen is tapped.
    ${panel} cover
    # Freeze the reader app so it cannot repaint over the pad (a no-op at boot,
    # where it is not yet running); thawed on unlock or pad failure.
    ${freezeCmds "STOP"}
    thaw() {
      ${panel} reveal
      ${freezeCmds "CONT"}
    }
    # Stopped (timeout → suspend, or shutdown): stay frozen and covered, the
    # next wake's lock takes over.
    trap thaw EXIT
    trap 'trap - EXIT; exit 143' TERM
    # Exit 0 = unlocked or no PIN set; 3 = could not run, usually because the
    # bridge is not drawing yet (it may still be starting, or backing off
    # after a failed start). Retry that for displayWait, so the keyguard
    # appears once the panel works. After that, fail open: the reader must
    # not be stranded behind a pad that cannot run.
    deadline=$(( $(${pkgs.coreutils}/bin/date +%s) + ${toString cfg.displayWait} ))
    while :; do
      ${pinpad}/bin/swtfb-pinpad ${cfg.pinFile}
      rc=$?
      [ "$rc" -eq 3 ] && [ "$(${pkgs.coreutils}/bin/date +%s)" -lt "$deadline" ] || exit "$rc"
      ${pkgs.coreutils}/bin/sleep 5
    done
  '';

  startGated = lib.optionalString (cfg.gateUnits != []) ''
    ${systemctl} start --no-block ${lib.escapeShellArgs cfg.gateUnits}
  '';

  # ExecStopPost for both lock units. Only the timeout case suspends: a
  # `systemctl stop` must not become a suspend — power.nix cancels this unit's
  # job on the long-standby wake while racing a poweroff. Suspending (rather
  # than unlocking or powering off) keeps the device locked: the next wake
  # re-runs the resume lock.
  lockStopPost = pkgs.writeShellScript "remarkable-lock-stop-post" ''
    case "$SERVICE_RESULT" in
      timeout) ${systemctl} suspend ;;
      exit-code) ${startGated} ;;
    esac
  '';
in {
  options.remarkable.lock = {
    enable = lib.mkEnableOption "PIN lock screen on resume, and on boot (atBoot)";
    pinFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/lock/pin";
      description = "Path of the salted PIN hash (crypt SHA-512). Absent file = lock inactive.";
    };
    freezeUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optional config.remarkable.koreader.enable "koreader.service";
      defaultText = lib.literalExpression ''lib.optional config.remarkable.koreader.enable "koreader.service"'';
      description = "Systemd units SIGSTOP'd while the lock pad is shown (so the running app cannot repaint over it) and SIGCONT'd after unlock.";
    };
    gateUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optional (config.remarkable.koreader.enable && config.remarkable.koreader.autostart) "koreader.service";
      defaultText = lib.literalExpression ''lib.optional (config.remarkable.koreader.enable && config.remarkable.koreader.autostart) "koreader.service"'';
      description = "Systemd units started by an unlock instead of by boot: removed from their WantedBy= targets and started once a lock pad is passed (boot or resume).";
    };
    displayWait = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 300;
      description = ''
        Seconds a pad that cannot draw (bridge not up yet, or backing off
        after a failed start) is retried before the lock fails open and lets
        the gated apps start. The bridge's restart backoff tops out at 2 min,
        so the default covers a couple of retries.
      '';
    };
    resumeTimeout = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "5min";
      description = ''
        systemd time span after which an unanswered resume PIN pad gives up and
        the device suspends again, still locked. swtfb-pinpad otherwise blocks
        forever with the reader SIGSTOP'd behind it, so a wake nobody answers
        parks the device awake and its idle-suspend can never fire. null keeps
        the pad up indefinitely.
      '';
    };
    atBoot = lib.mkOption {
      type = lib.types.bool;
      default = !config.remarkable.askPassword.enable;
      defaultText = lib.literalExpression "!config.remarkable.askPassword.enable";
      description = ''
        Show the pad after a boot, and not only after a resume. Off by
        default where stage 1 already asked for a PIN, to open the disk
        (remarkable.askPassword). The units of gateUnits are then started
        by the boot itself.
      '';
    };
    bootTimeout = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Same, for the boot PIN pad: an unanswered pad suspends the device,
        still locked. Distinct from resumeTimeout because the reader is not
        running yet at boot, so there is no idle-suspend to fall back on — but
        someone who just pressed power is usually present, so this wants a
        longer grace period. null (the default) keeps the pad up indefinitely.
      '';
    };
  };

  config = lib.mkMerge [
    # The same pad answers stage 1's password questions (ask-password.nix)
    {remarkable.askPassword.package = lib.mkDefault pinpad;}
    (lib.mkIf cfg.enable (lib.mkMerge [
      {
        environment.systemPackages = [setpin];

        # Boot: after the splash (drawn = bridge fully ready; the pad paints over
        # it — After= on the splash unit is a no-op when screens are disabled),
        # before the reader UI.
        systemd.services.remarkable-lock-boot = {
          description = "PIN lock (boot)";
          environment = config.remarkable.eink.panelEnv; # the pad is an rm2fb client
          wantedBy = ["multi-user.target"];
          after = ["remarkable-eink.service" "remarkable-screen-poweron.service"];
          wants = ["remarkable-eink.service"];
          # Never re-run mid-session. switch-to-configuration otherwise restarts
          # this whenever the lock script changes, which re-locks an already
          # unlocked device, blocks the deploy on physical PIN entry, and paints
          # the pad over a live reader.
          restartIfChanged = false;
          serviceConfig =
            {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart =
                if cfg.atBoot
                then lockScript
                else "${pkgs.coreutils}/bin/true";
              ExecStartPost = pkgs.writeShellScript "remarkable-lock-start-gated" startGated;
            }
            // lib.optionalAttrs cfg.atBoot {
              ExecStopPost = lockStopPost;
            }
            // lib.optionalAttrs (cfg.atBoot && cfg.bootTimeout != null) {
              TimeoutStartSec = cfg.bootTimeout;
            };
        };

        # Resume: runs after each suspend cycle completes.
        systemd.services.remarkable-lock-resume = {
          description = "PIN lock (resume)";
          environment = config.remarkable.eink.panelEnv;
          wantedBy = ["suspend.target"];
          after = ["systemd-suspend.service"];
          serviceConfig =
            {
              Type = "oneshot";
              ExecStart = lockScript;
              ExecStartPost = pkgs.writeShellScript "remarkable-lock-start-gated" startGated;
              ExecStopPost = lockStopPost;
            }
            // lib.optionalAttrs (cfg.resumeTimeout != null) {
              TimeoutStartSec = cfg.resumeTimeout;
            };
        };
      }
      {
        systemd.services = lib.genAttrs (map (lib.removeSuffix ".service") cfg.gateUnits) (_: {
          wantedBy = lib.mkForce [];
          after = ["remarkable-lock-boot.service"];
        });
      }
    ]))
  ];
}
