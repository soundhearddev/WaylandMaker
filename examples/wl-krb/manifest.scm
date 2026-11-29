(specifications->manifest
 '("zig"
   "pkg-config"
   "wayland"
   "wayland-protocols"
   "freetype"
   "libpng"
   "libxkbcommon"
   "mit-krb5"   ; only klist/kinit for trying it out, the build needs no Kerberos
   "gcc-toolchain"))
