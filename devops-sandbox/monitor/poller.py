"""
Health monitor.

Hits each active env's /health endpoint every MONITOR_INTERVAL seconds via
nginx, writes a JSONL record to logs/<env_id>/health.log, and after
DEGRADE_AFTER consecutive failures flips the env's state to 'degraded'.

State file mutations go through atomic writes (tmp + os.replace).
"""

from __future__ import annotations

import json
import os
import socket
import sys
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parent.parent
ENVS_DIR = ROOT / "envs"
LOGS_DIR = ROOT / "logs"

INTERVAL = int(os.environ.get("MONITOR_INTERVAL", "30"))
TIMEOUT = float(os.environ.get("MONITOR_TIMEOUT", "5"))
DEGRADE_AFTER = int(os.environ.get("DEGRADE_AFTER", "3"))
NGINX_PORT = int(os.environ.get("NGINX_PORT", "80"))
NGINX_HOST = os.environ.get("NGINX_HOST", "127.0.0.1")


def now_ts() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def atomic_write_json(path: Path, data: dict) -> None:
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2))
    os.replace(tmp, path)


def merge_state(path: Path, patch: dict) -> None:
    try:
        existing = json.loads(path.read_text())
    except Exception:
        existing = {}
    existing.update(patch)
    atomic_write_json(path, existing)


def list_envs():
    if not ENVS_DIR.exists():
        return
    for f in sorted(ENVS_DIR.glob("env-*.json")):
        try:
            yield f, json.loads(f.read_text())
        except Exception:
            continue


def check_health(env_id: str) -> tuple[int, float, str]:
    url = f"http://{NGINX_HOST}:{NGINX_PORT}/{env_id}/health"
    started = time.monotonic()
    try:
        req = Request(url, headers={"User-Agent": "sandbox-monitor/1.0"})
        with urlopen(req, timeout=TIMEOUT) as resp:
            elapsed = (time.monotonic() - started) * 1000
            resp.read(1024)
            return resp.status, round(elapsed, 1), ""
    except HTTPError as e:
        elapsed = (time.monotonic() - started) * 1000
        return e.code, round(elapsed, 1), f"HTTP {e.code}"
    except (URLError, socket.timeout, OSError) as e:
        elapsed = (time.monotonic() - started) * 1000
        return 0, round(elapsed, 1), str(e)


def tick():
    for state_path, state in list_envs():
        env_id = state.get("id")
        if not env_id:
            continue
        log_dir = LOGS_DIR / env_id
        log_dir.mkdir(parents=True, exist_ok=True)
        health_log = log_dir / "health.log"

        code, latency, err = check_health(env_id)
        ok = 200 <= code < 400
        record = {
            "ts": now_ts(),
            "env_id": env_id,
            "status_code": code,
            "latency_ms": latency,
            "ok": ok,
        }
        if err:
            record["error"] = err
        with health_log.open("a") as fh:
            fh.write(json.dumps(record) + "\n")

        prev_failures = int(state.get("consecutive_failures", 0))
        new_failures = 0 if ok else prev_failures + 1
        new_status = state.get("status", "running")

        if new_failures >= DEGRADE_AFTER:
            if new_status != "degraded":
                print(
                    f"[{now_ts()}] WARN env {env_id} → DEGRADED after "
                    f"{new_failures} consecutive failures",
                    flush=True,
                )
            new_status = "degraded"
        elif ok and state.get("status") == "degraded":
            print(f"[{now_ts()}] INFO env {env_id} recovered", flush=True)
            new_status = "running"

        merge_state(
            state_path,
            {
                "consecutive_failures": new_failures,
                "status": new_status,
                "last_health_status": code,
                "last_health_at": now_ts(),
            },
        )


def main() -> int:
    print(
        f"[{now_ts()}] monitor starting "
        f"(interval={INTERVAL}s, target={NGINX_HOST}:{NGINX_PORT})",
        flush=True,
    )
    while True:
        try:
            tick()
        except Exception as e:
            print(f"[{now_ts()}] ERROR tick: {e}", flush=True)
        time.sleep(INTERVAL)


if __name__ == "__main__":
    sys.exit(main() or 0)
