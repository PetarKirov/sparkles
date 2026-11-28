#!/bin/sh
unset WAYLAND_DISPLAY
export GDK_BACKEND=x11
exec "${MINIBROWSER:-/nix/store/mhq9kk703lrphqxjqzphva99f1qa5s0c-webkitgtk-2.54.1+abi=4.1/libexec/webkit2gtk-4.1/MiniBrowser}" "$@"
