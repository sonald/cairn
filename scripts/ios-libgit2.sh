#!/usr/bin/env bash
# Build the same pinned, offline libgit2 as the desktop distribution.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/iOS/.build/git2"
mkdir -p "$work"
tag=v1.9.6
archive="$work/$tag.tar.gz"
if [[ -n "${CAIRN_LIBGIT2_SRC:-}" ]]; then
    cp "$CAIRN_LIBGIT2_SRC" "$archive"
elif [[ ! -f "$archive" ]]; then
    curl -fL --retry 3 "https://codeload.github.com/libgit2/libgit2/tar.gz/refs/tags/$tag" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
echo "a88a42a4ea9bdab7aa8686eead3bf7d9c6dd74529caca16ab22eaa92433d31d9  $archive" | shasum -a 256 -c -
tar -xzf "$archive" -C "$work"
source_dir="$work/libgit2-${tag#v}"
cp "$source_dir/COPYING" "$work/libgit2-LICENSE.txt"
for sdk in iphonesimulator iphoneos; do
    cmake -S "$source_dir" -B "$work/build-$sdk" \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$work/$sdk" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTS=OFF -DBUILD_CLI=OFF -DBUILD_EXAMPLES=OFF \
        -DUSE_SSH=OFF -DUSE_HTTPS=OFF -DUSE_NTLMCLIENT=OFF -DUSE_GSSAPI=OFF \
        -DUSE_BUNDLED_ZLIB=OFF -DREGEX_BACKEND=builtin
    cmake --build "$work/build-$sdk" --parallel 6
    cmake --install "$work/build-$sdk"
done
