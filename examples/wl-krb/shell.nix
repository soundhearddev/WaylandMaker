# Development shell for wl-krb only:   nix-shell        (in this folder)
#
# wl-krb needs no Kerberos to build (it reads the tickets through `klist`).
# At run time `klist`, `kinit` and `kdestroy` must be in PATH (package krb5);
# `notify-send` (libnotify) is optional, for the messages after menu actions.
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
    libxkbcommon
    stdenv.cc
    krb5 # only for `klist` / `kinit` when trying it out
  ];

  # pkg-config metadata from the development outputs of the packages.
  PKG_CONFIG_PATH = pkgs.lib.concatStringsSep ":" [
    (pkgs.lib.makeSearchPathOutput "dev" "lib/pkgconfig" [ pkgs.wayland pkgs.wayland-scanner ])
    (pkgs.lib.makeSearchPathOutput "dev" "share/pkgconfig" [ pkgs.wayland-protocols ])
  ];

  LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [ pkgs.wayland pkgs.freetype pkgs.libpng pkgs.libxkbcommon ];
}
