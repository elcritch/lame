#!/bin/sh
# Install the pinned CI compilers for LAME and its integration tests.
set -eu

mkdir -p "${1:?usage: install-ci-nimony.sh directory}"
cd "$1"
nimony_version=0.6.4
nimony_revision=0c75778f9ce800817247844eecde1a576c0ef6e9

case "$(uname -s):$(uname -m)" in
  Linux:x86_64)
    archive=nim-2.4.2-linux_x64.tar.xz
    curl -fsSL --retry 3 -o "$archive" "https://nim-lang.org/download/$archive"
    printf '%s  %s\n' 0ee5b16e81852a956d4fddb4aa44b5958c645c992132fa43be45f489573ee325 \
      "$archive" | sha256sum -c -
    tar -xf "$archive"

    release="$nimony_version-$(printf '%.9s' "$nimony_revision")"
    archive="nimony-$release-linux_amd64.tar.xz"
    curl -fsSL --retry 3 -o "$archive" \
      "https://github.com/nim-lang/nimony-website/releases/download/nightly-$release/$archive"
    printf '%s  %s\n' 8e995b7fadf288c75d298821525a1ce9c6314755b20e65bac6f0e781cf1d74cf \
      "$archive" | sha256sum -c -
    tar -xf "$archive"
    ;;
  FreeBSD:amd64)
    # The Nim 2.4.2 source release contains the C sources for its bootstrap.
    archive=nim-2.4.2.tar.xz
    curl -fsSL --retry 3 -o "$archive" "https://nim-lang.org/download/$archive"
    sha256 -c b28bf4da1fce46dba9d16685c981b3d5e98de8db1b60d66f279b0bd2af2d8211 "$archive"
    tar -xf "$archive"
    (cd nim-2.4.2 && sh build.sh)
    export PATH="$PWD/nim-2.4.2/bin:$PATH"

    git init -q nimony
    git -C nimony fetch --depth 1 https://github.com/nim-lang/nimony.git "$nimony_revision"
    git -C nimony checkout --detach FETCH_HEAD
    git -C nimony submodule update --init --depth 1
    (cd nimony && nim c -r -d:release src/hastur/hastur build all)
    ;;
  *)
    printf '%s\n' 'The CI toolchain installer supports Linux x86_64 and FreeBSD amd64.' >&2
    exit 1
    ;;
esac

nimony/bin/nimony --version
