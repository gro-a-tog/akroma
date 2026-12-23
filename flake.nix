{
  description = "Akroma, a Matrix chat client for the Linux desktop";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      zig = pkgs.callPackage ./nix/zig.nix { };
      akroma = pkgs.callPackage ./nix/package.nix { inherit zig; };
    in
    {
      packages.${system} = {
        default = akroma;
        inherit akroma zig;
      };

      checks.${system} = {
        inherit akroma;
        inherit (akroma) tests;
      };

      devShells.${system}.default = pkgs.mkShell {
        inputsFrom = [ akroma.unwrapped ];
        # `zig build lint` lists the source files with git.
        packages = [ pkgs.git ];
      };
    };
}
