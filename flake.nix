{
  description = "QEMU with Hybrid Hypervisor, and a dev shell for VirtualIntelMacOnAppleSilicon";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      system = "aarch64-darwin";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      # nixpkgs builds libepoxy without EGL on Darwin, but QEMU's OpenGL support
      # needs epoxy/egl.h. Enable EGL and back it with ANGLE (EGL/GLES on Metal).
      libepoxyEgl = pkgs.libepoxy.overrideAttrs (old: {
        buildInputs = (old.buildInputs or [ ]) ++ [ pkgs.angle ];
        mesonFlags = (builtins.filter (f: f != "-Degl=no") old.mesonFlags) ++ [ "-Degl=yes" ];
        env.NIX_CFLAGS_COMPILE = "-I${pkgs.angle}/include";
        env.NIX_LDFLAGS = "-L${pkgs.angle}/lib";
        postPatch = (old.postPatch or "") + ''
            substituteInPlace src/dispatch_common.h \
              --replace-fail "PLATFORM_HAS_EGL 0 " "PLATFORM_HAS_EGL ENABLE_EGL"
            substituteInPlace src/dispatch_common.c \
              --replace-fail '#define GLES1_LIB "libGLESv1_CM.so"' '#define EGL_LIB "${pkgs.angle}/lib/libEGL.dylib"
            #define GLES1_LIB "${pkgs.angle}/lib/libGLESv1_CM.dylib"' \
              --replace-fail '#define GLES2_LIB "libGLESv2.so"
          #elif defined(__ANDROID__)' '#define GLES2_LIB "${pkgs.angle}/lib/libGLESv2.dylib"
          #elif defined(__ANDROID__)'
        '';
        # Let consumers find ANGLE's EGL/ headers through epoxy.pc.
        postInstall = (old.postInstall or "") + ''
          sed -i "s|^Cflags:|Cflags: -I${pkgs.angle}/include|" $out/lib/pkgconfig/epoxy.pc
        '';
        doCheck = false;
      });

      # nixpkgs' virglrenderer on Darwin has no EGL (it links the EGL-less
      # libepoxy) and no Venus. Rebuild it against libepoxyEgl (ANGLE) with Venus
      # over the Vulkan loader (KosmicKrisp/MoltenVK ICD at runtime).
      virglrendererEgl =
        (pkgs.virglrenderer.override {
          libepoxy = libepoxyEgl;
          vulkanSupport = true;
        }).overrideAttrs
          (old: {
            # macOS/ANGLE/Venus (MoltenVK) patches from startergo/homebrew-virglrenderer,
            # in the order of its formula (see nix/virglrenderer-patches/series).
            # Several of these hunks are malformed in ways GNU patch rejects but
            # Apple's /usr/bin/patch accepts, so apply them with the system patch.
            patches = [ ];
            postPatch =
              (old.postPatch or "")
              + lib.concatMapStrings (p: ''
                /usr/bin/patch -p1 --batch -i ${./nix/virglrenderer-patches + "/${p}"} </dev/null
              '') (
                lib.filter (p: p != "") (
                  lib.splitString "\n" (builtins.readFile ./nix/virglrenderer-patches/series)
                )
              );
            mesonFlags = old.mesonFlags ++ [
              (lib.mesonOption "platforms" "egl")
              (lib.mesonBool "tests" false)
            ];
          });

      # Libraries needed to build vendor/qemu (see Source/scripts/qemu-build).
      qemuLibs = with pkgs; [
        glib
        pcre2
        libffi
        zlib
        pixman
        libepoxyEgl
        virglrendererEgl
        vulkan-loader
        vulkan-headers
        libslirp
        SDL2
        libiconv
        gettext
      ];

      # glib's .pc file on Darwin lists sysprof-capture-4, which nixpkgs only
      # builds on Linux; an empty stub satisfies pkg-config.
      sysprofStub = pkgs.writeTextDir "lib/pkgconfig/sysprof-capture-4.pc" ''
        Name: sysprof-capture-4
        Description: stub
        Version: 49.0
      '';

      hybrid-engine = pkgs.callPackage ./nix/hybrid-engine.nix { };
      qemu = pkgs.callPackage ./nix/qemu.nix {
        inherit hybrid-engine;
        libepoxy = libepoxyEgl;
        virglrenderer = virglrendererEgl;
      };
    in
    {
      packages.${system} = {
        inherit qemu hybrid-engine;
        default = qemu;
      };

      # mkShellNoCC: the build uses Xcode (xcodebuild/swift/clang) from the system,
      # so don't let Nix's cc-wrapper and SDK env vars shadow it.
      devShells.${system}.default = pkgs.mkShellNoCC {
        packages =
          with pkgs;
          [
            python3
            git
            gnumake
            pkg-config
            meson
            ninja
            nixfmt
            pkgconf
          ]
          ++ qemuLibs;

        # Set explicitly because mkShellNoCC has no cc-wrapper to collect these.
        shellHook = ''
          export PKG_CONFIG_PATH="${
            lib.makeSearchPath "lib/pkgconfig" (map lib.getDev (qemuLibs ++ [ sysprofStub ]))
          }:${lib.makeSearchPath "share/pkgconfig" (map lib.getDev qemuLibs)}"
          export PKG_CONFIG_PATH_FOR_TARGET="$PKG_CONFIG_PATH"
          export PKG_CONFIG="$(command -v pkgconf)"
        '';
      };

      formatter.${system} = pkgs.nixfmt;
    };
}
