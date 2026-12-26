# The bloodhound test VM: a minimal NixOS guest on the pinned nixpkgs, with the default kernel.
# Root is tmpfs. /nix/store is the host store, read-only over 9p (tag nix-store). The per-run job
# share (tag bh-job) is mounted at /run/bh-job. scripts/vm-run mounts the work directory (tag bh-work)
# at its own absolute path from job.sh, so host paths work unchanged. The VM runs job.sh as root,
# records its status in /run/bh-job/exit and powers off. No networking.
#
# Outputs ($out):
#   toplevel       the NixOS system (kernel, initrd, kernel-params and init live under it)
#   qemu           qemu-system-x86_64 (from qemu_kvm) that boots it
#   kernel-config  the kernel's .config (checked by scripts/test.d/vm.sh)
#   clang-bpf      unwrapped clang 21 for `clang -target bpf` on the host
{ nixpkgs, system }:
let
  lib = nixpkgs.lib;
  pkgs = nixpkgs.legacyPackages.${system};
  # Unwrapped LLVM 21 clang: the cc-wrapper adds x86 hardening flags that BPF targets reject.
  llvm = pkgs.llvmPackages_21;

  guest = lib.nixosSystem {
    inherit system;
    modules = [
      (
        { config, pkgs, lib, ... }:
        let
          runner = pkgs.writeShellScript "bh-job-runner" ''
            job=/run/bh-job
            if [ -f "$job/job.sh" ]; then
              ${pkgs.bash}/bin/bash "$job/job.sh" </dev/null
              rc=$?
            else
              echo "bh-job: no job.sh in $job" >&2
              rc=125
            fi
            sync
            echo "$rc" > "$job/exit"
            sync
            ${config.systemd.package}/bin/systemctl --no-block poweroff
          '';
        in
        {
          system.stateVersion = lib.trivial.release;
          networking.hostName = "bh-vm";
          networking.useDHCP = false;
          networking.firewall.enable = false;
          documentation.enable = false;
          nix.enable = false;
          boot.loader.grub.enable = false;
          boot.initrd.kernelModules = [ "9p" "9pnet" "9pnet_virtio" "virtio_pci" ];
          boot.initrd.supportedFilesystems = [ "9p" ];
          boot.supportedFilesystems = [ "9p" ];

          fileSystems = {
            "/" = {
              device = "none";
              fsType = "tmpfs";
              neededForBoot = true;
              options = [ "mode=0755" "size=1G" ];
            };
            "/nix/store" = {
              device = "nix-store";
              fsType = "9p";
              neededForBoot = true;
              options = [ "trans=virtio" "version=9p2000.L" "msize=262144" "cache=loose" "ro" ];
            };
            "/run/bh-job" = {
              device = "bh-job";
              fsType = "9p";
              options = [ "trans=virtio" "version=9p2000.L" "msize=262144" ];
            };
          };

          systemd.services.bh-job = {
            description = "bloodhound VM job: run /run/bh-job/job.sh as root, then power off";
            wantedBy = [ "multi-user.target" ];
            after = [ "local-fs.target" ];
            unitConfig.RequiresMountsFor = "/run/bh-job";
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${runner}";
              TimeoutStartSec = "infinity";
              StandardOutput = "journal+console";
              StandardError = "journal+console";
            };
          };

          environment.systemPackages = [ pkgs.bpftools pkgs.strace ];
        }
      )
    ];
  };
in
pkgs.runCommand "bloodhound-vm" { } ''
  mkdir -p $out
  ln -s ${guest.config.system.build.toplevel} $out/toplevel
  ln -s ${pkgs.qemu_kvm}/bin/qemu-system-x86_64 $out/qemu
  ln -s ${guest.config.boot.kernelPackages.kernel.configfile} $out/kernel-config
  ln -s ${llvm.clang-unwrapped}/bin/clang $out/clang-bpf
''