# Device kernel, built from a COMPLETE config via linuxManualConfig.
# Do NOT regenerate a device's config from a fragment: olddefconfig on a
# fragment silently drops platform options (on i.MX: CONFIG_ARCH_MXC and with
# it clocks, pinctrl, power domains, eMMC — everything).
#
# The device profile supplies source, config, patches, and toolchain via the
# remarkable.kernel.* options below (see devices/<codename>/kernel.nix).
{
  config,
  pkgs,
  lib,
  ...
}: let
  cfg = config.remarkable.kernel;
  inherit (lib) mkOption types;
  # The package set the kernel is built from: this system's own, or with
  # buildSystem a cross one, whose compiler runs on the build machine.
  kernelPkgs =
    if cfg.buildSystem == null
    then pkgs
    else
      import pkgs.path {
        localSystem = cfg.buildSystem;
        crossSystem = pkgs.stdenv.hostPlatform;
        inherit (pkgs) config overlays;
      };
in {
  options.remarkable.kernel = {
    version = mkOption {
      type = types.str;
      description = "Kernel version string, as the source tree's Makefile reports it.";
    };
    modDirVersion = mkOption {
      type = types.str;
      description = "Full module dir version incl. CONFIG_LOCALVERSION suffix, so /lib/modules lines up.";
    };
    src = mkOption {
      type = types.path;
      description = "Kernel source tree or tarball.";
    };
    configFile = mkOption {
      type = types.path;
      description = "COMPLETE kernel config for that source (never a fragment; see the header of this module).";
    };
    patches = mkOption {
      type = types.listOf types.attrs;
      default = [];
      description = "kernelPatches list ({name, patch}) from the device's hardware layer.";
    };
    buildSystem = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "x86_64-linux";
      description = ''
        Cross-compile the kernel on a machine of this system: the kernel, its
        modules, the modules of boot.extraModulePackages that build with the
        kernel's stdenv, and the relinked image. Unset, the kernel is built as
        the rest of the system is, which on a machine of another architecture
        means under emulation, and takes many times as long.
        Only the kernel: the rest still comes from the binary cache.
      '';
    };
    lockdown = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Run the kernel in lockdown (integrity): root can load only the modules
        this system was built with, and cannot write kernel memory or start
        another kernel. Stage 1 raises it, as the boot loader's command line
        cannot carry lockdown=. To try it first, on a system without this:
          echo integrity | sudo tee /sys/kernel/security/lockdown
        The device's kernel config must have the lockdown LSM, module
        signature checks and room for the certificates.
        ✋ It protects a running system from its own root. Nothing checks
        the boot image itself on these devices.
      '';
    };
    initrdModules = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Exact module set stage 1 loads (replaces NixOS's defaults, which assume storage drivers the device kernel does not build).";
    };
  };

  config = {
    boot.kernelPackages = kernelPkgs.linuxPackagesFor (kernelPkgs.linuxManualConfig {
      inherit (cfg) version src;
      inherit (cfg) modDirVersion;
      configfile = cfg.configFile;
      # linuxManualConfig parses the config via IFD to derive kernel features.
      allowImportFromDerivation = true;
      kernelPatches = cfg.patches;
    });

    # These devices boot a FIT image (see boot-image.nix) with the DTB supplied
    # there; NixOS must not try to build/install DTBs itself.
    hardware.deviceTree.enable = lib.mkDefault false;

    # Storage for the root is built INTO the device kernel; NixOS's default initrd
    # module set pulls in ahci/nvme/etc. the kernel doesn't build, which fails
    # the module-shrink step. Ship exactly what the device profile asks for.
    boot.initrd.includeDefaultModules = false;
    boot.initrd.availableKernelModules = lib.mkForce cfg.initrdModules;
    boot.initrd.kernelModules = lib.mkForce cfg.initrdModules;

    assertions = lib.mkIf cfg.lockdown (map (symbol: {
      assertion = config.boot.kernelPackages.kernel.config.isYes symbol;
      message = "remarkable.kernel.lockdown needs CONFIG_${symbol}=y in the device's kernel config.";
    }) ["SECURITY_LOCKDOWN_LSM" "MODULE_SIG" "SYSTEM_EXTRA_CERTIFICATE"]);

    # The kernel that the boot image carries. Where the config has room for
    # them, it is the same kernel relinked with the certificates of this
    # system's modules, its own and those of boot.extraModulePackages: nixpkgs
    # signs each module with a certificate of its own. With that, a kernel in
    # lockdown loads them, whether stage 1 raised it or root did by hand.
    system.build.kernelImage =
      if config.boot.kernelPackages.kernel.config.isYes "SYSTEM_EXTRA_CERTIFICATE"
      then "${config.boot.kernelPackages.rebuildImage {modulesTree = config.system.modulesTree;}}/${config.system.boot.loader.kernelFile}"
      else "${config.boot.kernelPackages.kernel}/${config.system.boot.loader.kernelFile}";

    # A module that lost its signature on the way into the tree does not load under
    # lockdown, and a touch driver that does not load is a pad nobody can answer.
    # Seen on a device: uncompressed modules, stripped after they were signed.
    system.checks = lib.mkIf cfg.lockdown [
      (pkgs.runCommand "remarkable-modules-signed" {nativeBuildInputs = [pkgs.xz];} ''
        n=0
        while IFS= read -r -d "" m; do
          case $m in
            *.ko) t=$(tail -c 28 "$m" | tr -d '\0') ;;
            *.ko.xz) t=$(xz -dc "$m" | tail -c 28 | tr -d '\0') ;;
            *) echo "$m: a compression this check does not read"; exit 1 ;;
          esac
          [ "$t" = "~Module signature appended~" ] || { echo "$m: not signed"; exit 1; }
          n=$((n + 1))
        done < <(find -L ${config.system.modulesTree}/lib/modules -name '*.ko*' ! -name '*.cer' -print0)
        [ "$n" -gt 0 ] || { echo "no modules in the tree"; exit 1; }
        echo "$n modules, all signed" > $out
      '')
    ];

    # Before any other unit of stage 1: from here on only signed modules load.
    # securityfs is mounted by systemd itself, before it starts a unit.
    boot.initrd.systemd.storePaths = lib.mkIf cfg.lockdown [pkgs.busybox];
    boot.initrd.systemd.services.remarkable-lockdown = lib.mkIf cfg.lockdown {
      description = "Raise the kernel's lockdown to integrity";
      wantedBy = ["sysinit.target"];
      before = ["sysinit.target" "systemd-modules-load.service" "systemd-udevd.service"];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.busybox}/bin/sh -c 'echo integrity > /sys/kernel/security/lockdown'";
      };
    };
  };
}
