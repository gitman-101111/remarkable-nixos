# The two root slots, from the running system: install into the other one,
# and tell the boot loader how this one did.
#
# The vendor U-Boot starts the slot of the eMMC's enabled boot partition:
# boot0 for root_a, boot1 for root_b. Before each start it raises that slot's
# error counter, two bits of a battery-backed register (the lpgpr driver shows them in sysfs).
# At three it starts the other slot. So a slot stays on trial until the
# running system writes its counter back to zero.
#
# These programs change nothing by being built. remarkable.slots.confirmAtBoot
# (the default) keeps the counters cleared at every boot that reaches
# multi-user. A system that updates itself turns it off, and calls
# remarkable-slot-confirm after its own checks.
#
#   remarkable-slot-install <slot image>   write the other slot, and make it the next to start
#   remarkable-slot-confirm                this boot was good: clear this slot's counter
#   remarkable-slot-on-trial               exits 0 while this slot's counter is not zero
#   remarkable-slot-other-out-of-tries     exits 0 when the boot loader gave up on the other slot
#
# ⚠️ An install writes the other slot whole. Whatever ran there is gone, and
# with it the system to fall back to until the new one has started once.
#
# What the vendor U-Boot does is in its published source (reMarkable/uboot-imx-rm,
# board/reMarkable/chiappa/spl.c, abpart_check). A slot whose counter is at
# three is not started: U-Boot enables the other boot partition and resets,
# and the counter stays at three. With the "update applied" flag set, that is
# all. Without it, U-Boot marks the other slot as a fallback and starts it
# with RESCUE=1 in systemd's environment, at every boot from then on. So an
# install sets the flag, and a confirmed boot clears it.
#
# ✋ Both counters need the hardware layer's nvmem fix (chiappa, patch 0018).
# A kernel without it clears slot B's counter at every start, so a slot B
# that does not boot is never given up on.
#
# When it breaks
#   cat /sys/devices/platform/lpgpr/root_part /sys/devices/platform/lpgpr/root?_errcnt
#   mmc extcsd read /dev/mmcblk0 | grep -i PARTITION_CONFIG     the boot partition that is enabled
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.remarkable.slots;
  device = config.remarkable.device;

  # Sets: lp, current, other (a or b), and number (the boot partition of a slot)
  slotLib = ''
    lp=${device.lpgprPath}
    current=$(tr -d '[:space:]' < "$lp/root_part")
    case $current in
      a) other=b ;;
      b) other=a ;;
      *)
        echo "$lp/root_part says '$current': the running slot is not known" >&2
        exit 1
        ;;
    esac
    number() {
      case $1 in
        a) echo 1 ;;
        b) echo 2 ;;
      esac
    }
  '';
  slotProgram = name: text:
    pkgs.writeShellApplication {
      inherit name;
      # Each program uses a part of what slotLib sets up
      excludeShellChecks = ["SC2034" "SC2329"];
      runtimeInputs = [pkgs.coreutils pkgs.util-linux pkgs.mmc-utils];
      text = slotLib + text;
    };
in {
  options.remarkable.slots = {
    confirmAtBoot = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Clear both slots' error counters at every boot that reaches
        multi-user.target. Turn it off when something else decides that a
        boot was good, and calls remarkable-slot-confirm.
      '';
    };

    install = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "remarkable-slot-install: writes a slot image to the slot that is not running, and makes that slot the next to start.";
    };
    confirm = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "remarkable-slot-confirm: clears the running slot's error counter.";
    };
    onTrial = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "remarkable-slot-on-trial: exits 0 while the running slot's error counter is not zero.";
    };
    otherOutOfTries = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "remarkable-slot-other-out-of-tries: exits 0 when the other slot's error counter is at its limit.";
    };
  };

  config = {
    remarkable.slots = {
      install = slotProgram "remarkable-slot-install" ''
        image=''${1:?usage: remarkable-slot-install <slot image>}
        target=$(readlink -f "/dev/disk/by-partlabel/root_$other")
        [ -b "$target" ] || { echo "no root_$other partition" >&2; exit 1; }
        # The slot that booted, as the boot loader named it. Never that one.
        case " $(< /proc/cmdline) " in
          *" root=$target "*)
            echo "$target is the running slot: not written" >&2
            exit 1
            ;;
        esac
        if findmnt --source "$target" > /dev/null; then
          echo "$target is mounted: not written" >&2
          exit 1
        fi
        size=$(stat -L -c %s "$image")
        if [ "$size" -gt "$(blockdev --getsize64 "$target")" ]; then
          echo "$image is larger than root_$other" >&2
          exit 1
        fi
        dd if="$image" of="$target" bs=4M conv=fsync status=none
        # Read back before the switch: a slot that holds something else must not be the next to start
        if [ "$(head -c "$size" "$target" | sha256sum)" != "$(sha256sum < "$image")" ]; then
          echo "root_$other does not read back as the image: not switched" >&2
          exit 1
        fi
        # A new system starts with all its tries
        echo 0 > "$lp/root''${other}_errcnt"
        # Tells the boot loader that a fallback from it is no rescue
        echo 1 > "$lp/swu_applied"
        mmc bootpart enable "$(number "$other")" 0 "/dev/$(lsblk -ndo PKNAME "$target")"
        echo "root_$other is written and is the next to start"
      '';
      confirm = slotProgram "remarkable-slot-confirm" ''
        echo 0 > "$lp/root''${current}_errcnt"
        echo 0 > "$lp/swu_applied"
      '';
      onTrial = slotProgram "remarkable-slot-on-trial" ''
        [ "$(tr -d '[:space:]' < "$lp/root''${current}_errcnt")" != 0 ]
      '';
      otherOutOfTries = slotProgram "remarkable-slot-other-out-of-tries" ''
        [ "$(tr -d '[:space:]' < "$lp/root''${other}_errcnt")" = 3 ]
      '';
    };

    environment.systemPackages = [cfg.install cfg.confirm cfg.onTrial cfg.otherOutOfTries];
  };
}
