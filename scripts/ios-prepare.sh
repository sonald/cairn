#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in cmake xcodegen; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
bash scripts/ios-libgit2.sh

# Same libssh2 revision and OpenSSL artifact as libssh2-spm 2.0.3.
# Pin both here so generation also works with a populated offline cache.
work="$PWD/iOS/.build"
fetch_archive() {
    local destination="$work/$1"
    if [[ ! -f "$destination" ]]; then
        curl -fL --retry 3 "$2" -o "$destination.part"
        mv "$destination.part" "$destination"
    fi
    echo "$3  $destination" | shasum -a 256 -c -
}
revision=a312b43325e3383c865a87bb1d26cb52e3292641
fetch_archive "libssh2-$revision.tar.gz" "https://codeload.github.com/libssh2/libssh2/tar.gz/$revision" \
    2501e79b036b7fa50ac1f43d0151398049770fc5696d12bc8e4e293e082c545d
fetch_archive libssl-3.6.2.zip https://github.com/Lakr233/openssl-spm/releases/download/storage.3.6.2/libssl.xcframework.zip \
    329249e8b9ce544aeb698f4adce009d963438ff0ce26a06c7ea152764d362b86
fetch_archive openssl-3.6.2-LICENSE.txt https://raw.githubusercontent.com/openssl/openssl/openssl-3.6.2/LICENSE.txt \
    7d5450cb2d142651b8afa315b5f238efc805dad827d91ba367d8516bc9d49e7a
mkdir -p "$work/libssh2"
tar -xzf "$work/libssh2-$revision.tar.gz" --strip-components=1 -C "$work/libssh2"
cp "$work/libssh2/COPYING" "$work/libssh2-LICENSE.txt"
unzip -qo "$work/libssl-3.6.2.zip" 'OpenSSL.Package.xcframework/ios-*' 'OpenSSL.Package.xcframework/Info.plist' -d "$work"
for library in Sources/CTreeSitter*; do
    cp "$library/LICENSE" "$work/$(basename "$library")-LICENSE.txt"
done
xcodegen generate --spec iOS/project.yml
