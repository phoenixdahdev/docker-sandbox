#!/usr/bin/env bash
# Shared helpers — sourced by every script in platform/.

set -euo pipefail

LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_ROOT="$(cd -- "$LIB_DIR/.." && pwd)"
export SANDBOX_ROOT

if [[ -f "$SANDBOX_ROOT/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    . "$SANDBOX_ROOT/.env"
    set +a
fi

: "${NGINX_PORT:=80}"
: "${API_PORT:=8000}"
: "${DEFAULT_TTL:=1800}"
: "${APP_INTERNAL_PORT:=8000}"
: "${INGRESS_NETWORK:=sandbox-ingress}"
: "${NGINX_CONTAINER:=sandbox-nginx}"
: "${APP_IMAGE:=sandbox-app:latest}"

ENVS_DIR="$SANDBOX_ROOT/envs"
LOGS_DIR="$SANDBOX_ROOT/logs"
NGINX_CONF_DIR="$SANDBOX_ROOT/nginx/conf.d"
ARCHIVE_DIR="$LOGS_DIR/archived"

mkdir -p "$ENVS_DIR" "$LOGS_DIR" "$NGINX_CONF_DIR" "$ARCHIVE_DIR"

now_ts()    { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
now_epoch() { date -u +"%s"; }

log() { echo "[$(now_ts)] [${1:-INFO}] ${*:2}" >&2; }
die() { log ERROR "$*"; exit 1; }

gen_env_id() {
    local r
    r="$(LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | head -c 10)"
    echo "env-$r"
}

valid_env_id() { [[ "$1" =~ ^env-[a-f0-9]{4,16}$ ]]; }

require_docker() {
    command -v docker >/dev/null 2>&1 || die "docker CLI not found in PATH"
    docker info >/dev/null 2>&1 || die "cannot reach docker daemon (running? user in docker group?)"
}

state_file()         { echo "$ENVS_DIR/$1.json"; }
container_name_for() { echo "$1-app"; }
nginx_conf_for()     { echo "$NGINX_CONF_DIR/$1.conf"; }

# state_get FILE KEY  -> prints value or empty
state_get() {
    [[ -f "$1" ]] || return 1
    python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2],''))" "$1" "$2"
}

# state_merge FILE  (reads JSON patch from stdin, atomically merges into FILE)
state_merge() {
    python3 - "$1" <<'PYEOF'
import json, os, sys, tempfile
target = sys.argv[1]
patch = json.load(sys.stdin)
existing = {}
if os.path.exists(target):
    try:
        existing = json.load(open(target))
    except Exception:
        existing = {}
existing.update(patch)
d = os.path.dirname(target) or "."
fd, tmp = tempfile.mkstemp(prefix=os.path.basename(target) + ".", dir=d)
with os.fdopen(fd, "w") as fh:
    json.dump(existing, fh, indent=2)
    fh.flush()
    os.fsync(fh.fileno())
os.replace(tmp, target)
PYEOF
}

nginx_reload() {
    if ! docker ps --format '{{.Names}}' | grep -qx "$NGINX_CONTAINER"; then
        log WARN "nginx '$NGINX_CONTAINER' not running, skipping reload"
        return 0
    fi
    if ! docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
        log ERROR "nginx -t failed, refusing to reload"
        docker exec "$NGINX_CONTAINER" nginx -t || true
        return 1
    fi
    docker exec "$NGINX_CONTAINER" nginx -s reload
    log INFO "nginx reloaded"
}

# Safer than blind kill: confirm the pid still maps to a `docker logs -f` process.
kill_log_shipper() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 0
    [[ "$pid" -gt 1 ]] || return 0
    if ! kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    if [[ -r "/proc/$pid/cmdline" ]]; then
        # cmdline is NUL-separated; tr to spaces for grep.
        if ! tr '\0' ' ' </proc/"$pid"/cmdline 2>/dev/null | grep -q 'docker.*logs.*-f'; then
            log WARN "pid $pid is not a docker-logs shipper, refusing to kill"
            return 0
        fi
    fi
    kill "$pid" 2>/dev/null || true
    sleep 0.2
    kill -9 "$pid" 2>/dev/null || true
}
