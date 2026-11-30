# Development shell for wl-battery only:   nix-shell        (in this folder)
{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  packages = with pkgs; [
    (pkgs.zig_0_16 or pkgs.zig)
    pkg-config
    wayland
    wayland-scanner
    wayland-protocols
    freetype
    libpng
    stdenv.cc
  ];

  # pkg-config metadata from the development outputs of the packages.
  PKG_CONFIG_PATH = pkgs.lib.concatStringsSep ":" [
    (pkgs.lib.makeSearchPathOutput "dev" "lib/pkgconfig" [ pkgs.wayland pkgs.wayland-scanner ])
    (pkgs.lib.makeSearchPathOutput "dev" "share/pkgconfig" [ pkgs.wayland-protocols ])
  ];

  LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [ pkgs.wayland pkgs.freetype pkgs.libpng ];
}
