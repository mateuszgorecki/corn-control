#!/usr/bin/env bash
# Live test of the Linux daemon's DNS filters and firewall on a real systemd system: a live session of a CachyOS ISO
# in QEMU/KVM, with a persistent overlay disk so a reboot keeps what was installed. Builds corn-controld (Debug, for
# the --cooldown test switch) and cornctl with the Swift runtime linked in, serves them to the guest over QEMU's
# user-mode network, and drives the guest through its serial console (Linux/vm-test.py, Linux/vm-guest.sh).
#
#   Linux/vm-test.sh ISO [OUT]          OUT (default: a new temporary folder) gets console.log and the guest's logs
#   Linux/vm-test.sh --agent ISO [OUT]  the agent's test instead (Linux/vm-agent.sh): Hyprland with software
#                                       rendering, real Zen and Chromium and a local web server; also builds
#                                       corn-control-agent (Release, as users build it) and prints the time from a
#                                       blocked page showing to its going, and the idle agent's CPU and wake-ups;
#                                       with CORN_VM_BEFORE=REV also those of the agent built from REV, for comparison
#
# Needs Docker, /dev/kvm and a container image with QEMU, named in CORN_QEMU_IMAGE: Arch-based, with qemu-system-x86,
# edk2-ovmf (OVMF in /usr/share/edk2/x64), e2fsprogs and python. The VM gets 4 GB and 4 CPUs, user-mode networking
# and no published port.
# The guest needs the internet: pacman installs dnscrypt-proxy, nftables, ufw, wireguard-tools, bind and dnsmasq,
# and the resolver reaches its encrypted upstream. Everything that changes DNS or the firewall happens in the guest.
# The container and the overlay disk are removed afterwards.
set -euo pipefail
mode=dns
if [ "${1:-}" = --agent ]; then mode=agent; shift; fi
iso=$(readlink -f "${1:?usage: Linux/vm-test.sh [--agent] ISO [OUT]}")
if [ "${CORN_VM_NO_BUILD:-}" = 1 ] && [ -n "${CORN_VM_BEFORE:-}" ]; then
  echo "vm-test: CORN_VM_BEFORE builds the agent of that commit each time; drop CORN_VM_NO_BUILD=1 to use it" >&2
  exit 2
fi
[ -f "$iso" ] || { echo "vm-test: no ISO at $iso" >&2; exit 2; }
here=$(dirname "$(readlink -f "$0")")
top=$(git -C "$here" rev-parse --show-toplevel)
image=${CORN_QEMU_IMAGE:?set CORN_QEMU_IMAGE to a container image with QEMU and OVMF (see the top of this script)}
swift_image=${CORN_SWIFT_IMAGE:-swift:6.4}
name=corn-control-vm-$$
out=${2:-$(mktemp -d "${TMPDIR:-/tmp}/corn-control-vm.XXXXXX")}
mkdir -p "$out"
work=$(mktemp -d "${TMPDIR:-/tmp}/corn-control-vm-work.XXXXXX")
cleanup() {
  docker rm -f "$name" "$name-build" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

if [ "${CORN_VM_NO_BUILD:-}" != 1 ]; then
  docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" -w "$top/CornCore" \
    "$swift_image" bash -c 'swift build --scratch-path .build/vm --static-swift-stdlib --product corn-controld &&
                            swift build --scratch-path .build/vm --static-swift-stdlib --product cornctl' | tail -2
  if [ "$mode" = agent ]; then
    docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" -w "$top/CornCore" \
      "$swift_image" swift build -c release --scratch-path .build/vm --static-swift-stdlib --product corn-control-agent | tail -1
    if [ -n "${CORN_VM_BEFORE:-}" ]; then
      mkdir -p "$work/before"
      git -C "$top" archive "$CORN_VM_BEFORE" CornCore | tar -x -C "$work/before"
      docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$work/before:/before" -w /before/CornCore \
        "$swift_image" bash -c 'swift build -c release --static-swift-stdlib --product corn-control-agent | tail -1 &&
                                cp "$(swift build -c release --show-bin-path)/corn-control-agent" /before/corn-control-agent-before'
    fi
  fi
fi
bin=$(docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" -w "$top/CornCore" \
  "$swift_image" swift build --scratch-path .build/vm --show-bin-path)
case "$bin" in "$top"/*) ;; *) echo "vm-test: unexpected build folder $bin" >&2; exit 1 ;; esac
if [ "$mode" = agent ]; then
  # The agent as users build it (Linux/README.md), so its CPU is what they get.
  release=$(docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" -w "$top/CornCore" \
    "$swift_image" swift build -c release --scratch-path .build/vm --show-bin-path)
  case "$release" in "$top"/*) ;; *) echo "vm-test: unexpected build folder $release" >&2; exit 1 ;; esac
fi

# What the guest downloads: the executables, the units and its script.
mkdir -p "$work/payload"
cp "$bin/corn-controld" "$bin/cornctl" "$here/corn-controld.service" "$here/corn-control-dns.service" \
  "$here/vm-guest.sh" "$here/vm-policies.py" "$work/payload/"
if [ "$mode" = agent ]; then
  cp "$release/corn-control-agent" "$here/corn-control-agent.service" "$here/60-corn-control.conf" "$here/vm-agent.sh" "$work/payload/"
  if [ -n "${CORN_VM_BEFORE:-}" ]; then cp "$work/before/corn-control-agent-before" "$work/payload/"; fi
fi
# The persistent overlay of the live session (sparse; archiso finds it by its label). The agent's test installs
# Hyprland and two browsers into it.
truncate -s "$([ "$mode" = agent ] && echo 10G || echo 6G)" "$work/overlay.img"
docker run --rm --name "$name" --device /dev/kvm --cpus 4 --memory 5g \
  -v "$here:/test:ro" -v "$(dirname "$iso"):/iso:ro" -v "$work:/work" -v "$out:/out" "$image" \
  bash -c "mkfs.ext4 -q -L CORNVM /work/overlay.img && python3 /test/vm-test.py '/iso/$(basename "$iso")' /work /out $mode"
