# Boots modules/verity.nix in QEMU, on x86 and with no device profile.
#
# QEMU's -kernel, -initrd and -append stand in for the vendor U-Boot: a
# command line with root=<the slot> and no init=, and a disk that is one ext4
# slot image. The first boot must come up from the store image under
# dm-verity. The second boots a slot whose store image has one bad block, and
# must not come up.
{
  nixpkgs,
  pkgs,
}: let
  machine = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ../modules/verity.nix
      ({
        pkgs,
        modulesPath,
        ...
      }: {
        imports = [(modulesPath + "/profiles/minimal.nix")];
        remarkable.boot.verity.enable = true;
        boot.loader.grub.enable = false;
        # Built into the device's kernel, modules in this one
        boot.initrd.kernelModules = ["virtio_blk" "virtio_pci" "ext4" "erofs" "loop" "dm_verity"];
        networking.hostName = "verity";
        system.stateVersion = "26.05";

        systemd.services.verity-report = {
          description = "Say on the console what the system booted from, then power off";
          wantedBy = ["multi-user.target"];
          after = ["multi-user.target"];
          path = [pkgs.cryptsetup pkgs.util-linux pkgs.coreutils pkgs.nix];
          serviceConfig.Type = "oneshot";
          script = ''
            {
              echo "REPORT store: $(veritysetup status store | tr -s ' \n' ' ')"
              echo "REPORT root: $(findmnt -no FSTYPE /)"
              echo "REPORT nix-store: $(findmnt -no FSTYPE,OPTIONS /nix/store)"
              if touch /nix/store/probe 2> /dev/null; then echo "REPORT write: allowed"; else echo "REPORT write: refused"; fi
              echo "REPORT system: $(readlink /run/current-system)"
              echo "REPORT nix-db: $(nix-store -q --references /run/current-system 2>&1 | wc -l) references"
              nix-store -q --references /run/current-system 2>&1 | head -2
              echo "REPORT done"
            } > /dev/console
            systemctl poweroff --no-block
          '';
        };
      })
    ];
  };
  inherit (machine.config.system) build;
in
  pkgs.runCommand "verity-check" {
    nativeBuildInputs = [pkgs.qemu_kvm pkgs.e2fsprogs];
    requiredSystemFeatures = ["kvm"];
  } ''
    boot() {
      timeout "$1" qemu-kvm -m 2048 -nographic -no-reboot \
        -kernel ${build.toplevel}/kernel -initrd ${build.verityInitrd} \
        -append "console=ttyS0 root=/dev/vda rootfstype=ext4 ro panic=-1" \
        -drive file="$2",format=raw,if=virtio,readonly=on
    }

    boot 600 ${build.slotImage} | tee good.log
    grep -q "REPORT store: .*type: VERITY.*status: verified" good.log
    grep -q "REPORT root: tmpfs" good.log
    grep -q "REPORT nix-store: erofs ro" good.log
    grep -q "REPORT write: refused" good.log
    grep -q "REPORT system: ${build.toplevel}" good.log
    grep -q "REPORT nix-db: [1-9][0-9]* references" good.log
    ! grep -q "REPORT nix-db: .*error" good.log
    grep -q "REPORT done" good.log

    # One bad block: the first of the store image, which the mount reads
    cp ${build.slotImage} bad.img
    chmod +w bad.img
    block=$(debugfs -R "bmap /store.erofs 0" bad.img 2> /dev/null)
    blocksize=$(dumpe2fs -h bad.img 2> /dev/null | sed -n 's/^Block size: *//p')
    head -c "$blocksize" /dev/zero | tr '\0' '\377' \
      | dd of=bad.img bs="$blocksize" seek="$block" conv=notrunc status=none
    boot 120 bad.img | tee bad.log || true
    grep -q "verity: .*data block 0 is corrupted" bad.log
    ! grep -q "REPORT done" bad.log

    mkdir -p $out
    cp good.log bad.log $out/
  ''
