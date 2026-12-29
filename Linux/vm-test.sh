#!/usr/bin/env bash
# Live test of the Linux daemon's DNS filters and firewall on a real systemd system: a live session of a CachyOS ISO
# in QEMU/KVM, with a persistent overlay disk so a reboot keeps what was installed. Builds corn-controld (Debug, for
# the --cooldown test switch) and cornctl with the Swift runtime linked in, serves them to the guest over QEMU's
# user-mode network, and drives the guest through its serial console (Linux/vm-test.py, Linux/vm-guest.sh).
#
#   Linux/vm-test.sh ISO [OUT]        OUT (default: a new temporary folder) gets console.log and the guest's logs
#
# Needs Docker, /dev/kvm and a container image with QEMU, named in CORN_QEMU_IMAGE: Arch-based, with qemu-system-x86,
# edk2-ovmf (OVMF in /usr/share/edk2/x64), e2fsprogs and python. The VM gets 4 GB and 4 CPUs, user-mode networking
# and no published port.
# The guest needs the internet: pacman installs dnscrypt-proxy, nftables, ufw, wireguard-tools, bind and dnsmasq,
# and the resolver reaches its encrypted upstream. Everything that changes DNS or the firewall happens in the guest.
# The container and the overlay disk are removed afterwards.
set -euo pipefail
iso=$(readlink -f "${1:?usage: Linux/vm-test.sh ISO [OUT]}")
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
fi
bin=$(docker run --rm --name "$name-build" --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$top:$top" -w "$top/CornCore" \
  "$swift_image" swift build --scratch-path .build/vm --show-bin-path)
case "$bin" in "$top"/*) ;; *) echo "vm-test: unexpected build folder $bin" >&2; exit 1 ;; esac

# What the guest downloads: the executables, the units and its script.
mkdir -p "$work/payload"
cp "$bin/corn-controld" "$bin/cornctl" "$here/corn-controld.service" "$here/corn-control-dns.service" \
  "$here/vm-guest.sh" "$here/vm-policies.py" "$work/payload/"
# The persistent overlay of the live session (sparse; archiso finds it by its label).
truncate -s 6G "$work/overlay.img"
docker run --rm --name "$name" --device /dev/kvm --cpus 4 --memory 5g \
  -v "$here:/test:ro" -v "$(dirname "$iso"):/iso:ro" -v "$work:/work" -v "$out:/out" "$image" \
  bash -c "mkfs.ext4 -q -L CORNVM /work/overlay.img && python3 /test/vm-test.py '/iso/$(basename "$iso")' /work /out"
