
{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  packages = with pkgs; [
    zig
    pkg-config
    wayland
    wayland-scanner
    wayland-protocols
    libkrb5
    freetype
    libpng
    stdenv.cc
  ];

  # pkg-config-Metadaten aus den Entwicklungs-Outputs
  # der benötigten Pakete automatisch bereitstellen.
  PKG_CONFIG_PATH = pkgs.lib.makeSearchPathOutput
    "dev"
    "lib/pkgconfig"
    [
      pkgs.wayland
      pkgs.wayland-scanner
    ]
    + ":"
    + pkgs.lib.makeSearchPathOutput
      "dev"
      "share/pkgconfig"
      [
        pkgs.wayland-protocols
      ];
}
