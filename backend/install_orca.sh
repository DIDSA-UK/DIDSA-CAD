#!/usr/bin/env bash
# Installs OrcaSlicer (AGPL-3.0, a separate program the backend starts) for app/slicer. Ubuntu 24.04, x86-64 or ARM, as root.
#
#   backend/install_orca.sh                     # everything, into /opt/orca-slicer; then: export ORCA_SLICER_DIR=/opt/orca-slicer
#   backend/install_orca.sh libs                # only the Ubuntu packages Orca loads
#   backend/install_orca.sh image-libs          # the same, then deletes what only a screen needs: for a container image, never your computer
#   backend/install_orca.sh program [FOLDER]    # only the program: download, check, unpack, trim
#
# The Dockerfile runs the two halves in different build stages. The checksums are of the files as downloaded on 22 Dec 2026; the
# project does not publish any.
set -euo pipefail

VERSION=2.4.2
RELEASE="https://github.com/OrcaSlicer/OrcaSlicer/releases/download/v$VERSION"
LICENCE_URL="https://raw.githubusercontent.com/OrcaSlicer/OrcaSlicer/v$VERSION/LICENSE.txt"
LICENCE_SHA256=57c8ff33c9c0cfc3ef00e650a1cc910d7ee479a8bc509f6c9209a7c2a11399d6

apt_install() {
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@" >/dev/null
  rm -rf /var/lib/apt/lists/*
}

install_libs() {
  apt_install libwebkit2gtk-4.1-0 libgtk-3-0t64 libglu1-mesa libegl1 libopengl0 libmspack0t64 libsecret-1-0 \
    libgstreamer-plugins-base1.0-0 libsoup-3.0-0 libsm6 libice6
}

# The packages bring a software 3D driver (LLVM and Mesa, 190 MB), icon themes and texts. Orca links to none of it and opens no window.
drop_screen_files() {
  rm -rf /usr/lib/*-linux-gnu/libLLVM* /usr/lib/*-linux-gnu/libgallium* /usr/lib/*-linux-gnu/dri /usr/lib/llvm-* \
    /usr/share/icons /usr/share/iso-codes /usr/share/xml/iso-codes /usr/share/locale /usr/share/doc /usr/share/man
  apt-get clean
}

install_program() {
  local dir="$1" file sum work
  case "$(uname -m)" in
    x86_64)
      file="OrcaSlicer_Linux_AppImage_Ubuntu2404_V$VERSION.AppImage"
      sum=d12fb8c8eac1aecd2dfb6377acd48f994f8fa439ed5292fa532dd82880f029fd ;;
    aarch64)
      file="OrcaSlicer_Linux_AppImage_Ubuntu2404_aarch64_V$VERSION.AppImage"
      sum=e1a07275a25f176626c55a5df39e91bc4476d8c28ee4a3192ff758e29dd5c3ba ;;
    *) echo "install_orca: no OrcaSlicer build for $(uname -m)" >&2; exit 1 ;;
  esac
  if [ -e "$dir" ] && [ ! -e "$dir/SOURCE.txt" ]; then
    echo "install_orca: $dir exists and is not an earlier install; not touching it" >&2; exit 1
  fi
  command -v curl >/dev/null || apt_install curl ca-certificates
  work="$(mktemp -d)"
  trap 'rm -rf "$work"' RETURN
  curl -fsSL --retry 4 --retry-all-errors -o "$work/orca.AppImage" "$RELEASE/$file"
  echo "$sum  $work/orca.AppImage" | sha256sum -c --quiet
  curl -fsSL --retry 4 --retry-all-errors -o "$work/LICENSE.txt" "$LICENCE_URL"
  echo "$LICENCE_SHA256  $work/LICENSE.txt" | sha256sum -c --quiet
  chmod +x "$work/orca.AppImage"
  (cd "$work" && ./orca.AppImage --appimage-extract >/dev/null)  # needs no FUSE

  # Slicing reads the profiles and a few small tables. Fonts, pictures, web pages, translations and calibration models stay behind.
  local from="$work/squashfs-root" to="$work/orca-slicer"
  mkdir -p "$to/bin" "$to/resources"
  mv "$from/bin/orca-slicer" "$to/bin/"
  mv "$from/resources/info" "$from/resources/printers" "$from/resources/profiles" "$to/resources/"
  find "$to/resources/profiles" -type f ! -name '*.json' -delete
  find "$to/resources/profiles" -type d -empty -delete
  mv "$work/LICENSE.txt" "$to/LICENSE.txt"
  echo "$VERSION" > "$to/VERSION"
  cat > "$to/SOURCE.txt" <<TEXT
OrcaSlicer $VERSION, licensed under the GNU Affero General Public License v3.0 (LICENSE.txt).
Unmodified program from $RELEASE/$file
with the resources that slicing does not use removed.
Source: https://github.com/OrcaSlicer/OrcaSlicer/tree/v$VERSION
TEXT
  rm -rf "$dir"
  mkdir -p "$(dirname "$dir")"
  mv "$to" "$dir"
  chmod -R a+rX "$dir"
}

check() {
  if ldd "$1/bin/orca-slicer" | grep "not found"; then
    echo "install_orca: libraries missing, run '$0 libs'" >&2; exit 1
  fi
  echo "OrcaSlicer $(cat "$1/VERSION") is in $1. Set ORCA_SLICER_DIR=$1 for the backend."
}

DIR="${2:-/opt/orca-slicer}"
case "${1:-all}" in
  libs) install_libs ;;
  image-libs) install_libs; drop_screen_files ;;
  program) install_program "$DIR" ;;
  check) check "$DIR" ;;
  all) install_libs; install_program "$DIR"; check "$DIR" ;;
  *) echo "usage: $0 [all | libs | image-libs | program | check] [FOLDER]" >&2; exit 2 ;;
esac
