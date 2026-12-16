#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
OUT=$(mktemp -d "${TMPDIR:-/tmp}/otakulink-host.XXXXXX")
trap 'rm -rf "$OUT"' EXIT

cc -std=c11 -Wall -Wextra -Werror \
  -I"$ROOT/components/otakulink_core/include" \
  "$ROOT/tests/host/test_core.c" \
  "$ROOT/components/otakulink_core/src/otakulink_core.c" \
  -o "$OUT/test_core"
"$OUT/test_core"

cc -std=c11 -Wall -Wextra -Werror \
  -I"$ROOT/components/otakulink_logs/include" \
  "$ROOT/tests/host/test_logs.c" \
  -o "$OUT/test_logs"
"$OUT/test_logs"

python3 "$ROOT/tests/host/check_io_regressions.py"
python3 "$ROOT/tests/host/check_bridge.py"
python3 "$ROOT/tests/host/check_pet.py"
