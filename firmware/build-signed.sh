#!/bin/bash
set -eu
cd "$(dirname "$0")"
key=${OTA_KEY:-$HOME/.otakulink/release.pem}
openssl rsa -in "$key" -pubout | cmp - release.pub
mkdir -p build-ota
printf 'CONFIG_SECURE_BOOT_SIGNING_KEY="%s"\n' "$key" > build-ota/key.defaults
idf.py -B build-ota -D IDF_TARGET=esp32s3 -D SDKCONFIG="$PWD/build-ota/sdkconfig" -D "SDKCONFIG_DEFAULTS=sdkconfig.defaults;build-ota/key.defaults" build
bin=build-ota/otakulink_JC4827W543_v1.bin
espsecure.py verify_signature --version 2 --keyfile release.pub "$bin"
size=$(wc -c < "$bin")
slot=$(awk -F', ' '/^ota_0,/{print $5}' partitions.csv | tr -d ,)
echo "signed $size bytes, free $((slot-size)) bytes"
test $((slot-size)) -ge 65536
