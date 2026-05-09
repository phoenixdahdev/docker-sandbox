import os
import socket
import time

from fastapi import FastAPI

START_TIME = time.time()
ENV_ID = os.environ.get("ENV_ID", "unknown")
ENV_NAME = os.environ.get("ENV_NAME", "unknown")

app = FastAPI(title=f"sandbox-app[{ENV_ID}]")


@app.get("/")
def root():
    return {
        "message": "Hello from the sandbox",
        "env_id": ENV_ID,
        "env_name": ENV_NAME,
        "hostname": socket.gethostname(),
        "uptime_seconds": round(time.time() - START_TIME, 2),
    }


@app.get("/health")
def health():
    return {"status": "ok", "env_id": ENV_ID}
