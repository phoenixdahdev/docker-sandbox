#!/usr/bin/env bash
# Destroy a sandbox env. Idempotent — safe to call on a partially torn-down env.
# Usage: destroy_env.sh <env_id>

set -uo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

ENV_ID="${1:-}"
[[ -n "$ENV_ID" ]] || die "usage: $0 <env_id>"
valid_env_id "$ENV_ID" || die "invalid env id: $ENV_ID"

require_docker

STATE="$(state_file "$ENV_ID")"
NGINX_CONF="$(nginx_conf_for "$ENV_ID")"
LOG_DIR="$LOGS_DIR/$ENV_ID"
ARCHIVE_TARGET="$ARCHIVE_DIR/$ENV_ID-$(now_epoch)"
NETWORK="$ENV_ID"
CONTAINER="$(container_name_for "$ENV_ID")"

log INFO "destroying $ENV_ID"

# 1. Remove nginx fragment first so reload doesn't reference a soon-to-die container.
if [[ -f "$NGINX_CONF" ]]; then
    rm -f "$NGINX_CONF"
    nginx_reload || log WARN "nginx reload failed — continuing teardown"
fi

# 2. Kill the log shipper (carefully — only if it's still a `docker logs -f` process).
if [[ -f "$STATE" ]]; then
    LOG_PID="$(state_get "$STATE" log_pid 2>/dev/null || true)"
    if [[ -n "${LOG_PID:-}" && "$LOG_PID" != "None" ]]; then
        kill_log_shipper "$LOG_PID"
        log INFO "log shipper pid=$LOG_PID handled"
    fi
fi

# 3. Stop and remove every container labeled with this env id.
mapfile -t CIDS < <(docker ps -a --filter "label=sandbox.env=$ENV_ID" --format '{{.ID}}' 2>/dev/null || true)
for cid in "${CIDS[@]}"; do
    docker rm -f "$cid" >/dev/null 2>&1 || true
done
log INFO "removed ${#CIDS[@]} labeled container(s)"

# Belt-and-braces fallback in case the label was missing.
docker rm -f "$CONTAINER" >/dev/null 2>&1 || true

# 4. Disconnect from ingress network (if still attached) and drop the dedicated net.
docker network disconnect -f "$INGRESS_NETWORK" "$CONTAINER" >/dev/null 2>&1 || true
docker network rm "$NETWORK" >/dev/null 2>&1 || true
log INFO "network $NETWORK removed"

# 5. Archive logs.
if [[ -d "$LOG_DIR" ]]; then
    mkdir -p "$ARCHIVE_TARGET"
    if [[ -n "$(ls -A "$LOG_DIR" 2>/dev/null)" ]]; then
        cp -a "$LOG_DIR"/. "$ARCHIVE_TARGET"/ 2>/dev/null || true
    fi
    rm -rf "$LOG_DIR"
    log INFO "logs archived to $ARCHIVE_TARGET"
fi

# 6. Delete state file last, so a partial failure leaves something for the daemon to retry.
rm -f "$STATE"
log INFO "env $ENV_ID destroyed"
