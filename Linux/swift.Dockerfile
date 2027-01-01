# The Swift build image: the toolchain and what the agent links to, D-Bus (libdbus-1).
# Build: docker build -t corn-control-swift:6.4 -f Linux/swift.Dockerfile Linux
FROM swift:6.4
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
      pkg-config libdbus-1-dev libatspi2.0-dev libglib2.0-dev >/dev/null \
    && rm -rf /var/lib/apt/lists/*
