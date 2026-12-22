# Hybrid Hypervisor's static library (libEngine.a), as built by
# Source/HybridHypervisor/build.sh --library-only, but with nixpkgs' toolchain.
{
  lib,
  swiftPackages,
  apple-sdk_27,
  unixtools,
}:

let
  inherit (swiftPackages) stdenv swift swiftpm;
  minVersion = stdenv.hostPlatform.darwinMinVersion;
  root = ../Source/HybridHypervisor;
in
stdenv.mkDerivation {
  pname = "hybrid-hypervisor-engine";
  version = "0-unstable";

  src = lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions [
      (root + "/Package.swift")
      (root + "/Engine.entitlements")
      (root + "/Monitor")
      (lib.fileset.difference (root + "/Sources") (
        lib.fileset.maybeMissing (root + "/Sources/CEngine/generated")
      ))
    ];
  };

  nativeBuildInputs = [
    swift
    swiftpm
    unixtools.xxd
  ];
  buildInputs = [ apple-sdk_27 ];

  # The monitor is freestanding code that runs inside the VM, and the engine is
  # a JIT whose helpers have hand-written register conventions: build both with
  # the project's own flags only.
  hardeningDisable = [ "all" ];

  # nixpkgs' libraries need a newer macOS than the manifest's 11.0 anyway.
  postPatch = ''
    substituteInPlace Package.swift \
      --replace-fail '.macOS(.v11)' '.macOS("${minVersion}")' \
      --replace-fail 'arm64-apple-macosx11.0' 'arm64-apple-macosx${minVersion}'
  '';

  # Keep in step with Source/HybridHypervisor/build.sh.
  preBuild = ''
    gen=Sources/CEngine/generated
    mkdir -p "$gen" images

    arch=(-march=armv8.5-a+crc)
    clang "''${arch[@]}" -O2 -ffreestanding -fno-builtin -fno-stack-protector \
      -mgeneral-regs-only -fno-unwind-tables -fno-asynchronous-unwind-tables \
      -ffixed-x18 -Wall -Wextra -Wno-unused-function \
      -ISources/CEngine/include -c Monitor/monitor.c -o images/monitor.o
    clang "''${arch[@]}" -c Monitor/vectors.s -o images/vectors.o
    ld -arch arm64 -preload -e _mon_init -no_uuid -pagezero_size 0 \
      -segaddr __TEXT 0xF00000000000 -segaddr __DATA 0xF00000200000 \
      -segaddr __EL0 0xF00000400000 \
      -o images/monitor.macho images/vectors.o images/monitor.o

    {
      echo '#include "monitor_blob.h"'
      echo 'static const unsigned char blob[] = {'
      xxd -i < images/monitor.macho
      echo '};'
      echo 'const unsigned char *engine_monitor_macho_ptr(void) { return blob; }'
      echo 'long engine_monitor_macho_size(void) { return sizeof blob; }'
      for sym in mon_init mon_vectors mon_enter_guest; do
        addr=$(nm images/monitor.macho | awk -v s="_$sym" '$3 == s { print $1 }')
        [[ -n $addr ]] || { echo "monitor lacks $sym" >&2; exit 1; }
        echo "const unsigned long long engine_sym_$sym = 0x$addr;"
      done
    } > "$gen/monitor_blob.c"
  '';

  swiftpmFlags = [
    "--build-system"
    "native"
    "--product"
    "Engine"
  ];

  # The layout QEMU's -Dhvdbt_engine= option expects of an engine package.
  installPhase = ''
    runHook preInstall
    install -Dm644 "$(swiftpmBinPath)/libEngine.a" "$out/.build/release/libEngine.a"
    mkdir -p "$out/Sources/CEngine"
    cp -R Sources/CEngine/include "$out/Sources/CEngine/include"
    install -Dm644 Engine.entitlements "$out/Engine.entitlements"
    runHook postInstall
  '';

  dontStrip = true;

  meta = {
    description = "x86-64 to AArch64 translator running inside a Hypervisor.framework VM";
    license = lib.licenses.mit;
    platforms = [ "aarch64-darwin" ];
  };
}
