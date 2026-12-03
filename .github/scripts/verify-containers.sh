#!/usr/bin/env bash
set -euo pipefail

archive=${1:?usage: verify-containers.sh ARCHIVE}
archive=$(readlink -f "$archive")
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
engine=${CONTAINER_ENGINE:-podman}

proxy_args=()
for name in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY no_proxy NO_PROXY; do
    [[ -n ${!name:-} ]] && proxy_args+=(--env "$name")
done

run_case() {
    local image=$1 install=$2
    printf '\nVerifying with %s\n' "$image"
    "$engine" run --rm "${proxy_args[@]}" \
        -v "$ROOT:/source:ro" -v "$archive:/artifact/Emacs.tar.zst:ro" \
        "$image" bash -lc "$install; /source/.github/scripts/verify-bundle.sh /artifact/Emacs.tar.zst"
}

# The bundle uses the distribution's own GTK, librsvg, WebKitGTK, D-Bus, and
# image libraries, so the verification images have to provide them.  Runtime
# package names change between releases (libgtk-3-0 became libgtk-3-0t64), the
# development names do not, and installing a development package guarantees its
# runtime library and SONAME are present.
# shortcut: upgrade to per-release runtime package lists when a slim container
# without development packages has to run the bundle.
common_tools='binutils coreutils findutils fontconfig grep sed tar zstd'

# Emacs links libjpeg.so.62.  Debian's libjpeg-dev is the jpeg62-turbo
# development package that provides it; on Ubuntu that development package
# conflicts with libjpeg-dev, which gdk-pixbuf pulls in, so the Ubuntu case
# installs the runtime package.
run_case docker.io/library/debian:bookworm "
  apt-get update >/dev/null
  apt-get install -y --no-install-recommends \
    $common_tools fonts-dejavu-core libasound2-dev libdbus-1-dev libgif-dev \
    libglib2.0-dev libgnutls28-dev libgtk-3-dev libjpeg-dev libncurses-dev \
    libotf-dev libpng-dev librsvg2-dev libsqlite3-dev libwebp-dev \
    libwebkit2gtk-4.1-dev libxkbcommon-dev libxml2-dev \
    shared-mime-info >/dev/null"

run_case docker.io/library/ubuntu:24.04 "
  apt-get update >/dev/null
  apt-get install -y --no-install-recommends \
    $common_tools fonts-dejavu-core libasound2-dev libdbus-1-dev libgif-dev \
    libglib2.0-dev libgnutls28-dev libgtk-3-dev libjpeg62 libncurses-dev \
    libotf-dev libpng-dev librsvg2-dev libsqlite3-dev libwebp-dev \
    libwebkit2gtk-4.1-dev libxkbcommon-dev libxml2-dev \
    shared-mime-info >/dev/null"

run_case registry.fedoraproject.org/fedora:latest "
  dnf install -y --setopt=install_weak_deps=False \
    $common_tools alsa-lib-devel dbus-devel dejavu-sans-fonts giflib-devel \
    gnutls-devel gtk3-devel libjpeg-turbo-devel libotf-devel ncurses-devel \
    libpng-devel librsvg2-devel libwebp-devel sqlite-devel \
    libxkbcommon-devel libxml2-devel shared-mime-info \
    webkit2gtk4.1-devel >/dev/null
  dnf clean all >/dev/null"
