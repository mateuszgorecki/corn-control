#!/usr/bin/env bash
# Builds the pacman package from a commit of this repository, in containers and without root on this machine: the
# programs in the Swift image (Release, Swift's runtime linked in, plain x86-64), then the package with makepkg in an
# Arch image, where it is also checked.
#
#   Linux/build-package.sh [COMMIT] [OUT]    COMMIT: HEAD unless given; uncommitted changes are not in it
#                                            OUT: the folder for the package, the current one unless given
#
# The version is the repository's (MARKETING_VERSION in project.yml): 0.2.6 for the commit tagged v0.2.6, and
# 0.2.6.r12.gabc1234 for one 12 commits after it, which pacman takes as newer than 0.2.6 and older than 0.2.7. A
# version that has no tag yet gives 0.2.7pre.r345.gabc1234 (345 commits in all), older than the coming 0.2.7.
#
# Needs Docker and the internet. The images are built here when they are missing: corn-control-swift:6.4
# (Linux/swift.Dockerfile), on it corn-control-swift:6.4-gtk (Linux/gtk.Dockerfile), and corn-control-package
# (Linux/package.Dockerfile). CORN_GTK_IMAGE and CORN_PACKAGE_IMAGE name others.
#   CORN_PKGREL=2         packs the same version again as a newer package
#   CORN_BUILD_CACHE=DIR  keeps the compiler's files there for the next build
set -euo pipefail
here=$(dirname "$(readlink -f "$0")")
top=$(git -C "$here" rev-parse --show-toplevel)
commit=$(git -C "$top" rev-parse --verify --short=7 "${1:-HEAD}^{commit}")
out=${2:-.}
mkdir -p "$out"
out=$(readlink -f "$out")
swift_image=${CORN_GTK_IMAGE:-corn-control-swift:6.4-gtk}
package_image=${CORN_PACKAGE_IMAGE:-corn-control-package}
name=corn-control-package-$$

version=$(git -C "$top" show "$commit:project.yml" | sed -n 's/^ *MARKETING_VERSION: *"\([0-9.]*\)".*/\1/p')
[ -n "$version" ] || { echo "build-package: no MARKETING_VERSION in project.yml of $commit" >&2; exit 1; }
if git -C "$top" merge-base --is-ancestor "v$version" "$commit" 2>/dev/null; then
  after=$(git -C "$top" rev-list --count "v$version..$commit")
  if [ "$after" != 0 ]; then version=$version.r$after.g$commit; fi
else
  version=${version}pre.r$(git -C "$top" rev-list --count "$commit").g$commit
fi

# need_image IMAGE DOCKERFILE: builds it unless it is there.
need_image() {
  if docker image inspect "$1" >/dev/null 2>&1; then return; fi
  echo "building the image $1"
  docker build -q -t "$1" -f "$here/$2" "$here" >/dev/null
}
if [ -z "${CORN_GTK_IMAGE:-}" ] && ! docker image inspect "$swift_image" >/dev/null 2>&1; then
  need_image corn-control-swift:6.4 swift.Dockerfile
  need_image "$swift_image" gtk.Dockerfile
fi
if [ -z "${CORN_PACKAGE_IMAGE:-}" ]; then need_image "$package_image" package.Dockerfile; fi

work=$(mktemp -d "${TMPDIR:-/tmp}/corn-control-package.XXXXXX")
cleanup() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$work/src" "$work/stage/bin" "$work/pack"
git -C "$top" archive "$commit" CornCore Linux LICENSE | tar -x -C "$work/src"
cache=${CORN_BUILD_CACHE:-$work/build}
mkdir -p "$cache"
cache=$(readlink -f "$cache")
user=(--user "$(id -u):$(id -g)" -e HOME=/tmp)

echo "building corn-control $version-${CORN_PKGREL:-1} from $commit"
docker run --rm --init --name "$name" "${user[@]}" -e CORN_GTK=1 -v "$work/src:/src" -v "$cache:/build" -v "$work/stage/bin:/bin-out" \
  -w /src/CornCore "$swift_image" bash -euo pipefail -c '
    for p in corn-controld cornctl corn-control-agent corn-control; do
      swift build -c release --static-swift-stdlib -Xlinker -z -Xlinker now --scratch-path /build --product "$p" >/tmp/log 2>&1 || { tail -40 /tmp/log; exit 1; }
      cp "$(swift build -c release --scratch-path /build --show-bin-path)/$p" /bin-out/
    done
    python3 /src/Linux/check-baseline.py /bin-out/*'

cp -r "$work/src/Linux" "$work/src/LICENSE" "$work/stage/"
cp "$work/src/Linux/PKGBUILD" "$work/src/Linux/corn-control.install" "$work/pack/"
docker run --rm --init --name "$name" "${user[@]}" -e CORN_VERSION="$version" -e CORN_PKGREL="${CORN_PKGREL:-1}" -e CORN_STAGE=/stage \
  -e SOURCE_DATE_EPOCH="$(git -C "$top" show -s --format=%ct "$commit")" -e PKGEXT=.pkg.tar.zst \
  -e PACKAGER='corn-control <https://github.com/mateuszgorecki/corn-control>' \
  -v "$work/stage:/stage:ro" -v "$work/pack:/pack" -w /pack "$package_image" bash -euo pipefail -c '
    # Each of the four programs holds the same 35 MB of Swift runtime, most of it ICU tables. A window longer than one
    # program packs the repeats once: 30 MB instead of 96. 2^27 is the longest pacman unpacks.
    echo "COMPRESSZST=(zstd -c -19 --long=27 -)" >/tmp/.makepkg.conf
    makepkg --nodeps --noconfirm >/tmp/log 2>&1 || { cat /tmp/log; exit 1; }
    bash /stage/Linux/check-package.sh *.pkg.tar.zst'
package=$(cd "$work/pack" && echo *.pkg.tar.zst)
mv "$work/pack/$package" "$out/"
echo "$out/$package"
