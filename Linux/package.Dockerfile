# Packs and checks the pacman package (Linux/build-package.sh): makepkg, namcap, and the package's dependencies, so the
# programs' libraries can be resolved as on an Arch-based system.
# Build: docker build -t corn-control-package -f Linux/package.Dockerfile Linux
FROM archlinux:latest
RUN pacman -Syu --noconfirm --needed fakeroot binutils debugedit namcap \
      gtk4 libadwaita dbus curl libxml2 dnscrypt-proxy nftables iproute2 at-spi2-core hicolor-icon-theme >/dev/null \
    && rm -rf /var/cache/pacman/pkg/*
