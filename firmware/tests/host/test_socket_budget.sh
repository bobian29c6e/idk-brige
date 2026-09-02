#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)

grep -q '^CONFIG_LWIP_MAX_SOCKETS=16$' "$ROOT/sdkconfig.defaults"
grep -q '^CONFIG_LWIP_MAX_SOCKETS=16$' "$ROOT/sdkconfig"
grep -q 'config.max_open_sockets = OTAKULINK_HTTP_MAX_OPEN_SOCKETS;' \
  "$ROOT/main/http_api.c"

