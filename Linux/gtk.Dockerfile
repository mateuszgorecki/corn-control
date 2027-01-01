# The Swift build image with GTK 4 and libadwaita, for the `corn-control` window, plus what its headless check needs:
# Xvfb and xdotool for a screen and input, the AT-SPI bus and its Python bindings to drive the window, GTK for Python
# (a drag source for the drag-and-drop check), xclip for the clipboard and ImageMagick for screenshots.
# `CORN_GTK=1` adds the window to the package (see `Package.swift`).
# The base is Linux/swift.Dockerfile's.
# Build: docker build -t corn-control-swift:6.4-gtk -f Linux/gtk.Dockerfile Linux
FROM corn-control-swift:6.4
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      libgtk-4-dev libadwaita-1-dev \
      xvfb xauth xdotool xclip imagemagick dbus-x11 at-spi2-core python3-gi gir1.2-atspi-2.0 gir1.2-gtk-4.0 \
      adwaita-icon-theme fonts-cantarell fonts-dejavu-core >/dev/null \
    && rm -rf /var/lib/apt/lists/*
ENV CORN_GTK=1
