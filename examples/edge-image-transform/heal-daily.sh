#!/bin/sh
# Daily self-heal: query the last 24h of Workers Logs and, if production hit cold code, rebuild
# (verified), run the e2e suite and open a PR. Never deploys. Run from cron or launchd.
set -eu
cd "$(dirname "$0")"
set -a; . ../../.env; set +a
echo "== $(date -u +%FT%TZ)"
exec node heal.mjs --from-cloudflare=24 --pr
