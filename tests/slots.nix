# Runs the slot programs of modules/slots.nix in a VM, on x86 and with no
# device profile.
#
# A second disk holds two partitions named as the device's slots, and a
# directory of plain files stands in for the lpgpr driver. It covers what
# the programs read and write. It does not cover the last step of an
# install: a virtio disk has no boot partitions, so mmc fails there.
{pkgs}:
pkgs.testers.runNixOSTest {
  name = "slots";
  nodes.machine = {...}: {
    imports = [../modules/profile.nix ../modules/slots.nix];
    remarkable.device.lpgprPath = "/run/lpgpr";
    virtualisation.emptyDiskImages = [64];
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "printf 'label: gpt\\nsize=24M, name=root_a\\nsize=24M, name=root_b\\n' | sfdisk /dev/vdb",
        "udevadm settle",
        "mkdir /run/lpgpr",
        "echo a > /run/lpgpr/root_part",
        "echo 1 > /run/lpgpr/roota_errcnt",
        "echo 3 > /run/lpgpr/rootb_errcnt",
        "echo 0 > /run/lpgpr/swu_applied",
        "head -c 8M /dev/urandom > /tmp/image",
    )

    with subtest("the counters say whether a slot is on trial, or given up on"):
        machine.succeed("remarkable-slot-on-trial")
        machine.succeed("remarkable-slot-other-out-of-tries")
        machine.succeed("remarkable-slot-confirm")
        machine.fail("remarkable-slot-on-trial")
        machine.succeed("echo 2 > /run/lpgpr/rootb_errcnt")
        machine.fail("remarkable-slot-other-out-of-tries")

    with subtest("an install writes the other slot, checks it, and gives it all its tries"):
        # Every step before the switch of the boot partition must pass. Leans on the error text of mmc-utils
        out = machine.fail("remarkable-slot-install /tmp/image 2>&1")
        assert "EXT_CSD" in out, out
        machine.succeed(
            "cmp --bytes=$(stat -c %s /tmp/image) /tmp/image /dev/disk/by-partlabel/root_b",
            "[ $(cat /run/lpgpr/rootb_errcnt) = 0 ]",
            "[ $(cat /run/lpgpr/swu_applied) = 1 ]",
        )

    with subtest("an image larger than the slot is not written"):
        machine.succeed("head -c 32M /dev/zero > /tmp/large")
        machine.fail("remarkable-slot-install /tmp/large")
        machine.succeed("cmp --bytes=$(stat -c %s /tmp/image) /tmp/image /dev/disk/by-partlabel/root_b")

    with subtest("a mounted slot is not written"):
        machine.succeed("mkfs.ext4 -q /dev/disk/by-partlabel/root_b && mkdir /mnt && mount /dev/disk/by-partlabel/root_b /mnt")
        machine.fail("remarkable-slot-install /tmp/image")
        machine.succeed("umount /mnt")

    with subtest("a running slot that is not known stops every program"):
        machine.succeed("echo x > /run/lpgpr/root_part")
        machine.fail("remarkable-slot-confirm")
        machine.fail("remarkable-slot-install /tmp/image")
  '';
}
