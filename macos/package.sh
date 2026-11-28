#!/bin/sh
set -eu
export COPYFILE_DISABLE=1

stage=$(mktemp -d "${TMPDIR:-/tmp}/dtu245-package.XXXXXX")
trap 'rm -rf "$stage"' EXIT

install -d "$stage/bin" "$stage/lib" "$stage/include" "$stage/share/doc/dtu245"
install -m 755 "$1" "$stage/bin/dtu245"
install -m 644 "$2" "$stage/lib/libdtu245.a"
install -m 644 dtu245_api.h "$stage/include/dtu245_api.h"
install -m 644 README.md "$stage/share/doc/dtu245/README.md"
umask 022
cat ../LinuxSDK/License > "$stage/share/doc/dtu245/DekTec-SDK-LICENSE.txt"
sed -n '1,/^$/p' pld.m > "$stage/share/doc/dtu245/DekTec-PLD-NOTICE.txt"
printf '%s\n' 'Bundled firmware from DtuFwStore.c. Copyright (C) 2026 DekTec.' \
    > "$stage/share/doc/dtu245/DekTec-FIRMWARE-NOTICE.txt"

pkgbuild --root "$stage" --install-location /usr/local \
    --identifier local.dtu245.cli --version 0.1.0 "$2"
