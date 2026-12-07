#!/bin/sh
# `strata` inside the container: the Terminal, pointed at the server this container runs, with the
# API key it was given. A key or address you set yourself (STRATA_API_KEY, STRATA_URL, --url) wins.
if [ -z "${STRATA_API_KEY:-}" ] && [ -r /data/state/api-key ]; then
  STRATA_API_KEY=$(cat /data/state/api-key)
  export STRATA_API_KEY
fi
STRATA_URL="${STRATA_URL:-http://127.0.0.1:${STRATA_PORT:-${PORT:-8080}}}"
export STRATA_URL
exec /opt/strata/terminal/bin/strata "$@"
