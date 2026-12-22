# Source/vendor/qemu with the Hybrid Hypervisor engine linked in. Same feature
# set as Source/scripts/qemu-build, plus -Dhvdbt_engine.
# The engine is off at runtime unless LC_HVDBT=1 is set.
{
  lib,
  stdenv,
  fetchFromGitLab,
  hybrid-engine,
  swiftPackages,
  apple-sdk_27,
  darwin,
  python3Packages,
  meson,
  ninja,
  pkg-config,
  perl,
  flex,
  bison,
  dtc,
  glib,
  zlib,
  pixman,
  libslirp,
  SDL2,
  libepoxy,
  virglrenderer,
}:

let
  # Meson subprojects that upstream fetches from git at configure time.
  # Revisions are those of Source/vendor/qemu/subprojects/*.wrap.
  subproject =
    repo: rev: hash:
    fetchFromGitLab {
      owner = "qemu-project";
      inherit repo rev hash;
    };
  subprojects = {
    keycodemapdb =
      subproject "keycodemapdb" "f5772a62ec52591ff6870b7e8ef32482371f22c6"
        "sha256-GbZ5mrUYLXMi0IX4IZzles0Oyc095ij2xAsiLNJwfKQ=";
    berkeley-softfloat-3 =
      subproject "berkeley-softfloat-3" "b64af41c3276f97f0e181920400ee056b9c88037"
        "sha256-Yflpx+mjU8mD5biClNpdmon24EHg4aWBZszbOur5VEA=";
    berkeley-testfloat-3 =
      subproject "berkeley-testfloat-3" "e7af9751d9f9fd3b47911f51a5cfd08af256a9ab"
        "sha256-inQAeYlmuiRtZm37xK9ypBltCJ+ycyvIeIYZK8a+RYU=";
  };
in
stdenv.mkDerivation {
  pname = "qemu-hybrid";
  version = lib.trim (builtins.readFile ../Source/vendor/qemu/VERSION);

  # Our QEMU changes include a few files from elsewhere in the repository by
  # relative path, so keep the layout below Source/.
  src = lib.fileset.toSource {
    root = ../Source;
    fileset = lib.fileset.unions [
      ../Source/vendor/qemu
      ../Source/vendor/source/VMsvga2/vminclude/vim_gl_headless.h
      ../Source/vendor/source/VMsvga2/vminclude/vim_passthrough_opengl.h
      ../Source/compat/PVGAIRMetadata.h
      ../Source/compat/PVGHostAIRRepair.m
      ../Source/PassthroughVideo/passthrough-video-hc.h
      ../Source/PassthroughVideo/passthrough-video-host.c
      ../Source/PassthroughVideo/passthrough-video-wire.h
    ];
  };
  sourceRoot = "source/vendor/qemu";

  nativeBuildInputs = [
    pkg-config
    meson
    ninja
    perl
    flex
    bison
    dtc
    darwin.sigtool
    # As in nixpkgs' qemu: the python hook sets $pythonPath, through which
    # mkvenv.py finds these instead of the vendored wheels.
    python3Packages.distlib
    python3Packages.setuptools
    python3Packages.wheel
    python3Packages.python
  ];

  buildInputs = [
    apple-sdk_27
    dtc
    glib
    zlib
    pixman
    libslirp
    SDL2
    libepoxy
    virglrenderer
  ];

  # Would clear registers on every return, in TCG's helpers too.
  hardeningDisable = [ "zerocallusedregs" ];

  # Configure through QEMU's own script, but then run Ninja directly: QEMU's
  # Makefile pipes it through cat and relies on SHELL having pipefail, which
  # stdenv overrides, so a failed build would go unnoticed.
  dontUseMesonConfigure = true;
  postConfigure = "cd build";
  dontAddStaticConfigureFlags = true;
  enableParallelBuilding = true;

  postPatch = ''
    ${lib.concatStrings (
      lib.mapAttrsToList (name: src: ''
        cp -R ${src} subprojects/${name}
        chmod -R u+w subprojects/${name}
        if [[ -d subprojects/packagefiles/${name} ]]; then
          cp -R subprojects/packagefiles/${name}/. subprojects/${name}/
        fi
      '') subprojects
    )}
    # Otherwise tries to create /var/run.
    sed -i "/install_emptydir(get_option('localstatedir') \/ 'run')/d" qga/meson.build

    # Rez and SetFile attach the icon as a resource fork, which the Nix store
    # can't hold.
    sed -i -e '/^Rez /d' -e '/^SetFile /d' scripts/entitlement.sh

    # Only used to locate the Swift back-deployment archives. Naming it directly
    # avoids having Swift's own tools on PATH.
    substituteInPlace meson.build --replace-fail \
      "run_command('xcrun', '--find', 'swiftc', check: true).stdout().strip()" \
      "'${swiftPackages.swift}/bin/swiftc'"

    # libobjc is otherwise linked only by way of other libraries, which ld64
    # (unlike Xcode's ld) fails on: "can't find ordinal for imported symbol".
    substituteInPlace meson.build --replace-fail \
      "'-framework', 'Foundation', '-framework', 'Hypervisor'])" \
      "'-framework', 'Foundation', '-framework', 'Hypervisor', '-lobjc'])"
  '';

  preConfigure = ''
    unset CPP # interferes with dependency calculation
    chmod +x scripts/shaderinclude.py # run by Meson; needs its shebang patched
    patchShebangs .
    # On a case-insensitive volume this shadows libc++'s <version>.
    mv VERSION QEMU_VERSION
    substituteInPlace configure \
      --replace-fail '$source_path/VERSION' '$source_path/QEMU_VERSION'
    substituteInPlace meson.build --replace-fail "'VERSION'" "'QEMU_VERSION'"
  '';

  configureFlags = [
    "--target-list=x86_64-softmmu"
    "-Dhvdbt_engine=${hybrid-engine}"
    "--enable-tcg"
    "--disable-hvf"
    "--disable-lto"
    "--enable-cocoa"
    "--enable-pvg"
    "--enable-slirp"
    "--enable-pixman"
    "--enable-sdl"
    "--enable-opengl"
    "--enable-virglrenderer"
    "--enable-tools"
    "--disable-docs"
    "--disable-guest-agent"
    "--disable-werror"
    "--disable-rust"
    "--disable-download"
    "--disable-strip"
    "--localstatedir=/var"
    "--sysconfdir=/etc"
  ];

  # postFixup strips what it needs to, before signing.
  dontStrip = true;

  # The engine is linked statically; keep the 6 GB Swift toolchain, which it
  # refers to, out of the runtime closure.
  disallowedReferences = [
    hybrid-engine
    swiftPackages.swift
  ];

  # Without CONFIG_HVF QEMU's build doesn't add the entitlement the engine needs
  # to create its VM. Do it last, as any later change voids the signature.
  postFixup = ''
    rm -f $out/share/applications/qemu.desktop
    # The debug map names the engine's objects by store path.
    strip -S $out/bin/qemu-system-x86_64
    codesign --force --sign - \
      --entitlements ${hybrid-engine}/Engine.entitlements \
      $out/bin/qemu-system-x86_64
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/qemu-system-x86_64 --version
    nm $out/bin/qemu-system-x86_64 | grep -i ' t _engine_create$' >/dev/null ||
      { echo 'Hybrid Hypervisor is not linked in' >&2; exit 1; }
    # sigtool can't display entitlements, but they are plain text in the signature.
    grep -aF '<key>com.apple.security.hypervisor</key>' $out/bin/qemu-system-x86_64 >/dev/null ||
      { echo 'missing the hypervisor entitlement' >&2; exit 1; }
    runHook postInstallCheck
  '';

  passthru = { inherit hybrid-engine; };

  meta = {
    description = "QEMU x86_64 system emulator with Hybrid Hypervisor";
    license = lib.licenses.gpl2Plus;
    platforms = [ "aarch64-darwin" ];
    mainProgram = "qemu-system-x86_64";
  };
}
