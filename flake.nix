# bloodhound: a low-overhead observer for compiled Rust and Blood programs (perf_event + eBPF),
# written in Blood. Pins the Blood release and the LLVM that matches its IR (21), which also
# provides the BPF backend (llc -march=bpf) that bpfc drives.
{
  description = "bloodhound: passive tracing and profiling for compiled programs, in Blood";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/1a164748c5d5451df848db85587cb879247d700a";
  };

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      llvm = pkgs.llvmPackages_21;
      blood = pkgs.callPackage ./nix/blood.nix { inherit llvm; };
      vm = import ./nix/vm.nix { inherit nixpkgs system; };
    in
    {
      packages.${system} = {
        inherit blood vm;
        default = blood;
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          blood
          llvm.clang
          llvm.lld
          llvm.llvm # llc, opt, llvm-extract, llvm-link, llvm-objdump, llvm-readelf
          pkgs.just
          pkgs.cargo
          pkgs.rustc
          pkgs.strace
          pkgs.sqlite
          pkgs.jq
          pkgs.qemu_kvm
        ];
        # bpfc finds the BPF backend here (llc/opt/llvm-extract from the same LLVM as Blood's clang).
        BLOODHOUND_LLVM_BIN = "${llvm.llvm}/bin";
      };
    };
}
