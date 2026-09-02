#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
OUT="$ROOT/tests/host/test_core"

"$ROOT/tests/host/test_socket_budget.sh"

cc -std=c11 -Wall -Wextra -Werror \
  -I"$ROOT/components/otakulink_core/include" \
  "$ROOT/tests/host/test_core.c" \
  "$ROOT/components/otakulink_core/src/otakulink_core.c" \
  -o "$OUT"
"$OUT"
