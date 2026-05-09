#!/usr/bin/env bash
# Create a sandbox env.
# Usage: create_env.sh --name NAME [--ttl SECONDS]
# On success, prints env_id on the first line, then URL and TTL info.

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

NAME=""
TTL="$DEFAULT_TTL"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --name) NAME="$2"; shift 2;;
        --ttl)  TTL="$2";  shift 2;;
        --help|-h)
            cat <<EOF
Usage: $0 --name NAME [--ttl SECONDS]
EOF
            exit 0;;
        *) die "unknown arg: $1";;
    esac
done

[[ -n "$NAME" ]] || die "missing --name"
[[ "$TTL" =~ ^[0-9]+$ ]] && (( TTL >= 10 )) || die "ttl must be an integer >= 10"
[[ "$NAME" =~ ^[A-Za-z0-9_.-]{1,40}$ ]] || die "name must match [A-Za-z0-9_.-]{1,40}"

require_docker

# Make sure the shared ingress network exists (idempotent).
docker network inspect "$INGRESS_NETWORK" >/dev/null 2>&1 \
    || docker network create "$INGRESS_NETWORK" >/dev/null

# Demo image must be built — we build it lazily here if missing.
if ! docker image inspect "$APP_IMAGE" >/dev/null 2>&1; then
    log INFO "demo image '$APP_IMAGE' missing, building from $SANDBOX_ROOT/app"
    docker build -t "$APP_IMAGE" "$SANDBOX_ROOT/app" >/dev/null
fi

ENV_ID="$(gen_env_id)"
NETWORK="$ENV_ID"
CONTAINER="$(container_name_for "$ENV_ID")"
LOG_DIR="$LOGS_DIR/$ENV_ID"
APP_LOG="$LOG_DIR/app.log"
HEALTH_LOG="$LOG_DIR/health.log"
NGINX_CONF="$(nginx_conf_for "$ENV_ID")"
URL="http://localhost:${NGINX_PORT}/${ENV_ID}/"
CREATED_AT="$(now_epoch)"

mkdir -p "$LOG_DIR"
touch "$APP_LOG" "$HEALTH_LOG"

log INFO "creating $ENV_ID (name=$NAME ttl=${TTL}s)"

# 1. Dedicated network for this env (isolation).
docker network create --label "sandbox.env=$ENV_ID" "$NETWORK" >/dev/null
log INFO "network $NETWORK created"

# 2. App container on dedicated network first.
CONTAINER_ID="$(docker run -d \
    --name "$CONTAINER" \
    --label "sandbox.env=$ENV_ID" \
    --label "sandbox.role=app" \
    --network "$NETWORK" \
    --network-alias "$CONTAINER" \
    -e "ENV_ID=$ENV_ID" \
    -e "ENV_NAME=$NAME" \
    --restart unless-stopped \
    "$APP_IMAGE")"
log INFO "container $CONTAINER ($CONTAINER_ID) running"

# 3. Attach to ingress network so nginx can resolve $CONTAINER:$APP_INTERNAL_PORT.
docker network connect --alias "$CONTAINER" "$INGRESS_NETWORK" "$CONTAINER" >/dev/null
log INFO "attached to $INGRESS_NETWORK"

# 4. Generate nginx fragment atomically and reload.
SAFE_VAR="${ENV_ID//-/_}"
TMP_CONF="$(mktemp "${NGINX_CONF}.XXXXXX")"
cat >"$TMP_CONF" <<NGINXEOF
# auto-generated for ${ENV_ID} — do not edit by hand.
location = /${ENV_ID} {
    return 301 /${ENV_ID}/;
}
location ^~ /${ENV_ID}/ {
    set \$upstream_${SAFE_VAR} ${CONTAINER}:${APP_INTERNAL_PORT};
    rewrite ^/${ENV_ID}/(.*)\$ /\$1 break;
    proxy_pass http://\$upstream_${SAFE_VAR};
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Env-Id ${ENV_ID};
    add_header X-Env-Id ${ENV_ID} always;
    proxy_connect_timeout 5s;
    proxy_read_timeout 60s;
}
NGINXEOF
mv "$TMP_CONF" "$NGINX_CONF"

if ! nginx_reload; then
    log ERROR "nginx reload failed — rolling back"
    rm -f "$NGINX_CONF"
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    docker network rm "$NETWORK" >/dev/null 2>&1 || true
    die "create_env failed (nginx)"
fi

# 5. Spin up log shipper. nohup + disown so it survives the parent script.
nohup docker logs -f "$CONTAINER" >>"$APP_LOG" 2>&1 &
LOG_PID=$!
disown "$LOG_PID" 2>/dev/null || true
log INFO "log shipper pid=$LOG_PID -> $APP_LOG"

# 6. Atomic state write.
state_merge "$(state_file "$ENV_ID")" <<EOF
{
  "id": "$ENV_ID",
  "name": "$NAME",
  "created_at": $CREATED_AT,
  "ttl_seconds": $TTL,
  "status": "running",
  "container_id": "$CONTAINER_ID",
  "container_name": "$CONTAINER",
  "network": "$NETWORK",
  "log_pid": $LOG_PID,
  "url": "$URL",
  "consecutive_failures": 0,
  "last_health_status": null,
  "last_health_at": null
}
EOF

log INFO "env $ENV_ID ready"
echo "$ENV_ID"
echo "URL: $URL"
echo "TTL: ${TTL}s (expires at epoch $((CREATED_AT + TTL)))"
