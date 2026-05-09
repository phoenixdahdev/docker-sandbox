SHELL       := /usr/bin/env bash
.SHELLFLAGS := -eu -o pipefail -c

ROOT        := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
PLATFORM    := $(ROOT)/platform
APP_DIR     := $(ROOT)/app
NGINX_DIR   := $(ROOT)/nginx
LOG_DIR     := $(ROOT)/logs
ENV_DIR     := $(ROOT)/envs

PIDS_DIR    := $(ROOT)/.pids
API_PID     := $(PIDS_DIR)/api.pid
DAEMON_PID  := $(PIDS_DIR)/daemon.pid
MONITOR_PID := $(PIDS_DIR)/monitor.pid

VENV        := $(ROOT)/.venv
PY          := $(VENV)/bin/python
PIP         := $(VENV)/bin/pip
UVICORN     := $(VENV)/bin/uvicorn

# Load .env if present.
-include $(ROOT)/.env
export

NGINX_PORT      ?= 80
API_PORT        ?= 8000
DEFAULT_TTL     ?= 1800
APP_IMAGE       ?= sandbox-app:latest
INGRESS_NETWORK ?= sandbox-ingress
NGINX_CONTAINER ?= sandbox-nginx

.PHONY: help up down create destroy logs health simulate clean status \
        build-app nginx-up nginx-down api-up daemon-up monitor-up \
        api-down daemon-down monitor-down install-deps venv

help:
	@echo "Targets:"
	@echo "  make install-deps          install python deps (creates .venv)"
	@echo "  make build-app             build the demo FastAPI image"
	@echo "  make up                    install-deps + build-app + nginx + daemon + monitor + api"
	@echo "  make down                  destroy all envs, stop nginx + daemon + monitor + api"
	@echo "  make create                prompt for name + TTL, create an env"
	@echo "  make destroy ENV=env-xxxx  destroy a specific env"
	@echo "  make logs ENV=env-xxxx     tail an env's app log"
	@echo "  make health                show all env health statuses"
	@echo "  make simulate ENV=… MODE=… run an outage simulation"
	@echo "  make status                show platform status"
	@echo "  make clean                 wipe state, logs, archives, conf.d"

$(PIDS_DIR):
	@mkdir -p $(PIDS_DIR)

venv:
	@if [ ! -d "$(VENV)" ]; then \
	    python3 -m venv $(VENV); \
	    echo "created $(VENV)"; \
	fi

install-deps: venv
	@$(PIP) install --quiet --upgrade pip
	@$(PIP) install --quiet -r $(PLATFORM)/requirements.txt
	@echo "deps installed in $(VENV)"

build-app:
	@docker build -t $(APP_IMAGE) $(APP_DIR)
	@echo "built $(APP_IMAGE)"

nginx-up:
	@if ! docker network inspect $(INGRESS_NETWORK) >/dev/null 2>&1; then \
	    docker network create $(INGRESS_NETWORK) >/dev/null; \
	    echo "created network $(INGRESS_NETWORK)"; \
	fi
	@docker compose -f $(ROOT)/docker-compose.nginx.yml up -d
	@echo "nginx listening on :$(NGINX_PORT)"

nginx-down:
	@docker compose -f $(ROOT)/docker-compose.nginx.yml down 2>/dev/null || true
	@echo "nginx stopped"

api-up: $(PIDS_DIR) install-deps
	@if [ -f $(API_PID) ] && kill -0 $$(cat $(API_PID)) 2>/dev/null; then \
	    echo "api already running pid=$$(cat $(API_PID))"; \
	else \
	    mkdir -p $(LOG_DIR); \
	    nohup $(UVICORN) api:app --app-dir $(PLATFORM) \
	        --host 0.0.0.0 --port $(API_PORT) \
	        >> $(LOG_DIR)/api.log 2>&1 & echo $$! > $(API_PID); \
	    sleep 0.3; \
	    echo "api up pid=$$(cat $(API_PID)) port=$(API_PORT)"; \
	fi

api-down:
	@if [ -f $(API_PID) ]; then \
	    pid=$$(cat $(API_PID)); \
	    if kill -0 $$pid 2>/dev/null; then kill $$pid 2>/dev/null || true; fi; \
	    rm -f $(API_PID); \
	    echo "api stopped"; \
	fi

daemon-up: $(PIDS_DIR)
	@if [ -f $(DAEMON_PID) ] && kill -0 $$(cat $(DAEMON_PID)) 2>/dev/null; then \
	    echo "daemon already running pid=$$(cat $(DAEMON_PID))"; \
	else \
	    mkdir -p $(LOG_DIR); \
	    nohup $(PLATFORM)/cleanup_daemon.sh >> $(LOG_DIR)/cleanup.log 2>&1 & echo $$! > $(DAEMON_PID); \
	    sleep 0.2; \
	    echo "daemon up pid=$$(cat $(DAEMON_PID))"; \
	fi

daemon-down:
	@if [ -f $(DAEMON_PID) ]; then \
	    pid=$$(cat $(DAEMON_PID)); \
	    if kill -0 $$pid 2>/dev/null; then kill $$pid 2>/dev/null || true; fi; \
	    rm -f $(DAEMON_PID); \
	    echo "daemon stopped"; \
	fi

monitor-up: $(PIDS_DIR) install-deps
	@if [ -f $(MONITOR_PID) ] && kill -0 $$(cat $(MONITOR_PID)) 2>/dev/null; then \
	    echo "monitor already running pid=$$(cat $(MONITOR_PID))"; \
	else \
	    mkdir -p $(LOG_DIR); \
	    nohup $(PY) $(ROOT)/monitor/poller.py >> $(LOG_DIR)/monitor.log 2>&1 & echo $$! > $(MONITOR_PID); \
	    sleep 0.2; \
	    echo "monitor up pid=$$(cat $(MONITOR_PID))"; \
	fi

monitor-down:
	@if [ -f $(MONITOR_PID) ]; then \
	    pid=$$(cat $(MONITOR_PID)); \
	    if kill -0 $$pid 2>/dev/null; then kill $$pid 2>/dev/null || true; fi; \
	    rm -f $(MONITOR_PID); \
	    echo "monitor stopped"; \
	fi

up: build-app nginx-up daemon-up monitor-up api-up
	@echo ""
	@echo "platform up:"
	@echo "  nginx       -> http://localhost:$(NGINX_PORT)/"
	@echo "  control api -> http://localhost:$(API_PORT)/docs"
	@echo "  create one  -> make create"

down:
	@echo "destroying all envs..."
	@if [ -d $(ENV_DIR) ]; then \
	    for f in $(ENV_DIR)/env-*.json; do \
	        [ -f "$$f" ] || continue; \
	        id=$$(basename $$f .json); \
	        $(PLATFORM)/destroy_env.sh $$id || true; \
	    done; \
	fi
	@$(MAKE) -s api-down
	@$(MAKE) -s daemon-down
	@$(MAKE) -s monitor-down
	@$(MAKE) -s nginx-down
	@echo "down."

create:
	@read -r -p "Env name: " NAME; \
	read -r -p "TTL seconds [$(DEFAULT_TTL)]: " TTL; \
	$(PLATFORM)/create_env.sh --name "$$NAME" --ttl $${TTL:-$(DEFAULT_TTL)}

destroy:
	@[ -n "$(ENV)" ] || { echo "usage: make destroy ENV=env-xxxxxxxx"; exit 1; }
	@$(PLATFORM)/destroy_env.sh $(ENV)

logs:
	@[ -n "$(ENV)" ] || { echo "usage: make logs ENV=env-xxxxxxxx"; exit 1; }
	@if [ -f $(LOG_DIR)/$(ENV)/app.log ]; then \
	    tail -n 200 -f $(LOG_DIR)/$(ENV)/app.log; \
	else \
	    echo "no app.log for $(ENV)"; exit 1; \
	fi

health:
	@printf "%-22s %-12s %-12s %-8s %s\n" ENV_ID STATUS LAST_CODE FAIL_CT URL
	@printf '%.0s-' {1..80}; echo
	@if [ -d $(ENV_DIR) ]; then \
	    for f in $(ENV_DIR)/env-*.json; do \
	        [ -f "$$f" ] || continue; \
	        python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(f"{d.get(\"id\",\"?\"):<22} {d.get(\"status\",\"?\"):<12} {str(d.get(\"last_health_status\",\"-\")):<12} {str(d.get(\"consecutive_failures\",0)):<8} {d.get(\"url\",\"\")}")' "$$f"; \
	    done; \
	fi

simulate:
	@[ -n "$(ENV)" ]  || { echo "usage: make simulate ENV=env-xxx MODE=crash"; exit 1; }
	@[ -n "$(MODE)" ] || { echo "usage: make simulate ENV=env-xxx MODE=crash"; exit 1; }
	@$(PLATFORM)/simulate_outage.sh --env $(ENV) --mode $(MODE)

status:
	@echo "=== platform processes ==="
	@for p in api:$(API_PID) daemon:$(DAEMON_PID) monitor:$(MONITOR_PID); do \
	    name=$${p%%:*}; pidfile=$${p#*:}; \
	    if [ -f $$pidfile ] && kill -0 $$(cat $$pidfile) 2>/dev/null; then \
	        echo "  $$name: up (pid=$$(cat $$pidfile))"; \
	    else \
	        echo "  $$name: down"; \
	    fi; \
	done
	@echo "=== nginx ==="
	@docker ps --filter name=$(NGINX_CONTAINER) --format '  {{.Names}}: {{.Status}}' 2>/dev/null || echo "  docker not available"
	@echo "=== envs ==="
	@$(MAKE) -s health

clean: down
	@rm -rf $(LOG_DIR)/* $(ENV_DIR)/* $(NGINX_DIR)/conf.d/*.conf $(PIDS_DIR)
	@touch $(NGINX_DIR)/conf.d/.gitkeep
	@echo "cleaned."
