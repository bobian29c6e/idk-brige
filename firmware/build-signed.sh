#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
key=${OTA_KEY:-$HOME/.otakulink/release.pem}
openssl rsa -in "$key" -pubout | cmp - release.pub
version=${OTA_VERSION:-1.0.0+1}
[[ "$version" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\+[1-9][0-9]{0,8}$ ]] || { echo "Expected 1.0.0+1"; exit 1; }
out=build-ota
if [[ -n "${OTA_VERSION:-}" ]]; then out="build-ota-$version"; fi
mkdir -p "$out"
printf 'CONFIG_SECURE_BOOT_SIGNING_KEY="%s"\n' "$key" > "$out/key.defaults"
idf.py -B "$out" -D IDF_TARGET=esp32s3 -D "OTA_VERSION=$version" -D SDKCONFIG="$PWD/$out/sdkconfig" -D "SDKCONFIG_DEFAULTS=sdkconfig.defaults;$out/key.defaults" build
bin=$out/otakulink_JC4827W543_v1.bin
espsecure.py verify_signature --version 2 --keyfile release.pub "$bin"
size=$(wc -c < "$bin")
slot=$(awk -F', ' '/^ota_0,/{print $5}' partitions.csv | tr -d ,)
echo "signed $size bytes, free $((slot-size)) bytes"
test $((slot-size)) -ge 65536
python3 tools/check_release.py "$bin" "$version" "$@"
