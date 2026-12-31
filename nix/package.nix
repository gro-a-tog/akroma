# Akroma, built from this checkout and the Zig packages that build.zig.zon pins.
{
  lib,
  stdenv,
  runCommand,
  runtimeShell,
  zig,
  patchelf,
  pkg-config,
  fontconfig,
  freetype,
  harfbuzz,
  libxkbcommon,
  pipewire,
  vulkan-headers,
  vulkan-loader,
  wayland,
  wayland-protocols,
  wayland-scanner,
}:
let
  manifest = lib.fileset.unions [
    ../build.zig
    ../build.zig.zon
  ];

  # What `zig build --fetch` puts in zig-pkg/. Nix lets a build use the
  # network only when the hash of its output is known.
  packages =
    runCommand "akroma-zig-packages"
      {
        src = lib.fileset.toSource {
          root = ../.;
          fileset = manifest;
        };
        nativeBuildInputs = [ zig ];
        outputHashMode = "recursive";
        outputHash = (lib.importJSON ./pins.json).packages;
      }
      ''
        cp $src/* .
        export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
        # GitHub at times closes a connection that zig still uses, which stops
        # zig. The next try keeps the packages that it already has.
        tries=1
        until zig build --fetch; do
          (( tries++ < 5 )) || exit 1
        done
        # What zig's hash of a package does not cover, so that every download
        # of the same packages has the same hash for Nix. pin.py does the same.
        chmod -R a-x,a+X zig-pkg
        find zig-pkg -type d -empty -delete
        mv zig-pkg $out
      '';

  # The libraries that the program takes from the system. The Zig packages are
  # compiled in.
  libraries = [
    fontconfig
    freetype
    harfbuzz
    libxkbcommon
    pipewire
    vulkan-loader
    wayland
  ];

  unwrapped = stdenv.mkDerivation {
    pname = "akroma";
    version = "0.0.0";

    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        manifest
        ../share
        ../src
      ];
    };

    nativeBuildInputs = [
      zig
      pkg-config
      wayland-scanner
    ];

    buildInputs = libraries ++ [
      vulkan-headers
      wayland-protocols
    ];

    # The packages are copied, since zig runs a tool that it built for one from
    # inside the package, by a relative path that a link would send astray.
    configurePhase = ''
      runHook preConfigure
      export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
      cp -r --no-preserve=mode ${packages} zig-pkg
      runHook postConfigure
    '';

    # The glibc that the target names is the oldest that launcher.sh can start
    # the program on.
    buildPhase = ''
      runHook preBuild
      zig build --color off -j$NIX_BUILD_CORES -Doptimize=ReleaseFast -Dstrip \
        -Dtarget=x86_64-linux-gnu.2.36 -Dcpu=baseline \
        -Ddynamic-linker=${stdenv.cc.bintools.dynamicLinker}
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 -t $out/bin zig-out/bin/akroma
      cp -r zig-out/share $out/share
      runHook postInstall
    '';

    # Zig has stripped the program.
    dontFixup = true;

    meta = {
      description = "Matrix chat client for the Linux desktop";
      homepage = "https://github.com/gro-a-tog/akroma";
      license = lib.licenses.gpl3Plus;
      mainProgram = "akroma";
      platforms = [ "x86_64-linux" ];
    };
  };

  tests = unwrapped.overrideAttrs {
    pname = "akroma-tests";
    buildPhase = ''
      runHook preBuild
      zig build test --color off --summary line -j$NIX_BUILD_CORES -Dcpu=baseline
      runHook postBuild
    '';
    installPhase = "touch $out";
  };
in
runCommand "akroma-${unwrapped.version}"
  {
    inherit (unwrapped) pname version meta;
    nativeBuildInputs = [ patchelf ];
    passthru = { inherit packages tests unwrapped; };
  }
  ''
    # Nothing may strip the program after patchelf, which breaks it.
    install -Dm755 ${lib.getExe unwrapped} $out/libexec/akroma
    patchelf --set-rpath ${lib.makeLibraryPath libraries} $out/libexec/akroma
    mkdir $out/bin
    substitute ${./launcher.sh} $out/bin/akroma \
      --replace-fail @shell@ ${runtimeShell} --replace-fail @akroma@ $out/libexec/akroma
    chmod +x $out/bin/akroma
    cp -r ${unwrapped}/share $out/share
  ''
