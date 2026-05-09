#!/usr/bin/env bash
# Background loop: every CLEANUP_INTERVAL seconds, destroy any expired env.
# Run via nohup. All actions logged to logs/cleanup.log with a UTC timestamp.

set -uo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

DAEMON_LOG="$LOGS_DIR/cleanup.log"
INTERVAL="${CLEANUP_INTERVAL:-60}"

dlog() { echo "[$(now_ts)] [DAEMON] $*" >>"$DAEMON_LOG"; }

dlog "cleanup daemon starting (interval=${INTERVAL}s, pid=$$)"
trap 'dlog "received shutdown signal, exiting"; exit 0' TERM INT

while true; do
    now="$(now_epoch)"
    shopt -s nullglob
    for f in "$ENVS_DIR"/*.json; do
        id="$(basename "$f" .json)"
        valid_env_id "$id" || continue
        created="$(state_get "$f" created_at 2>/dev/null || echo 0)"
        ttl="$(state_get "$f" ttl_seconds 2>/dev/null || echo 0)"
        [[ "$created" =~ ^[0-9]+$ ]] || continue
        [[ "$ttl"     =~ ^[0-9]+$ ]] || continue
        if (( now > created + ttl )); then
            dlog "$id expired (now=$now, expiry=$((created + ttl))) — destroying"
            if "$SCRIPT_DIR/destroy_env.sh" "$id" >>"$DAEMON_LOG" 2>&1; then
                dlog "$id destroyed"
            else
                dlog "$id destroy FAILED (will retry next tick)"
            fi
        fi
    done
    shopt -u nullglob
    sleep "$INTERVAL"
done
