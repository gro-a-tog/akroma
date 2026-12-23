# The build of Zig master that `pins.json` names, from ziglang.org.
{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  coreutils,
}:
let
  pin = (lib.importJSON ./pins.json).zig;

  minimum = builtins.head (
    builtins.match ".*\n *\\.minimum_zig_version = \"([^\"]+)\".*" (builtins.readFile ../build.zig.zon)
  );

  # Nix orders 0.18.0pre1936 before 0.18.0, as Zig does 0.18.0-dev.1936. What
  # follows the plus is a commit id, which has no order.
  order = version: lib.replaceString "-dev." "pre" (builtins.head (lib.splitString "+" version));
in
lib.throwIf (lib.versionOlder (order pin.version) (order minimum)) ''
  build.zig.zon needs Zig ${minimum} or newer, and nix/pins.json has ${pin.version}.
  Run `python3 nix/pin.py zig` to pin the newest build of Zig master.
'' stdenvNoCC.mkDerivation {
  pname = "zig";
  inherit (pin) version;

  src = fetchurl {
    url = "https://ziglang.org/builds/zig-x86_64-linux-${pin.version}.tar.xz";
    inherit (pin) hash;
  };

  # The build runner is compiled from lib/, so a patch reaches it. The patch
  # - names Nix's glibc and loader for a native target. The compiler looks for
  #   them in /usr/bin/env, which Nix's sandbox lacks, and which names another
  #   glibc outside it.
  # - lets a program for an older glibc link Nix's libraries.
  patches = [ ./build-runner.patch ];
  postPatch = ''
    substituteInPlace lib/std/zig/system.zig \
      --replace-fail /usr/bin/env ${lib.getExe' coreutils "env"}
    substituteInPlace lib/compiler/Maker/Step/Compile.zig \
      --replace-fail @loader@ ${stdenv.cc.bintools.dynamicLinker}
  '';

  dontConfigure = true;
  dontBuild = true;
  # The compiler is one static program, and lib/ is source code.
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin $out/lib
    cp -r lib $out/lib/zig
    install -m755 zig $out/bin/zig
    runHook postInstall
  '';

  meta = {
    description = "General-purpose programming language and toolchain";
    homepage = "https://ziglang.org/";
    license = lib.licenses.mit;
    mainProgram = "zig";
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
