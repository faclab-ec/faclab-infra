#!/usr/bin/env bash
# The whole Faclab ecosystem on this machine, in development mode, for manual testing: this
# repository's services (Kafka, invoicing's PostgreSQL, Garage, Mailpit, Kafka UI), faclab-core in
# Docker with hot reload (db, api, worker), faclab-invoicing on the host (API and worker apart, like
# production) and faclab-web (Vite). The repositories sit next to this one (FACLAB_WORKSPACE).
#
# faclab-core runs with local/core.override.yml (the administrator's second factor, Kafka, email to
# Mailpit) and faclab-invoicing with local/invoicing.env (email to Mailpit, SRI celcer). Nothing
# changes the repositories' .env files. Logs and PIDs in .local/.
#
#   scripts/local.sh up                  # start what isn't running, migrations included
#   scripts/local.sh status              # health of every service and the URLs
#   scripts/local.sh logs <service>      # follow a service's log
#   scripts/local.sh restart <service>   # core-worker doesn't reload by itself
#   scripts/local.sh stop <service>      # stop one service (a failure to test); `up` brings it back
#   scripts/local.sh down                # stop everything (the data stays)
#   scripts/local.sh reset               # empty databases, storage and Kafka (asks to type BORRAR)
#
# Services: core-api, core-worker, core-db, invoicing-api, invoicing-worker, web, kafka, kafka-ui,
# invoicing-db, object-storage, mailpit.
#
# `reset` refuses unless faclab-core's ENVIRONMENT is local. It first saves the last invoice and
# credit note numbers per establishment and emission point (celcer remembers every number it
# authorized: the next ones start after them) and a pg_dump of both databases in
# ~/faclab-respaldos/<date>/ (FACLAB_BACKUP_DIR). Afterwards there is no company, no user and one
# plan (the migrations' `ilimitado`). Without a terminal, FACLAB_RESET_CONFIRM=BORRAR confirms it.
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKSPACE="${FACLAB_WORKSPACE:-$(dirname "$INFRA_DIR")}"
CORE_DIR="$WORKSPACE/faclab-core"
INVOICING_DIR="$WORKSPACE/faclab-invoicing"
WEB_DIR="$WORKSPACE/faclab-web"
STATE_DIR="$INFRA_DIR/.local"
LOG_DIR="$STATE_DIR/logs"
PID_DIR="$STATE_DIR/pids"
# The host processes' TMPDIR: macOS deletes what sits unused for days in its own, and ts-node-dev
# keeps its compiled helper there for the whole run (QA FQA-H-16)
TMP_DIR="$STATE_DIR/tmp"
BACKUP_ROOT="${FACLAB_BACKUP_DIR:-$HOME/faclab-respaldos}"
INFRA_PROJECT="${INFRA_PROJECT:-faclab-infra}"

INFRA_SERVICES=(kafka kafka-topics invoicing-db object-storage mailpit kafka-ui)
# Started on the host, with their PIDs in .local/pids
PROCESSES=(invoicing-api invoicing-worker web)

log() { printf '==> %s\n' "$*"; }
fail() {
  echo "local: $*" >&2
  exit 1
}

infra_compose() {
  docker compose -p "$INFRA_PROJECT" --project-directory "$INFRA_DIR" \
    -f "$INFRA_DIR/docker-compose.yml" "$@"
}

core_compose() {
  docker compose --project-directory "$CORE_DIR" -f "$CORE_DIR/docker-compose.yml" \
    -f "$INFRA_DIR/local/core.override.yml" "$@"
}

# A container's name for a service of the matrix
container_of() {
  case "$1" in
    core-api) echo api ;;
    core-worker) echo worker ;;
    core-db) echo db ;;
    kafka | kafka-ui | invoicing-db | object-storage | mailpit) echo "$1" ;;
    *) return 1 ;;
  esac
}

is_process() {
  local name
  for name in "${PROCESSES[@]}"; do
    [[ "$name" == "$1" ]] && return 0
  done
  return 1
}

port_of() {
  case "$1" in
    invoicing-api) echo 3173 ;;
    invoicing-worker) echo 3174 ;;
    web) echo 5173 ;;
  esac
}

pid_of() {
  local file="$PID_DIR/$1.pid"
  [[ -f "$file" ]] && cat "$file"
}

running() {
  local pid
  pid="$(pid_of "$1")" || return 1
  [[ -n "$pid" ]] && kill -0 "$pid" 2> /dev/null
}

# Who listens on a port (empty when nobody)
listener() {
  local pid
  pid="$(lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2> /dev/null | head -n 1)" || true
  [[ -n "$pid" ]] && ps -p "$pid" -o comm= 2> /dev/null
  return 0
}

wait_until() {
  local what="$1" seconds="$2"
  shift 2
  local deadline=$((SECONDS + seconds))
  until "$@" > /dev/null 2>&1; do
    ((SECONDS < deadline)) || fail "$what isn't ready after ${seconds}s (scripts/local.sh logs ...)"
    sleep 2
  done
}

# A container's health, or its state without a health check; `missing` when there is none
state_of() {
  local state
  state="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$1" 2> /dev/null)" || true
  echo "${state:-missing}"
}

healthy() {
  [[ "$(state_of "$1")" =~ ^(healthy|running)$ ]]
}

http_ok() { curl -fsS --max-time 4 "$1"; }

core_setting() {
  sed -n "s/^$1=\(.*\)$/\1/p" "$CORE_DIR/.env" | tail -n 1
}

# Starts a host process in its own process group (stop kills its children too)
start_process() {
  local name="$1" dir="$2"
  shift 2
  if running "$name"; then
    log "$name already running (pid $(pid_of "$name"))"
    return
  fi
  local port taken
  port="$(port_of "$name")"
  taken="$(listener "$port")"
  [[ -z "$taken" ]] || fail "port $port is taken by '$taken': stop it before starting $name"
  log "Starting $name (log: .local/logs/$name.log)"
  set -m
  (cd "$dir" && export TMPDIR="$TMP_DIR" && exec nohup "$@") > "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  echo $! > "$PID_DIR/$name.pid"
  set +m
}

stop_process() {
  local name="$1" pid
  if ! running "$name"; then
    rm -f "$PID_DIR/$name.pid"
    return
  fi
  pid="$(pid_of "$name")"
  log "Stopping $name"
  kill -TERM -- "-$pid" 2> /dev/null || kill -TERM "$pid" 2> /dev/null || true
  local deadline=$((SECONDS + 15))
  while kill -0 "$pid" 2> /dev/null && ((SECONDS < deadline)); do sleep 1; done
  kill -KILL -- "-$pid" 2> /dev/null || true
  rm -f "$PID_DIR/$name.pid"
}

# faclab-invoicing gets local/invoicing.env on top of its .env and never the SRI simulator's WSDL
# (the inner bash expands $0, the file, itself)
# shellcheck disable=SC2016
start_process_of() {
  case "$1" in
    invoicing-api) start_process invoicing-api "$INVOICING_DIR" \
      env -u SRI_TEST_RECEPTION_WSDL -u SRI_TEST_AUTHORIZATION_WSDL RUN_BACKGROUND=false \
      bash -c 'set -a; source "$0"; set +a; exec npm run dev' "$INFRA_DIR/local/invoicing.env" ;;
    invoicing-worker) start_process invoicing-worker "$INVOICING_DIR" \
      env -u SRI_TEST_RECEPTION_WSDL -u SRI_TEST_AUTHORIZATION_WSDL HTTP_PORT=3174 \
      bash -c 'set -a; source "$0"; set +a; exec npm run dev:worker' "$INFRA_DIR/local/invoicing.env" ;;
    web) start_process web "$WEB_DIR" npm start ;;
  esac
}

check_repositories() {
  local dir
  for dir in "$CORE_DIR" "$INVOICING_DIR" "$WEB_DIR"; do
    [[ -d "$dir" ]] || fail "$dir is missing (FACLAB_WORKSPACE is the folder of the four repositories)"
  done
  [[ -f "$CORE_DIR/.env" ]] || fail "faclab-core has no .env (copy .env.example)"
  [[ -d "$INVOICING_DIR/node_modules" ]] || fail "run npm install in faclab-invoicing"
  [[ -d "$WEB_DIR/node_modules" ]] || fail "run npm install in faclab-web"
  docker info > /dev/null 2>&1 || fail "Docker isn't running"
}

start_infra() {
  log "Infrastructure: ${INFRA_SERVICES[*]}"
  infra_compose up -d "${INFRA_SERVICES[@]}"
  wait_until "invoicing-db" 90 healthy invoicing-db
  wait_until "kafka" 120 healthy kafka
  [[ "$(docker wait kafka-topics)" == 0 ]] || fail "kafka-topics failed (docker logs kafka-topics)"
}

start_core_db() {
  core_compose up -d db
  wait_until "core-db" 60 healthy db
}

migrate_invoicing() {
  log "faclab-invoicing: migrations (log: .local/logs/invoicing-migrate.log)"
  (cd "$INVOICING_DIR" && npm run --silent migrate up) > "$LOG_DIR/invoicing-migrate.log" 2>&1 ||
    fail "faclab-invoicing's migrations failed: $(tail -n 5 "$LOG_DIR/invoicing-migrate.log")"
}

cmd_up() {
  check_repositories
  mkdir -p "$LOG_DIR" "$PID_DIR" "$TMP_DIR"
  if ! docker ps --format '{{.Names}}' | grep -x api > /dev/null; then
    local taken
    taken="$(listener 3000)"
    [[ -z "$taken" ]] || fail "port 3000 is taken by '$taken': stop it before starting core-api"
  fi
  start_infra
  log "faclab-core: images, db, migrations, api and worker"
  # The image brings the dependencies: one older than requirements.txt breaks the worker
  core_compose build --quiet api worker
  start_core_db
  make -C "$CORE_DIR" --no-print-directory upgrade
  core_compose up -d api worker
  migrate_invoicing
  start_process_of invoicing-api
  start_process_of invoicing-worker
  start_process_of web
  log "Waiting for the services"
  wait_until "core-api" 120 http_ok http://localhost:3000/health/ready
  wait_until "invoicing-api" 120 http_ok http://localhost:3173/health
  wait_until "invoicing-worker" 120 http_ok http://localhost:3174/health
  wait_until "web" 120 http_ok http://localhost:5173
  cmd_status
}

line() { printf '  %-18s %-10s %s\n' "$1" "$2" "${3:-}"; }

cmd_status() {
  local name
  echo "Containers"
  for name in core-db core-api core-worker kafka invoicing-db object-storage mailpit kafka-ui; do
    line "$name" "$(state_of "$(container_of "$name")")"
  done
  echo "Host processes"
  for name in "${PROCESSES[@]}"; do
    if running "$name"; then line "$name" running "pid $(pid_of "$name")"; else line "$name" stopped; fi
  done
  echo "Health"
  local ready
  ready="$(curl -fsS --max-time 4 http://localhost:3000/health/ready 2> /dev/null || echo unreachable)"
  line core-api "$(sed -n 's/.*"status" *: *"\([a-z]*\)".*/\1/p' <<< "$ready" | head -n 1)" "$ready"
  for name in invoicing-api:3173/health invoicing-worker:3174/health web:5173; do
    if http_ok "http://localhost:${name#*:}" > /dev/null 2>&1; then
      line "${name%%:*}" ok
    else
      line "${name%%:*}" down
    fi
  done
  if healthy kafka; then
    line topics "" "$(docker exec kafka kafka-topics --bootstrap-server localhost:9092 --list 2> /dev/null | grep -v '^__' | tr '\n' ' ')"
  fi
  cat << 'URLS'
URLs
  Web                http://localhost:5173 (console: /platform)
  Core API docs      http://localhost:3000/docs
  Invoicing API      http://localhost:3173
  Mailpit            http://localhost:8025
  Kafka UI           http://localhost:9091
URLS
}

cmd_logs() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "logs <service>: core-api, core-worker, core-db, invoicing-api, invoicing-worker, web, kafka, kafka-ui, invoicing-db, object-storage, mailpit"
  if is_process "$name"; then
    exec tail -n 200 -f "$LOG_DIR/$name.log"
  fi
  local container
  container="$(container_of "$name")" || fail "unknown service '$name'"
  exec docker logs -f --tail 200 "$container"
}

cmd_restart() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "restart <service>"
  if is_process "$name"; then
    mkdir -p "$LOG_DIR" "$PID_DIR" "$TMP_DIR"
    stop_process "$name"
    start_process_of "$name"
    return
  fi
  local container
  container="$(container_of "$name")" || fail "unknown service '$name'"
  docker restart "$container"
}

cmd_stop() {
  local name="${1:-}"
  [[ -n "$name" ]] || fail "stop <service>"
  if is_process "$name"; then
    stop_process "$name"
  else
    local container
    container="$(container_of "$name")" || fail "unknown service '$name'"
    log "Stopping $name"
    docker stop "$container" > /dev/null
  fi
  log "$name stopped: scripts/local.sh up brings it back"
}

cmd_down() {
  local name
  for name in web invoicing-worker invoicing-api; do stop_process "$name"; done
  log "Stopping faclab-core"
  core_compose stop api worker db
  log "Stopping the infrastructure"
  infra_compose stop
}

confirm_reset() {
  local answer="${FACLAB_RESET_CONFIRM:-}"
  if [[ -z "$answer" ]]; then
    [[ -r /dev/tty ]] || fail "no terminal to confirm: set FACLAB_RESET_CONFIRM=BORRAR"
    cat > /dev/tty << 'WARNING'
This deletes faclab-core's and faclab-invoicing's local databases, the stored invoices (Garage),
the Kafka messages, Mailpit's emails and the data exports. A pg_dump of both databases is kept first.
WARNING
    read -r -p "Type BORRAR to go on: " answer < /dev/tty
  fi
  [[ "$answer" == BORRAR ]] || fail "nothing was deleted"
}

psql_core() {
  docker exec db sh -c 'psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${0}" -Atc "$1"' "$1" "$2"
}

psql_invoicing() {
  docker exec invoicing-db psql -v ON_ERROR_STOP=1 -U postgres -d "$1" -Atc "$2"
}

cmd_reset() {
  check_repositories
  local environment
  environment="$(core_setting ENVIRONMENT)"
  [[ "$environment" == local ]] || fail "faclab-core's ENVIRONMENT is '${environment:-unset}', not local: refused"
  confirm_reset
  mkdir -p "$LOG_DIR" "$PID_DIR" "$TMP_DIR"

  log "Starting the databases"
  infra_compose up -d invoicing-db
  wait_until "invoicing-db" 90 healthy invoicing-db
  start_core_db
  local core_db
  core_db="$(docker exec db sh -c 'echo "$POSTGRES_DB"')"
  [[ -n "$core_db" ]] || fail "core-db has no POSTGRES_DB"

  local backup
  backup="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  log "1. Last numbers per establishment, emission point and type (01 invoice, 04 credit note)"
  if [[ "$(psql_invoicing faclab_invoicing "select to_regclass('public.sequences') is not null")" == t ]]; then
    psql_invoicing faclab_invoicing "select establishment, emission_point, doc_type, max(last_value)
      from sequences group by 1, 2, 3 order by 1, 2, 3" | tr '|' '\t' > "$backup/secuenciales.tsv"
    printf '  estab\tpunto\ttipo\túltimo\n'
    sed 's/^/  /' "$backup/secuenciales.tsv"
  else
    echo "  (faclab-invoicing has no sequences table yet)"
  fi

  log "2. Backups in $backup"
  docker exec db sh -c 'pg_dump -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > "$backup/faclab-core.dump"
  docker exec invoicing-db pg_dump -U postgres -Fc faclab_invoicing > "$backup/faclab-invoicing.dump"
  docker exec -i db pg_restore --list < "$backup/faclab-core.dump" > /dev/null
  docker exec -i invoicing-db pg_restore --list < "$backup/faclab-invoicing.dump" > /dev/null
  du -h "$backup"/* | sed 's/^/  /'

  log "3. faclab-core from zero"
  local name
  for name in web invoicing-worker invoicing-api; do stop_process "$name"; done
  core_compose stop api worker
  # shellcheck disable=SC2016 # expanded in the container
  core_compose run --no-deps --rm api sh -c 'rm -rf "${DATA_EXPORT_DIR:-.data/exports}"'
  psql_core postgres "DROP DATABASE IF EXISTS \"$core_db\" WITH (FORCE)"
  make -C "$CORE_DIR" --no-print-directory db-roles upgrade

  log "4. faclab-invoicing from zero"
  psql_invoicing postgres "DROP DATABASE IF EXISTS faclab_invoicing WITH (FORCE)"
  docker exec invoicing-db /docker-entrypoint-initdb.d/init-invoicing-db.sh > /dev/null
  migrate_invoicing
  infra_compose rm -sf object-storage
  docker volume rm "${INFRA_PROJECT}_object_storage_data" > /dev/null 2>&1 || true
  infra_compose up -d object-storage

  log "5. Kafka and Mailpit from zero"
  infra_compose rm -sf kafka-ui kafka-topics kafka
  docker volume rm "${INFRA_PROJECT}_kafka_data" > /dev/null 2>&1 || true
  start_infra
  curl -fsS -X DELETE http://localhost:8025/api/v1/messages > /dev/null || echo "  (Mailpit didn't answer)"

  log "6. Checks"
  local tenants users plans issuers
  tenants="$(psql_core "$core_db" 'select count(*) from tenants')"
  users="$(psql_core "$core_db" 'select count(*) from users')"
  plans="$(psql_core "$core_db" "select string_agg(code, ',') from plans")"
  issuers="$(psql_invoicing faclab_invoicing 'select count(*) from issuers')"
  echo "  core: $tenants companies, $users users, plans: $plans · invoicing: $issuers issuers"
  [[ "$tenants" == 0 && "$users" == 0 && "$plans" == ilimitado && "$issuers" == 0 ]] ||
    fail "the databases aren't empty"
  echo "Done. Start everything with: scripts/local.sh up"
}

main() {
  local command="${1:-}"
  shift || true
  case "$command" in
    up) cmd_up ;;
    status) cmd_status ;;
    logs) cmd_logs "$@" ;;
    restart) cmd_restart "$@" ;;
    stop) cmd_stop "$@" ;;
    down) cmd_down ;;
    reset) cmd_reset ;;
    *)
      sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      [[ -z "$command" ]] || exit 1
      ;;
  esac
}

main "$@"
