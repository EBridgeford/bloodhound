# Blood toolchain, pinned release v0.0.23 (Linux x86_64 archive).
# The wrapper puts clang and lld on PATH and defaults BLOOD_CC to clang: Blood links with
# `clang -fuse-ld=lld` (GNU ld rejects Blood's TLS objects on NixOS).
{
  lib,
  stdenvNoCC,
  fetchurl,
  makeWrapper,
  llvm,
}:
stdenvNoCC.mkDerivation rec {
  pname = "blood";
  version = "0.0.23";

  src = fetchurl {
    url = "https://github.com/anomalyco/blood/releases/download/v${version}/blood-${version}-linux-x86_64.tar.gz";
    hash = "sha256-Irx7SJZgffwNadq5HbVEFrlDZ7gWRud9EgVPaChm7Jo=";
  };

  nativeBuildInputs = [ makeWrapper ];
  sourceRoot = ".";
  dontStrip = true;
  dontPatchELF = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/blood $out/bin
    cp -a ./. $out/lib/blood/
    makeWrapper $out/lib/blood/blood $out/bin/blood \
      --set-default BLOOD_CC ${llvm.clang}/bin/clang \
      --prefix PATH : ${lib.makeBinPath [ llvm.lld llvm.clang ]}
    runHook postInstall
  '';

  meta = {
    description = "Blood language toolchain (prebuilt release)";
    homepage = "https://github.com/anomalyco/blood";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
