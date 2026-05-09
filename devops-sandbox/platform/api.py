"""
Sandbox control API.

Wraps the platform/* bash scripts behind a FastAPI service. Run via:
    uvicorn api:app --app-dir platform --host 0.0.0.0 --port 8000
"""

from __future__ import annotations

import json
import os
import subprocess
import time
from pathlib import Path
from typing import Any, Optional

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

ROOT = Path(__file__).resolve().parent.parent
PLATFORM_DIR = ROOT / "platform"
ENVS_DIR = ROOT / "envs"
LOGS_DIR = ROOT / "logs"

DEFAULT_TTL = int(os.environ.get("DEFAULT_TTL", "1800"))
SCRIPT_TIMEOUT = int(os.environ.get("SCRIPT_TIMEOUT", "120"))

VALID_OUTAGE_MODES = {"crash", "pause", "network", "recover", "stress"}

app = FastAPI(
    title="DevOps Sandbox Control Plane",
    description=(
        "Spin up, monitor, and tear down isolated docker sandboxes. "
        "Each env gets its own docker network and an nginx-routed URL."
    ),
    version="1.0.0",
)


# ---------- request / response models ----------
class CreateEnvRequest(BaseModel):
    name: str = Field(..., min_length=1, max_length=40, pattern=r"^[A-Za-z0-9_.-]+$")
    ttl_seconds: Optional[int] = Field(None, ge=10, le=86400)


class OutageRequest(BaseModel):
    mode: str = Field(..., description=" | ".join(sorted(VALID_OUTAGE_MODES)))


# ---------- helpers ----------
def _read_state(env_id: str) -> dict:
    f = ENVS_DIR / f"{env_id}.json"
    if not f.exists():
        raise HTTPException(404, detail=f"env not found: {env_id}")
    try:
        return json.loads(f.read_text())
    except json.JSONDecodeError:
        raise HTTPException(500, detail="state file is corrupted")


def _list_states() -> list[dict]:
    if not ENVS_DIR.exists():
        return []
    out = []
    for f in sorted(ENVS_DIR.glob("env-*.json")):
        try:
            out.append(json.loads(f.read_text()))
        except Exception:
            continue
    return out


def _run_script(script: str, *args: str) -> dict[str, Any]:
    cmd = [str(PLATFORM_DIR / script), *args]
    try:
        cp = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=SCRIPT_TIMEOUT,
        )
    except subprocess.TimeoutExpired as e:
        raise HTTPException(504, detail=f"{script} timed out after {SCRIPT_TIMEOUT}s") from e
    if cp.returncode != 0:
        raise HTTPException(
            500,
            detail={
                "script": script,
                "exit_code": cp.returncode,
                "stdout": cp.stdout.strip(),
                "stderr": cp.stderr.strip(),
            },
        )
    return {"stdout": cp.stdout, "stderr": cp.stderr}


# ---------- endpoints ----------
@app.get("/")
def index():
    return {
        "service": "devops-sandbox-control-plane",
        "version": "1.0.0",
        "endpoints": [
            "POST   /envs",
            "GET    /envs",
            "GET    /envs/{id}",
            "DELETE /envs/{id}",
            "GET    /envs/{id}/logs",
            "GET    /envs/{id}/health",
            "POST   /envs/{id}/outage",
        ],
        "docs": "/docs",
    }


@app.get("/healthz")
def healthz():
    return {"status": "ok", "ts": int(time.time())}


@app.get("/envs")
def list_envs():
    now = int(time.time())
    items = []
    for s in _list_states():
        ttl_remaining = max(0, s.get("created_at", 0) + s.get("ttl_seconds", 0) - now)
        items.append({**s, "ttl_remaining_seconds": ttl_remaining})
    return {"count": len(items), "envs": items}


@app.post("/envs", status_code=201)
def create_env(req: CreateEnvRequest):
    ttl = req.ttl_seconds or DEFAULT_TTL
    result = _run_script("create_env.sh", "--name", req.name, "--ttl", str(ttl))
    # Convention: first stdout line is the env id.
    lines = [ln for ln in result["stdout"].strip().splitlines() if ln.strip()]
    env_id = lines[0] if lines else ""
    if not env_id.startswith("env-"):
        raise HTTPException(500, detail={"reason": "could not parse env id", **result})
    return _read_state(env_id)


@app.get("/envs/{env_id}")
def get_env(env_id: str):
    return _read_state(env_id)


@app.delete("/envs/{env_id}")
def delete_env(env_id: str):
    _read_state(env_id)  # 404 if missing
    _run_script("destroy_env.sh", env_id)
    return {"status": "destroyed", "id": env_id}


@app.get("/envs/{env_id}/logs")
def env_logs(env_id: str, lines: int = 100):
    _read_state(env_id)
    if lines < 1 or lines > 5000:
        raise HTTPException(400, detail="lines must be between 1 and 5000")
    f = LOGS_DIR / env_id / "app.log"
    if not f.exists():
        return {"id": env_id, "lines": []}
    with f.open() as fh:
        all_lines = fh.readlines()
    return {"id": env_id, "lines": [ln.rstrip() for ln in all_lines[-lines:]]}


@app.get("/envs/{env_id}/health")
def env_health(env_id: str, samples: int = 10):
    _read_state(env_id)
    if samples < 1 or samples > 1000:
        raise HTTPException(400, detail="samples must be between 1 and 1000")
    f = LOGS_DIR / env_id / "health.log"
    out: list[Any] = []
    if f.exists():
        with f.open() as fh:
            recent = [ln.strip() for ln in fh if ln.strip()][-samples:]
        for ln in recent:
            try:
                out.append(json.loads(ln))
            except Exception:
                out.append({"raw": ln})
    return {"id": env_id, "samples": out}


@app.post("/envs/{env_id}/outage")
def env_outage(env_id: str, req: OutageRequest):
    if req.mode not in VALID_OUTAGE_MODES:
        raise HTTPException(400, detail=f"invalid mode: {req.mode}")
    _read_state(env_id)
    _run_script("simulate_outage.sh", "--env", env_id, "--mode", req.mode)
    return {"status": "ok", "id": env_id, "mode": req.mode}
