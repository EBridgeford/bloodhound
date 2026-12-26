# bloodhound: a low-overhead observer for compiled Rust and Blood programs (perf_event + eBPF),
# written in Blood. Pins the Blood release and LLVM 21 (Blood's clang/lld for linking; llvm-symbolizer,
# llvm-cxxfilt, llvm-readelf and friends as test oracles only: nothing at runtime uses LLVM).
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
          llvm.llvm # test oracles: llvm-symbolizer, llvm-cxxfilt, llvm-readelf, llvm-nm, llvm-objdump, llvm-dwarfdump
          pkgs.just
          pkgs.cargo
          pkgs.rustc
          pkgs.strace
          pkgs.sqlite
          pkgs.jq
          pkgs.qemu_kvm
        ];
        # LLVM tools for test scripts (oracles).
        BLOODHOUND_LLVM_BIN = "${llvm.llvm}/bin";
      };
    };
}
