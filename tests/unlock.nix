# Boots modules/ask-password.nix in QEMU, on x86 and with no device profile:
# stage 1 has an encrypted disk to open, and the PIN pad is what answers.
#
# As in verity.nix, QEMU stands in for the vendor U-Boot and the first disk is
# a slot image. The second disk is LUKS. The pad is built with -DHEADLESS, so
# it has no panel and reads its keys from the kernel command line. Three boots:
# a wrong PIN and then the right one, three wrong PINs, and no key at all. The
# last two must power the machine off, after the power-off picture.
# A script stands in for the display bridge. What this shows is the units: both start
# when systemd-cryptsetup asks and run from the store under /sysroot (the pad is not
# in the initrd), the bridge finds what it needs, the pad is asked again after
# the wrong PIN, and is gone after the
# switch to the real root.
{
  nixpkgs,
  pkgs,
  hardware,
}: let
  pin = "2580";
  pad = pkgs.runCommandCC "swtfb-pinpad-headless" {buildInputs = [pkgs.libxcrypt];} ''
    mkdir -p $out/bin $out/libexec
    $CC -O2 -DHEADLESS -o $out/libexec/swtfb-pinpad ${hardware}/eink/src/swtfb-pinpad.c -lcrypt
    cat > $out/bin/swtfb-pinpad <<EOF
    #!${pkgs.runtimeShell}
    # The keys come on the kernel command line, so one system serves every boot below
    read -r line < /proc/cmdline
    keys=
    case \$line in *padkeys=*) keys=\''${line##*padkeys=}; keys=\''${keys%% *} ;; esac
    exec $out/libexec/swtfb-pinpad "\$@" < <(printf %s "\$keys")
    EOF
    chmod +x $out/bin/swtfb-pinpad
  '';
  waveforms = pkgs.runCommand "waveforms-stand-in" {} "mkdir $out && touch $out/marker";
  machine = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      ../modules/verity.nix
      ../modules/ask-password.nix
      ({
        pkgs,
        modulesPath,
        ...
      }: {
        imports = [(modulesPath + "/profiles/minimal.nix")];
        remarkable.boot.verity.enable = true;
        remarkable.askPassword = {
          enable = true;
          package = pad;
          # Stands in for the display bridge: it must find the bound directory, a
          # shell at /bin/sh (the vendor's engine starts programs with one), and a /tmp
          bridge = pkgs.writeShellScript "bridge-stand-in" ''
            PATH=${pkgs.coreutils}/bin
            if [ -e /usr/share/remarkable/marker ] && /bin/sh -c true && touch /tmp/swtfb.ipc; then
              echo BRIDGE-STAND-IN-UP > /dev/console
            else
              echo BRIDGE-STAND-IN-BROKEN > /dev/console
            fi
            echo $$ > /tmp/bridge-stand-in.pid
            exec sleep infinity
          '';
          bridgeBinds = ["/sysroot${waveforms}:/usr/share/remarkable"];
          timeout = "40s";
          # Stand in for the pictures: there is no panel. A draw takes a moment, and needs the bridge.
          unlocked = pkgs.writeShellScript "unlocked-picture" "${pkgs.coreutils}/bin/sleep 2; echo UNLOCKED-PICTURE > /dev/console";
          powerOff = pkgs.writeShellScript "power-off-picture" ''
            ${pkgs.coreutils}/bin/sleep 2
            kill -0 "$(${pkgs.coreutils}/bin/cat /tmp/bridge-stand-in.pid)" && echo POWER-OFF-PICTURE > /dev/console
          '';
          environment = {
            SWTFB_WIDTH = "954";
            SWTFB_HEIGHT = "1696";
            SWTFB_PINPAD_DEBUG = "1";
          };
        };
        boot.initrd.luks.devices.data.device = "/dev/vdb";
        boot.loader.grub.enable = false;
        # Built into the device's kernel, modules in this one
        boot.initrd.kernelModules = ["virtio_blk" "virtio_pci" "ext4" "erofs" "loop" "dm_verity" "dm_crypt"];
        networking.hostName = "unlock";
        system.stateVersion = "26.05";
        system.extraDependencies = [waveforms pkgs.procps];

        systemd.services.unlock-report = {
          description = "Say on the console how the disk was opened, then power off";
          wantedBy = ["multi-user.target"];
          after = ["multi-user.target"];
          path = [pkgs.cryptsetup pkgs.procps pkgs.coreutils pkgs.gnugrep];
          serviceConfig.Type = "oneshot";
          script = ''
            {
              echo "REPORT data: $(cryptsetup status data | tr -s ' \n' ' ')"
              echo "REPORT answered: $(journalctl -b -o cat -u remarkable-ask-password | grep -c answered)"
              echo "REPORT pad-after-switch: $(pgrep -c swtfb-pinpad)"
              journalctl -b -o cat -u remarkable-ask-password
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
  pkgs.runCommand "unlock-check" {
    nativeBuildInputs = [pkgs.qemu_kvm pkgs.cryptsetup pkgs.cpio pkgs.zstd];
    requiredSystemFeatures = ["kvm"];
  } ''
    # The pad must come from the system's store, not from the initrd
    if zstd -dc ${build.verityInitrd} | cpio -t 2> /dev/null | grep -q swtfb-pinpad; then
      echo "the pad is in the initrd"
      exit 1
    fi

    truncate -s 32M data.img
    printf %s ${pin} | cryptsetup luksFormat -q --pbkdf pbkdf2 --key-file=- data.img

    boot() {
      timeout 180 qemu-kvm -m 2048 -nographic -no-reboot \
        -kernel ${build.toplevel}/kernel -initrd ${build.verityInitrd} \
        -append "console=ttyS0 root=/dev/vda rootfstype=ext4 ro panic=-1 systemd.journald.forward_to_console=1 padkeys=$1" \
        -drive file=${build.slotImage},format=raw,if=virtio,readonly=on \
        -drive file=data.img,format=raw,if=virtio
    }

    # A wrong PIN, then the right one
    boot 1111e${pin}e | tee boot.log || true

    grep -q "REPORT data: .*is active" boot.log
    grep -q "REPORT answered: 2" boot.log
    grep -q "REPORT pad-after-switch: 0" boot.log
    grep -q "BRIDGE-STAND-IN-UP" boot.log
    grep -q "REPORT done" boot.log
    if grep -q "POWER-OFF-PICTURE" boot.log; then exit 1; fi
    grep -q "UNLOCKED-PICTURE" boot.log

    # Three wrong PINs: it powers off, and QEMU ends by itself
    start=$SECONDS
    boot 1111e2222e3333e | tee wrong.log || true
    [ $((SECONDS - start)) -lt 120 ]
    [ "$(grep -c 'swtfb-pinpad\[[0-9]*\]: swtfb-pinpad: answered' wrong.log)" = 3 ]
    if grep -q "REPORT" wrong.log; then exit 1; fi
    grep -q "POWER-OFF-PICTURE" wrong.log
    if grep -q "UNLOCKED-PICTURE" wrong.log; then exit 1; fi

    # Nobody types: it powers off after the timeout
    start=$SECONDS
    boot b | tee idle.log || true
    if grep -q "answered" idle.log; then exit 1; fi
    if grep -q "REPORT" idle.log; then exit 1; fi
    grep -q "POWER-OFF-PICTURE" idle.log
    if grep -q "UNLOCKED-PICTURE" idle.log; then exit 1; fi
    [ $((SECONDS - start)) -ge 40 ]
    [ $((SECONDS - start)) -lt 120 ]

    mkdir -p $out
    cp boot.log wrong.log idle.log $out/
  ''
