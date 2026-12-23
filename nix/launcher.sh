#!@shell@
# Starts Akroma where the system's graphics driver loads.
#
# On NixOS the driver and Akroma both take their libraries from Nix. The
# driver of another distribution needs that distribution's libraries, and one
# process cannot hold two glibcs. There the system's loader starts the same
# program on the system's libraries, as it starts one that was built there.
if [ -e /etc/NIXOS ] || [ -e /run/opengl-driver ]; then
    exec @akroma@ "$@"
fi
exec /lib64/ld-linux-x86-64.so.2 --inhibit-rpath "" @akroma@ "$@"
