#!/bin/zsh
set -euo pipefail

ROOT="${0:A:h}"
CONFIG="${1:-release}"
OUTPUT="${ROOT}/build/AIClockBridge.app"

swift build --package-path "${ROOT}" -c "${CONFIG}"
BIN_DIR="$(swift build --package-path "${ROOT}" -c "${CONFIG}" --show-bin-path)"

rm -rf "${OUTPUT}"
mkdir -p "${OUTPUT}/Contents/MacOS"
mkdir -p "${OUTPUT}/Contents/Resources"
cp "${ROOT}/Info.plist" "${OUTPUT}/Contents/Info.plist"
cp "${BIN_DIR}/AIClockBridge" "${OUTPUT}/Contents/MacOS/AIClockBridge"
cp "${ROOT}"/Sources/AIClockBridge/Resources/* "${OUTPUT}/Contents/Resources/"
xattr -cr "${OUTPUT}"
codesign --force --deep --sign - "${OUTPUT}"

echo "已生成 ${OUTPUT}"
