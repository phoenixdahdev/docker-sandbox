# devops-sandbox

A self-service platform that spins up isolated, short-lived Docker environments
on a single Linux VM. Each environment gets its own Docker network, an nginx-routed
URL, a TTL after which it self-destructs, a health monitor, and a chaos toggle for
simulating outages.

Think of it as a tiny in-house Heroku with a chaos-engineering switch.

---

## Architecture

```
                        ┌─────────────────────────────────────┐
                        │ Linux VM (single host)              │
   user / curl /       │                                     │
   browser ───────────►│  Nginx container (sandbox-nginx)    │
                        │  ▲ on `sandbox-ingress` network     │
                        │  │                                  │
                        │  ├──► env-aaa-app  (FastAPI demo)   │
                        │  │     └ on env-aaa + sandbox-ingress
                        │  │                                  │
                        │  └──► env-bbb-app  (FastAPI demo)   │
                        │        └ on env-bbb + sandbox-ingress
                        │                                     │
                        │  Host processes (nohup):            │
                        │   • FastAPI control plane :8000     │
                        │   • cleanup_daemon.sh   (60s loop)  │
                        │   • monitor/poller.py   (30s loop)  │
                        │                                     │
                        │  Filesystem:                        │
                        │   • envs/<id>.json   ← state        │
                        │   • logs/<id>/app.log               │
                        │   • logs/<id>/health.log            │
                        │   • logs/cleanup.log                │
                        │   • nginx/conf.d/<id>.conf          │
                        └─────────────────────────────────────┘
```

### Network model

There are two kinds of Docker networks:

1. **`sandbox-ingress`** — a single shared bridge network. Nginx joins it. Every
   env's app container also joins it. That's how nginx can `proxy_pass` to
   `env-<id>-app:8000` by container name (resolved via Docker's embedded DNS at
   `127.0.0.11`).
2. **`env-<id>`** — a dedicated bridge network created per environment. The app
   container joins this *and* the ingress network. Nothing else from the
   platform joins these per-env networks, so envs are isolated from one another.

Nginx config is *fragmented*: `nginx/nginx.conf` defines a single server on
port 80 that does `include /etc/nginx/conf.d/*.conf`. Each env's
`create_env.sh` writes `nginx/conf.d/<env_id>.conf` with a `location ^~
/<env_id>/` block, then runs `docker exec sandbox-nginx nginx -t && nginx -s
reload`. Destroy removes the file and reloads again.

Because the upstream is referenced through an nginx variable
(`set $upstream_… <name>:8000`), nginx resolves it at *request* time. So a
container disappearing doesn't break the reload — it just returns 502 until
the env is cleaned up.

---

## Prerequisites

On the host:

- Linux (tested target: Ubuntu 22.04+)
- Docker Engine 24+ with the `docker compose` plugin
- Python 3.10+ (for the control API and the health monitor)
- `make`, `bash`, `curl`
- The user running `make` must be in the `docker` group (or use `sudo make ...`)

```bash
sudo apt-get install -y docker.io docker-compose-plugin python3 python3-venv make
sudo usermod -aG docker "$USER"   # then log out / back in
```

---

## Quick start (5 commands)

```bash
git clone <this-repo>.git devops-sandbox
cd devops-sandbox
cp .env.example .env                  # tweak NGINX_PORT/API_PORT if you want
make up                               # builds image, starts nginx + daemon + monitor + api
curl -X POST http://localhost:8000/envs \
     -H 'content-type: application/json' \
     -d '{"name":"first","ttl_seconds":600}'
```

That's it. The response includes the env id and URL. Hit it directly:

```bash
curl http://localhost/<env_id>/        # demo app root
curl http://localhost/<env_id>/health  # demo app health
```

The interactive Swagger UI for the control plane is at
`http://localhost:8000/docs`.

---

## Demo walkthrough

```bash
# 1. Bring everything up
make up

# 2. Create a 10-minute env
curl -s -X POST http://localhost:8000/envs \
     -H 'content-type: application/json' \
     -d '{"name":"demo","ttl_seconds":600}' | tee /tmp/env.json

ENV=$(python3 -c "import json; print(json.load(open('/tmp/env.json'))['id'])")

# 3. Confirm the demo app is reachable through nginx
curl http://localhost/$ENV/
curl http://localhost/$ENV/health

# 4. Wait ~30s, then check health log + status table
make health
curl -s http://localhost:8000/envs/$ENV/health | python3 -m json.tool

# 5. Simulate a crash — container is killed
curl -s -X POST http://localhost:8000/envs/$ENV/outage \
     -H 'content-type: application/json' -d '{"mode":"crash"}'

# Within ~90s (3 × 30s health interval) the monitor flips status to "degraded"
make health

# 6. Recover
curl -s -X POST http://localhost:8000/envs/$ENV/outage \
     -H 'content-type: application/json' -d '{"mode":"recover"}'

# 7. Wait for the TTL — cleanup_daemon.sh will destroy it automatically
tail -f logs/cleanup.log
```

Other simulation modes:

| mode      | effect                                                         |
|-----------|----------------------------------------------------------------|
| `crash`   | `docker kill` the app container                                |
| `pause`   | `docker pause` (freeze the process)                            |
| `network` | `docker network disconnect` from `sandbox-ingress`             |
| `recover` | unpause + reconnect + start as needed                          |
| `stress`  | spike CPU with `stress-ng` inside the container (best effort)  |

The simulation script refuses to operate on the nginx container or anything
without a `sandbox.env=...` label.

---

## Control API

Base URL: `http://localhost:8000`

| Method | Path                       | Purpose                                |
|--------|----------------------------|----------------------------------------|
| `GET`  | `/`                        | Service info                           |
| `GET`  | `/healthz`                 | API liveness check                     |
| `POST` | `/envs`                    | Create env. Body: `{name, ttl_seconds?}` |
| `GET`  | `/envs`                    | List active envs + remaining TTL       |
| `GET`  | `/envs/{id}`               | Single env state                       |
| `DELETE` | `/envs/{id}`             | Destroy env                            |
| `GET`  | `/envs/{id}/logs?lines=N`  | Last N lines of app log (default 100)  |
| `GET`  | `/envs/{id}/health?samples=N` | Last N health samples (default 10)  |
| `POST` | `/envs/{id}/outage`        | Trigger outage. Body: `{mode}`         |

Full schema available at `/docs` (Swagger) or `/redoc`.

---

## Make targets

```
make up                      build image, start nginx + daemon + monitor + api
make down                    destroy every env, stop everything
make create                  prompt for name + TTL, create env
make destroy ENV=env-xxx     destroy a specific env
make logs    ENV=env-xxx     tail that env's app.log
make health                  table of all envs and their health
make simulate ENV=env-xxx MODE=crash
make status                  show what's up and what's down
make clean                   wipe envs/, logs/, conf.d/, .pids/
```

Per-component targets exist too: `make build-app`, `make nginx-up`,
`make daemon-up`, `make monitor-up`, `make api-up`, and matching `*-down`.

---

## State files

Each env has a JSON state file at `envs/<id>.json` that looks like:

```json
{
  "id": "env-7a3b1c0d9f",
  "name": "demo",
  "created_at": 1715000000,
  "ttl_seconds": 600,
  "status": "running",
  "container_id": "0a1b...",
  "container_name": "env-7a3b1c0d9f-app",
  "network": "env-7a3b1c0d9f",
  "log_pid": 12345,
  "url": "http://localhost:80/env-7a3b1c0d9f/",
  "consecutive_failures": 0,
  "last_health_status": 200,
  "last_health_at": "2026-05-09T12:34:56Z"
}
```

Every mutation goes through an atomic write (write to temp file in the same
directory, `os.replace`). This prevents the monitor from reading half-written
JSON during a state update.

---

## Logs

| File                              | Source                            |
|-----------------------------------|-----------------------------------|
| `logs/<id>/app.log`               | `docker logs -f` of the app, shipped by a background process whose PID is stored in the state file |
| `logs/<id>/health.log`            | One JSON object per health probe  |
| `logs/cleanup.log`                | Cleanup-daemon activity           |
| `logs/api.log`                    | Control-plane API stdout          |
| `logs/monitor.log`                | Health-monitor stdout             |
| `logs/archived/<id>-<epoch>/`     | Where logs go on `destroy_env.sh` |

The log shipper PID is killed (politely first, then `kill -9`) on destroy.
Before killing we verify `/proc/$pid/cmdline` still references `docker logs`,
so a recycled PID can't get murdered.

---

## Known limitations

- **Single host.** Everything assumes one VM. There's no scheduler,
  no node selection, no horizontal scaling.
- **No auth on the control API.** This is meant for internal/dev use. Put
  it behind your own auth proxy if you expose it.
- **Demo image is fixed.** `POST /envs` always launches the bundled
  `sandbox-app` image. The platform doesn't accept arbitrary images yet.
- **Path-based routing only.** `http://<host>/<env_id>/...`. Subdomain routing
  (`<env_id>.<host>`) would need wildcard DNS the reviewer is unlikely to have.
- **No persistent storage per env.** Containers are stateless; on `recover`
  after a `crash`, the *container* is restarted, but in-memory state is lost
  by design.
- **stress-ng requires the demo image.** It's installed in `app/Dockerfile`,
  but won't work if you swap in a different base image.
- **Process supervision is shallow.** If the cleanup daemon or monitor crash,
  they don't auto-restart. Use systemd in production.
- **No Prometheus/Grafana.** Optional in the brief; skipped for time. The
  health-log JSONL format is ready for Promtail/Loki ingestion if you want it.

---

## Repo layout

```
devops-sandbox/
├── app/                      # demo FastAPI app (containerized)
│   ├── main.py
│   ├── Dockerfile
│   └── requirements.txt
├── platform/                 # control-plane scripts
│   ├── lib.sh                # shared helpers (atomic writes, etc.)
│   ├── create_env.sh
│   ├── destroy_env.sh
│   ├── cleanup_daemon.sh
│   ├── simulate_outage.sh
│   ├── api.py                # FastAPI control plane
│   └── requirements.txt
├── nginx/
│   ├── nginx.conf            # base config; includes conf.d/*.conf
│   └── conf.d/               # auto-generated per-env, gitignored
├── monitor/
│   └── poller.py             # health monitor
├── envs/                     # state files (gitignored)
├── logs/                     # all logs (gitignored)
├── docker-compose.nginx.yml  # nginx container + ingress network
├── .env.example
├── Makefile
└── README.md
```
