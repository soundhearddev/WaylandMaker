# Entwicklungs-Shell nur für wl-krb:   nix-shell        (in diesem Ordner)
#
# Zum Bauen braucht wl-krb kein Kerberos mehr (es liest die Tickets über `klist`).
# Zur Laufzeit müssen `klist`, `kinit`, `kdestroy` im PATH sein (Paket krb5), dazu
# `pkill` (procps) für das Menü.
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
    krb5 # nur für `klist`/`kinit` beim Ausprobieren
  ];

  # pkg-config-Metadaten aus den Entwicklungs-Outputs der Pakete.
  PKG_CONFIG_PATH = pkgs.lib.concatStringsSep ":" [
    (pkgs.lib.makeSearchPathOutput "dev" "lib/pkgconfig" [ pkgs.wayland pkgs.wayland-scanner ])
    (pkgs.lib.makeSearchPathOutput "dev" "share/pkgconfig" [ pkgs.wayland-protocols ])
  ];

  LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [ pkgs.wayland pkgs.freetype pkgs.libpng ];
}