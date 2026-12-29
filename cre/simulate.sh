#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
bun conversion-workflow/tests/server.mjs &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
sleep 1
kill -0 "$server"
cre workflow simulate ./conversion-workflow -T local --non-interactive --trigger-index 0
