#!/usr/bin/env bash
# Trigger a fault inside a sandbox env's container.
# Usage: simulate_outage.sh --env <env_id> --mode <crash|pause|network|recover|stress>

set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib.sh"

ENV=""
MODE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --env)  ENV="$2";  shift 2;;
        --mode) MODE="$2"; shift 2;;
        --help|-h)
            cat <<EOF
Usage: $0 --env ENV_ID --mode MODE
Modes: crash | pause | network | recover | stress
EOF
            exit 0;;
        *) die "unknown arg: $1";;
    esac
done

[[ -n "$ENV"  ]] || die "missing --env"
[[ -n "$MODE" ]] || die "missing --mode"
valid_env_id "$ENV" || die "invalid env id: $ENV"

# Refuse to operate on the control plane.
case "$ENV" in
    "$NGINX_CONTAINER"|sandbox-nginx|sandbox-daemon|sandbox-api|nginx)
        die "refused: '$ENV' looks like a control-plane component" ;;
esac

require_docker

CONTAINER="$(container_name_for "$ENV")"

# Defense in depth: confirm the container exists AND has the expected label.
LABEL="$(docker inspect -f '{{ index .Config.Labels "sandbox.env" }}' "$CONTAINER" 2>/dev/null || true)"
[[ -n "$LABEL" ]]      || die "container '$CONTAINER' not found"
[[ "$LABEL" == "$ENV" ]] || die "container label mismatch (got '$LABEL', expected '$ENV')"

case "$MODE" in
    crash)
        log INFO "crash: docker kill $CONTAINER"
        docker kill "$CONTAINER" >/dev/null
        ;;
    pause)
        log INFO "pause: docker pause $CONTAINER"
        docker pause "$CONTAINER" >/dev/null
        ;;
    network)
        log INFO "network: disconnect $CONTAINER from $INGRESS_NETWORK"
        docker network disconnect "$INGRESS_NETWORK" "$CONTAINER" >/dev/null
        ;;
    recover)
        log INFO "recover: $CONTAINER"
        docker unpause "$CONTAINER" >/dev/null 2>&1 || true
        attached="$(docker inspect "$CONTAINER" \
            --format '{{range $n, $_ := .NetworkSettings.Networks}}{{$n}} {{end}}' 2>/dev/null || echo '')"
        if ! grep -qw "$INGRESS_NETWORK" <<<"$attached"; then
            docker network connect --alias "$CONTAINER" "$INGRESS_NETWORK" "$CONTAINER" >/dev/null
            log INFO "reconnected to $INGRESS_NETWORK"
        fi
        status="$(docker inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null || echo '')"
        if [[ "$status" != "running" ]]; then
            docker start "$CONTAINER" >/dev/null
            log INFO "container restarted"
        fi
        STATE="$(state_file "$ENV")"
        if [[ -f "$STATE" ]]; then
            echo '{"status":"running","consecutive_failures":0}' | state_merge "$STATE"
        fi
        ;;
    stress)
        log INFO "stress: stress-ng inside $CONTAINER (best effort)"
        docker exec -d "$CONTAINER" sh -c \
            'command -v stress-ng >/dev/null 2>&1 \
             && stress-ng --cpu 2 --timeout 60s \
             || (echo "stress-ng not installed in this image" >&2; exit 1)' \
            || die "stress exec failed"
        ;;
    *)
        die "unknown mode: $MODE (valid: crash, pause, network, recover, stress)"
        ;;
esac

log INFO "simulate_outage done: env=$ENV mode=$MODE"
