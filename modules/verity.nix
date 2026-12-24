# Verity store: the system's store as a read-only erofs image, checked block
# by block by dm-verity, with a tmpfs as root.
#
# The vendor U-Boot reads only ext4, and writes the kernel command line
# itself. So a slot stays one ext4 filesystem, and holds three files: the boot
# file U-Boot loads, the store image, and the store's hash tree. The root hash
# cannot go on the command line: it rides in the initrd, as a second cpio
# archive appended to the system's own. That keeps the system closure free of
# its own hash.
#
# Stage 1 mounts the slot that root= names read-only, opens the store image
# against the hash, and mounts it at /nix/image. /nix/store is a bind of the
# store inside it. Nothing writes to a slot after it is flashed, so the whole
# slot can be replaced as one image, and the kernel always matches its store.
#
# ⚠️ On an OEM-Open device nothing checks the FIT, and the FIT holds the hash.
# This keeps the running system from changing itself. It does not stop
# someone who can write the slot.
#
# The module needs no device profile: checks.x86_64-linux.verity boots it in
# QEMU, with QEMU's own -kernel, -initrd and -append standing in for U-Boot.
#
# When it breaks
#   veritysetup status store          is the store verity-backed, and is it intact?
#   findmnt /run/slot /nix/image      the slot that booted, and the store image
#   cat /etc/slot/roothash            (stage 1 only) the hash this initrd expects
#   journalctl -b -u remarkable-verity-store
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}: let
  cfg = config.remarkable.boot.verity;
  inherit (lib) mkOption types;

  toplevel = config.system.build.toplevel;
  closure = pkgs.closureInfo {rootPaths = [toplevel];};

  # The store and the Nix registration of its paths, both under dm-verity.
  # Fixed UUIDs, salt and timestamp: the same system gives the same root hash.
  store = pkgs.runCommand "verity-store" {nativeBuildInputs = [pkgs.gnutar pkgs.erofs-utils pkgs.cryptsetup];} ''
    mkdir -p $out
    cp ${closure}/registration nix-path-registration
    # Nix makes this directory when it starts, and cannot in a read-only store
    mkdir -p nix/store/.links
    tar --create --absolute-names --verbatim-files-from --hard-dereference \
      --transform 'flags=rSh;s|^/nix/store/|nix/store/|' \
      --transform "flags=rSh;s|^$PWD/||" \
      --files-from ${closure}/store-paths "$PWD/nix-path-registration" "$PWD/nix/store/.links" \
      | mkfs.erofs --quiet --force-uid=0 --force-gid=0 -T 0 \
        -U 2b0c4d0e-6a1f-4c57-9d6e-7265766f7265 -zlz4hc --tar=f $out/store.erofs
    veritysetup format --data-block-size=4096 --hash-block-size=4096 \
      --salt=${lib.concatStrings (lib.genList (_: "0") 64)} \
      --uuid=5c1d7e2a-3b4f-4a60-8e7f-766572697479 \
      --root-hash-file=$out/roothash $out/store.erofs $out/store.verity > /dev/null
  '';

  # What stage 1 must know and the system closure cannot hold: the store's
  # root hash, and which system in that store to start.
  slotInfo = pkgs.runCommand "slot-info.cpio" {nativeBuildInputs = [pkgs.cpio];} ''
    mkdir -p root/etc/slot
    cp ${store}/roothash root/etc/slot/roothash
    printf %s ${toplevel} > root/etc/slot/closure
    (cd root && find . -print0 | sort -z | cpio --quiet -o -H newc -R +0:+0 --reproducible --null) > $out
  '';

  # The kernel unpacks every archive in the initrd, one after the other. An
  # archive starts on a 4-byte boundary, and zero bytes between two are skipped.
  initrd = pkgs.runCommand "initrd-verity" {} ''
    cat ${config.system.build.initialRamdisk}/${config.system.boot.loader.initrdFile} > $out
    size=$(stat -c %s $out)
    head -c $(((4 - size % 4) % 4)) /dev/zero >> $out
    cat ${slotInfo} >> $out
  '';

  slotImage = pkgs.callPackage "${toString modulesPath}/../lib/make-ext4-fs.nix" {
    storePaths = [];
    volumeLabel = "slot";
    populateImageCommands =
      ''
        cp ${store}/store.erofs ${store}/store.verity ./files/
      ''
      + lib.concatStrings (lib.mapAttrsToList (path: source: ''
          mkdir -p "./files/$(dirname ${lib.escapeShellArg path})"
          cp ${source} ./files/${lib.escapeShellArg path}
        '')
        cfg.bootFiles);
  };

  # ✋ Leans on root= being a device node, as the vendor U-Boot writes it
  # (/dev/mmcblk0pN). A LABEL= or PARTUUID= form is not resolved here.
  openStore = pkgs.writeScript "remarkable-verity-store" ''
    #!${pkgs.runtimeShell}
    set -eu
    dev=
    for o in $(< /proc/cmdline); do
      case $o in
        root=/dev/*) dev=''${o#root=} ;;
      esac
    done
    [ -n "$dev" ] || { echo "no root=/dev/... on the command line: the slot that booted is not known" >&2; exit 1; }
    ${config.boot.initrd.systemd.package}/bin/udevadm wait --timeout=60 "$dev"
    ${pkgs.coreutils}/bin/mkdir -p /run/slot
    # noload: a read-only mount must not replay a journal onto the slot
    ${pkgs.util-linuxMinimal}/bin/mount -t ext4 -o ro,noload "$dev" /run/slot
    ${pkgs.cryptsetup}/bin/veritysetup open /run/slot/store.erofs store /run/slot/store.verity "$(< /etc/slot/roothash)"
  '';

  # Stands in for the stock finder, which needs init= on the command line
  findClosure = pkgs.writeScript "remarkable-verity-find-closure" ''
    #!${pkgs.runtimeShell}
    set -eu
    ${pkgs.coreutils}/bin/ln -sfn "$(< /etc/slot/closure)" /nixos-closure
    echo 'NEW_INIT=' > /etc/switch-root.conf
  '';
in {
  options.remarkable.boot.verity = {
    enable = lib.mkEnableOption "the store as a dm-verity image inside the slot, with a tmpfs root";

    bootFiles = mkOption {
      type = types.attrsOf types.path;
      default = {};
      example = lib.literalExpression ''{"boot/fitImage.ahab" = config.system.build.fitImage;}'';
      description = ''
        Files the boot loader reads from the slot, by their path in it. They
        sit beside the store image, outside dm-verity.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    system.build = {
      verityStore = store;
      verityInitrd = initrd;
      inherit slotImage;
    };

    fileSystems = {
      "/" = lib.mkForce {
        device = "tmpfs";
        fsType = "tmpfs";
        options = ["mode=0755"];
      };
      "/nix/image" = {
        device = "/dev/mapper/store";
        fsType = "erofs";
        options = ["ro"];
        neededForBoot = true;
      };
      "/nix/store" = {
        device = "/nix/image/nix/store";
        fsType = "none";
        options = ["bind" "ro"];
        neededForBoot = true;
      };
    };

    boot.initrd.systemd = {
      # U-Boot's root= would make the generator mount the slot as root. A unit
      # file of ours takes precedence over a generated one.
      mounts = [
        {
          where = "/sysroot";
          what = "tmpfs";
          type = "tmpfs";
          options = "mode=0755";
          unitConfig.DefaultDependencies = false;
          requiredBy = ["initrd-root-fs.target"];
          before = ["initrd-root-fs.target"];
        }
      ];

      services.remarkable-verity-store = {
        description = "Open the booted slot's store under dm-verity";
        unitConfig.DefaultDependencies = false;
        after = ["systemd-udevd.service" "systemd-modules-load.service"];
        wants = ["systemd-udevd.service"];
        requiredBy = ["sysroot-nix-image.mount"];
        before = ["sysroot-nix-image.mount" "initrd-fs.target"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = openStore;
        };
      };

      # Above the device module's own replacement (mkForce)
      services.initrd-find-nixos-closure.serviceConfig.ExecStart = lib.mkOverride 40 ["" "${findClosure}"];

      # A unit's ExecStart is not scanned for what it runs
      storePaths = [
        openStore
        findClosure
        pkgs.runtimeShell
        "${pkgs.coreutils}/bin/mkdir"
        "${pkgs.coreutils}/bin/ln"
        "${pkgs.util-linuxMinimal}/bin/mount"
        "${pkgs.cryptsetup}/bin/veritysetup"
      ];
    };

    # Nothing builds here: Nix stays for queries. With build users, it would
    # chown the store to their group at every start.
    nix.settings = {
      max-jobs = lib.mkDefault 0;
      build-users-group = lib.mkDefault "";
    };

    # The Nix database is on the tmpfs root, so it is loaded at every boot
    boot.postBootCommands = lib.mkIf config.nix.enable ''
      ${config.nix.package.out}/bin/nix-store --option build-users-group "" --load-db < /nix/image/nix-path-registration
    '';

    # Nothing can be switched to: the store is read-only
    system.switch.enable = false;
  };
}
