# The PIN pad as stage 1's password agent.
#
# A tablet has no keyboard, so nothing can answer what systemd asks for in
# stage 1: the passphrase of an encrypted disk (boot.initrd.luks.devices).
# With this, the question is answered on the panel. systemd-cryptsetup does
# the rest as on any machine: it checks the entry, asks again after a wrong
# one, and the boot waits for it. The passphrase must be digits, as the pad
# has no other keys (see the hardware layer's swtfb-pinpad --agent).
#
# The display bridge and the pad are not copied into the initrd. Stage 1
# mounts the system's store under /sysroot before it switches to it, and the
# two run from there, with that store bound over the initrd's own for them
# alone. So the store itself cannot be on the disk that is being unlocked.
#
# The wait has an end. After the timeout, or after three wrong entries, the
# device powers off, with the power-off picture on the panel where the display
# modules have one: it does not stay awake at the pad, and guessing costs a
# boot for every three tries.
#
# Nothing starts before something asks: a path unit watches for a question.
# At the switch to the real root both are stopped, and stage 2 starts the
# bridge again as it always did.
#
# When it breaks
#   journalctl -b -u remarkable-ask-password -u remarkable-ask-password-bridge
#   ls /run/systemd/ask-password                 in stage 1: is something asking?
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.remarkable.askPassword;
  # The system's store, where the pad and the bridge are, in place of the initrd's
  store = "/sysroot/nix/store:/nix/store";
  stage1 = {
    DefaultDependencies = false;
    RequiresMountsFor = "/sysroot/nix/store";
    Conflicts = ["initrd-switch-root.target"];
    Before = ["initrd-switch-root.target"];
  };
  unlockedStop = pkgs.writeShellScript "remarkable-ask-password-unlocked" ''
    [ -e /run/remarkable-ask-password-off ] || exec ${cfg.unlocked}
  '';
in {
  options.remarkable.askPassword = {
    enable = lib.mkEnableOption "the PIN pad as the password agent of stage 1, for an encrypted disk that is opened there";

    timeout = lib.mkOption {
      type = lib.types.str;
      default = "3min";
      description = ''
        How long stage 1 waits for a disk to be opened before it powers the
        device off, as a systemd time span. A boot that nobody attends, as
        the one after an update, would otherwise sit at the pad, awake, until
        the battery is empty.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      internal = true;
      description = "The pad (swtfb-pinpad). The lock module sets it.";
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {};
      internal = true;
      description = "The environment of a client of the panel. The display module sets it.";
    };

    bridge = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      internal = true;
      description = "The command that starts the display bridge, set by the display module. With null the pad runs alone, which only a test wants.";
    };

    powerOff = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      internal = true;
      description = "A program that puts the power-off picture on the panel, set by the display modules. Stage 1 runs it before it powers off: the panel keeps its last picture, which would be the pad.";
    };

    unlocked = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      internal = true;
      description = "A program that puts the boot picture on the panel, set by the display modules. Stage 1 runs it when the bridge is stopped for the switch to the real root: until the system's own bridge draws, seconds later, the panel would show a pad that no longer answers.";
    };

    bridgeBinds = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      internal = true;
      description = "Paths the bridge needs at a fixed place, as BindReadOnlyPaths= entries.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Only stage 1 names them, and they must be in the system's store. So must the
    # initrd's own programs: with the system's store in place of the initrd's, /bin
    # would point at nothing, and the vendor's display engine runs /bin/sh.
    system.extraDependencies =
      [cfg.package pkgs.coreutils config.boot.initrd.systemd.contents."/usr/bin".source]
      ++ lib.optional (cfg.bridge != null) cfg.bridge
      ++ lib.optional (cfg.powerOff != null) cfg.powerOff
      ++ lib.optional (cfg.unlocked != null) unlockedStop;

    # systemd makes /usr read-only in an initrd, so a place to mount on must be in the image
    boot.initrd.systemd.contents = lib.listToAttrs (map (bind: {
        name = "${builtins.unsafeDiscardStringContext (lib.last (lib.splitString ":" bind))}/.mount-point";
        value.text = "";
      })
      cfg.bridgeBinds);

    boot.initrd.systemd = {
      # Every disk that stage 1 opens. systemd-cryptsetup gives up after three
      # wrong entries (tries= in crypttab), and is stopped after the timeout.
      # Both are a failure, and a failure powers the device off: each further
      # three guesses cost a boot. Nothing else slows the guessing, and nothing
      # here slows whoever reads the disk out and guesses elsewhere.
      services."systemd-cryptsetup@" = {
        overrideStrategy = "asDropin";
        serviceConfig = {
          TimeoutStartSec = cfg.timeout;
          # While this unit is still on its way down, so before stage 1 hears of the
          # failure: it then goes to emergency.target, and unmounts the store that the
          # bridge runs from. OnFailure= would come after that.
          ExecStopPost = "/bin/sh -c '[ \"$$SERVICE_RESULT\" = success ] || exec /bin/systemctl start remarkable-ask-password-off.service'";
        };
      };

      # Started by the unit above, and by whatever else in stage 1 cannot go on.
      # Not through poweroff.target: a shutdown unmounts the store before it
      # starts anything, and the picture is drawn by programs from there.
      services.remarkable-ask-password-off = {
        description = "Put the power-off picture on the panel, and power off";
        unitConfig = {
          DefaultDependencies = false;
          SuccessAction = "poweroff-force";
          FailureAction = "poweroff-force";
        };
        # The pad would draw over the picture
        conflicts = ["remarkable-ask-password.path" "remarkable-ask-password.service"];
        after = ["remarkable-ask-password.path" "remarkable-ask-password.service"];
        inherit (cfg) environment;
        serviceConfig = {
          Type = "oneshot";
          ExecStartPre = "${pkgs.coreutils}/bin/touch /run/remarkable-ask-password-off";
          ExecStart =
            if cfg.powerOff != null
            then cfg.powerOff
            else "${pkgs.coreutils}/bin/true";
          BindReadOnlyPaths = [store];
          # It must not hold the power-off up
          TimeoutStartSec = 20;
        };
      };

      # As systemd's own agent for the console is started
      paths.remarkable-ask-password = {
        description = "Watch for a password question, for the PIN pad";
        wantedBy = ["sysinit.target"];
        before = ["paths.target" "cryptsetup.target"];
        conflicts = ["emergency.service" "shutdown.target"];
        unitConfig.DefaultDependencies = false;
        pathConfig = {
          DirectoryNotEmpty = "/run/systemd/ask-password";
          MakeDirectory = true;
        };
      };

      services.remarkable-ask-password = {
        description = "Answer password questions on the PIN pad";
        unitConfig = stage1;
        wants = lib.optional (cfg.bridge != null) "remarkable-ask-password-bridge.service";
        after = lib.optional (cfg.bridge != null) "remarkable-ask-password-bridge.service";
        inherit (cfg) environment;
        serviceConfig = {
          ExecStart = "${cfg.package}/bin/swtfb-pinpad --agent";
          BindReadOnlyPaths = [store];
          # It gives up when the bridge or the touch device stays away. The question is still open.
          Restart = "on-failure";
          RestartSec = 5;
        };
      };

      services.remarkable-ask-password-bridge = lib.mkIf (cfg.bridge != null) {
        description = "e-ink display bridge, for the PIN pad of stage 1";
        unitConfig = stage1;
        # The initrd's own programs are behind the bind of the store. /tmp, which an
        # initrd need not have, is where the bridge and its clients meet.
        path = [pkgs.coreutils];
        serviceConfig = {
          ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p /tmp";
          ExecStart = cfg.bridge;
          # At the switch to the real root, with the pad stopped and the bridge still up.
          # Not at a power-off of stage 1, which has put its own picture there.
          ExecStop = lib.mkIf (cfg.unlocked != null) unlockedStop;
          BindReadOnlyPaths = [store] ++ cfg.bridgeBinds;
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    };
  };
}
