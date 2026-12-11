#!/usr/bin/env bash
# release.sh: серверная часть выпуска. Выполняется на целевом сервере пользователем deploy
# (через release-entry.sh). Образ только скачивается из registry, на сервере он не собирается.
#
# Выпуск = образ (тег sha-<коммит>) + пакет конфигурации того же коммита + снимок настроек окружения.
# Каждое развёртывание создаёт каталог releases/<время>-<тег>, поэтому возврат восстанавливает
# и образ, и конфигурацию, и настройки.
#
# Команды: receive-bundle <тег> | deploy <id> <пользователь registry> | verify <id> | confirm <id>
#          rollback [--current|--previous|--tag <тег>|<id>] | status | cleanup-smoke
set -euo pipefail

BASE="${RELEASE_BASE:-/opt/music-store}"
PROJECT="${RELEASE_PROJECT:-music-store-stage}"
ENV_FILE="$BASE/shared/.env.release"
SERVICES=(db app1 app2 nginx)
REQUIRED_VARS=(IMAGE_REPO HTTP_PORT POSTGRES_PASSWORD APP_DB_PASSWORD MIGRATOR_DB_PASSWORD SECRET_KEY)
TAG_RE='^sha-[0-9a-f]{40}$'
ID_RE='^[0-9]{14}-sha-[0-9a-f]{40}$'
USER_RE='^[A-Za-z0-9_-]{1,39}$'
HEALTH_TIMEOUT="${RELEASE_HEALTH_TIMEOUT:-120}"   # секунд на сервис

log() { printf '[release] %s\n' "$*"; }
die() { printf '[release] ОШИБКА: %s\n' "$*" >&2; exit 1; }
mkdir -p "$BASE/releases" "$BASE/state" "$BASE/backups" "$BASE/shared"

rel_dir() { echo "$BASE/releases/$1"; }
state() { if [ -f "$BASE/state/$1" ]; then cat "$BASE/state/$1"; fi; }
history() { printf '%s %s %s\n' "$(date -Is)" "$1" "$2" >> "$BASE/state/history.log"; }
check_id() { [[ "${1:-}" =~ $ID_RE ]] || die "неверный идентификатор выпуска: '${1:-}'"; [ -d "$(rel_dir "$1")" ] || die "выпуск $1 не найден на сервере"; }
release_tag() { cat "$(rel_dir "$1")/TAG"; }
release_repo() { grep -E '^IMAGE_REPO=' "$(rel_dir "$1")/env" | head -n1 | cut -d= -f2-; }

observability_enabled() {
  local dir; dir="$(rel_dir "$1")"
  [ -f "$dir/docker/observability/compose.yaml" ] && [ -f "$dir/env" ] \
    && grep -q '^GRAFANA_ADMIN_PASSWORD=.' "$dir/env"
}

# docker compose для конкретного выпуска (его пакет конфигурации и снимок настроек)
compose_for() {
  local id="$1"; shift
  local dir; dir="$(rel_dir "$id")"
  local files=(-f compose.yaml -f release/compose.release.yaml)
  if observability_enabled "$id"; then files+=(-f docker/observability/compose.yaml); fi
  ( cd "$dir" && APP_VERSION="$(cat "$dir/TAG")" docker compose -p "$PROJECT" --env-file "$dir/env" \
      "${files[@]}" "$@" )
}

# Настройки окружения хранятся отдельно от образа; перед выпуском проверяем, что все заданы
check_env() {
  [ -f "$ENV_FILE" ] || die "нет файла настроек $ENV_FILE"
  local missing=() name value
  for name in "${REQUIRED_VARS[@]}"; do
    value="$(grep -E "^${name}=" "$ENV_FILE" | head -n1 | cut -d= -f2- || true)"
    [ -n "$value" ] || missing+=("$name")
  done
  [ "${#missing[@]}" -eq 0 ] || die "в $ENV_FILE не заданы переменные: ${missing[*]}"
  if grep -q 'CHANGE_ME' "$ENV_FILE"; then die "в $ENV_FILE остались значения CHANGE_ME"; fi
}

service_status() {
  local cid; cid="$(compose_for "$1" ps -q "$2" 2>/dev/null | head -n1)"
  [ -n "$cid" ] || { echo missing; return; }
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$cid" 2>/dev/null || echo none
}

wait_healthy() {  # wait_healthy <id> [секунд на сервис]
  local id="$1" timeout="${2:-120}" svc ok
  for svc in "${SERVICES[@]}"; do
    ok=0
    for _ in $(seq 1 "$timeout"); do
      if [ "$(service_status "$id" "$svc")" = healthy ]; then ok=1; break; fi
      sleep 1
    done
    [ "$ok" = 1 ] || { log "сервис $svc не стал healthy"; return 1; }
  done
}

switch_to() {
  log "запуск выпуска $1 (образ $(release_repo "$1"):$(release_tag "$1"))"
  compose_for "$1" up -d --remove-orphans
}

capture_failed_migration() {
  local id="$1" expected_image="$2" cid details image status code report reason
  cid="$(compose_for "$id" ps -aq migrate 2>/dev/null | head -n1)" || return 0
  [ -n "$cid" ] || return 0
  details="$(docker inspect -f '{{.Config.Image}} {{.State.Status}} {{.State.ExitCode}}' "$cid" 2>/dev/null)" || return 0
  read -r image status code <<< "$details"
  [[ "$image" = "$expected_image" && "$status" = exited && "$code" =~ ^[1-9][0-9]*$ ]] || return 0

  # Откат пересоздаёт migrate. Сохраняем его журнал с правами 0600 до отката.
  report="$(mktemp "$(rel_dir "$id")/migrate-XXXXXX.log")" || return 1
  docker logs --tail 200 "$cid" > "$report" 2>&1 || return 1
  log "migrate завершился с кодом $code. Журнал на сервере: $report"

  # В GitHub Actions попадут только известные формулировки ошибок, без исходных строк журнала.
  reason="$(grep -Eio -m1 \
    -e 'password authentication failed|could not translate host name|connection refused|connection timed out|timeout expired' \
    -e "permission denied|insufficientprivilege|must be owner|can't locate revision identified by" \
    -e 'undefinedtable|duplicatetable|modulenotfounderror|validationerror' \
    "$report" | head -n1 || true)"
  if [ -n "$reason" ]; then log "migrate: $reason"; fi
}

probe_database_roles() {
  local id="$1" service
  local query=$'from app.database import engine\nfrom sqlalchemy import text\nwith engine.connect() as conn: conn.execute(text("SELECT 1"))'
  for service in migrate app1; do
    compose_for "$id" run --rm --no-deps -T "$service" python -c "$query" || return 1
  done
}

recover_database_auth() {
  local id="$1" previous="$2" dir previous_env report replacement key
  dir="$(rel_dir "$id")"
  if [ -z "$previous" ] || ! grep -Fxq 'RELEASE_RECOVER_CONFIRMED_DB_AUTH=1' "$dir/env"; then return 0; fi

  report="$(mktemp "$dir/db-preflight-XXXXXX.log")" || return 1
  if probe_database_roles "$id" > "$report" 2>&1; then
    rm -f "$report"
    log "предварительная проверка PostgreSQL: обе роли доступны"
    return 0
  fi
  if ! grep -Fiq 'password authentication failed' "$report"; then
    log "предварительная проверка PostgreSQL не прошла. Журнал: $report"
    return 1
  fi

  [[ "$previous" =~ $ID_RE ]] || return 1
  previous_env="$(rel_dir "$previous")/env"
  for key in POSTGRES_PASSWORD APP_DB_PASSWORD MIGRATOR_DB_PASSWORD; do
    grep -Eq "^${key}=." "$previous_env" || { log "в подтверждённом выпуске отсутствует $key"; return 1; }
  done

  # Существующий том PostgreSQL сохраняет свои пароли. Меняем только снимок нового выпуска.
  replacement="$(mktemp "$dir/env-XXXXXX")" || return 1
  if ! awk -F= '
    FNR == NR && $1 ~ /^(POSTGRES_PASSWORD|APP_DB_PASSWORD|MIGRATOR_DB_PASSWORD)$/ { credentials[$1] = $0 }
    FNR == NR { next }
    { print ($1 in credentials) ? credentials[$1] : $0 }
  ' "$previous_env" "$dir/env" > "$replacement" || ! mv -f "$replacement" "$dir/env"; then
    rm -f "$replacement"
    return 1
  fi

  log "PostgreSQL отклонил пароль из Vault. Проверяю учётные данные подтверждённого выпуска"
  if ! probe_database_roles "$id" >> "$report" 2>&1; then
    log "с подтверждёнными учётными данными PostgreSQL также недоступен. Журнал: $report"
    return 1
  fi
  log "обе роли PostgreSQL доступны с учётными данными подтверждённого выпуска. Сверьте пароли в staging Vault"
}

backup_db() {
  local cur out; cur="$(state current)"
  [ -n "$cur" ] || { log "резервная копия пропущена: предыдущего выпуска нет"; return 0; }
  out="$BASE/backups/pre-$1.dump"
  umask 077
  if compose_for "$cur" exec -T db pg_dump -U postgres -d music_store --format=custom --no-owner > "$out" 2>/dev/null && [ -s "$out" ]; then
    log "резервная копия БД перед выпуском: $out"
  else
    rm -f "$out"; log "резервная копия не создана (БД не запущена)"
  fi
  ls -1t "$BASE"/backups/pre-*.dump 2>/dev/null | tail -n +11 | xargs -r rm -f
}

cmd_receive_bundle() {
  local tag="${1:-}" id dir f
  [[ "$tag" =~ $TAG_RE ]] || die "неверный формат тега: '$tag' (ожидается sha-<40 символов hex>)"
  id="$(date +%Y%m%d%H%M%S)-$tag"; dir="$(rel_dir "$id")"
  mkdir -p "$dir"
  tar -xzf - --no-same-owner -C "$dir" || { rm -rf "$dir"; die "не удалось распаковать пакет выпуска"; }
  for f in compose.yaml release/compose.release.yaml docker/nginx/default.conf; do
    [ -f "$dir/$f" ] || { rm -rf "$dir"; die "в пакете выпуска нет файла $f"; }
  done
  echo "$tag" > "$dir/TAG"; echo received > "$dir/STATUS"
  echo "RELEASE_ID=$id"
}

cmd_deploy() {
  local id="${1:-}" reg_user="${2:-}" dir tag repo host token rev prev pulled=0
  check_id "$id"
  [[ "$reg_user" =~ $USER_RE ]] || die "неверное имя пользователя registry"
  dir="$(rel_dir "$id")"; tag="$(release_tag "$id")"

  log "1/5 проверка настроек окружения"
  check_env
  cp "$ENV_FILE" "$dir/env"; chmod 600 "$dir/env"          # снимок настроек этого выпуска
  repo="$(release_repo "$id")"; host="${repo%%/*}"

  log "2/5 получение образа $repo:$tag из registry (сборка на сервере не выполняется)"
  IFS= read -r token || true
  [ -n "$token" ] || die "токен registry не передан"
  printf '%s' "$token" | docker login "$host" -u "$reg_user" --password-stdin >/dev/null 2>&1 \
    || die "не удалось войти в registry $host"
  if compose_for "$id" pull app1 app2 migrate; then pulled=1; fi
  docker logout "$host" >/dev/null 2>&1 || true
  [ "$pulled" = 1 ] || { echo failed > "$dir/STATUS"; die "образ не получен (неверный тег или registry недоступен); работающий выпуск не изменён"; }
  rev="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$repo:$tag" 2>/dev/null || true)"
  [ "sha-$rev" = "$tag" ] || { echo failed > "$dir/STATUS"; die "образ $repo:$tag собран не из коммита $tag (revision='$rev')"; }

  prev="$(state current)"
  if ! recover_database_auth "$id" "$prev"; then
    echo failed > "$dir/STATUS"; history preflight-failed "$id"
    die "проверка учётных данных PostgreSQL не пройдена"
  fi

  log "3/5 резервная копия БД"
  backup_db "$id"

  log "4/5 запуск нового выпуска"
  if ! switch_to "$id" || ! wait_healthy "$id" "$HEALTH_TIMEOUT"; then
    log "новый выпуск не стал здоровым"
    compose_for "$id" ps -a || true
    capture_failed_migration "$id" "$repo:$tag" || log "не удалось сохранить журнал migrate"
    echo failed > "$dir/STATUS"; history deploy-failed "$id"
    if [ -n "$prev" ]; then
      log "автоматический возврат на подтверждённый выпуск $prev"
      if switch_to "$prev" && wait_healthy "$prev" "$HEALTH_TIMEOUT"; then log "возврат выполнен"; else log "ВНИМАНИЕ: возврат не удался"; fi
    fi
    die "развёртывание $id не удалось"
  fi
  echo deployed > "$dir/STATUS"; echo "$id" > "$BASE/state/candidate"; history deployed "$id"
  log "5/5 выпуск запущен. Ожидает проверки (verify, смок-тест) и подтверждения (confirm)"
  echo "DEPLOYED=$id"
}

cmd_verify() {
  local id="${1:-}" tag repo bad=0 svc cid status image rev code
  check_id "$id"; tag="$(release_tag "$id")"; repo="$(release_repo "$id")"
  for svc in "${SERVICES[@]}"; do
    status="$(service_status "$id" "$svc")"
    if [ "$status" = healthy ]; then log "[ok]  $svc: healthy"; else log "[FAIL] $svc: $status"; bad=1; fi
  done
  for svc in app1 app2; do
    cid="$(compose_for "$id" ps -q "$svc" | head -n1)"
    image="$(docker inspect -f '{{.Config.Image}}' "$cid" 2>/dev/null || true)"
    rev="$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$cid" 2>/dev/null || true)"
    if [ "$image" = "$repo:$tag" ] && [ "sha-$rev" = "$tag" ]; then log "[ok]  $svc: образ $tag из registry"; else log "[FAIL] $svc: образ '$image', revision '$rev'"; bad=1; fi
  done
  cid="$(compose_for "$id" ps -aq migrate | head -n1)"
  code="$(docker inspect -f '{{.State.ExitCode}}' "$cid" 2>/dev/null || echo '?')"
  if [ "$code" = 0 ]; then log "[ok]  migrate: миграции применены"; else log "[FAIL] migrate: код $code"; bad=1; fi
  if observability_enabled "$id"; then
    local metrics_ok=0
    for _ in $(seq 1 30); do
      if compose_for "$id" exec -T prometheus promtool query instant http://127.0.0.1:9090 \
          '(count(up{job="music-store"} == 1) == bool 2) * scalar(probe_success{job="edge"})' 2>/dev/null \
          | grep -F '=> 1 @' >/dev/null \
        && compose_for "$id" exec -T grafana wget -q -O /dev/null http://127.0.0.1:3000/api/health; then
        metrics_ok=1
        break
      fi
      sleep 2
    done
    if [ "$metrics_ok" = 1 ]; then log "[ok]  Prometheus собирает метрики, Grafana отвечает"
    else log "[FAIL] нет метрик приложения, успешной пробы Nginx или ответа Grafana"; bad=1; fi
  fi
  return "$bad"
}

cmd_confirm() {
  local id="${1:-}" cur
  check_id "$id"
  cur="$(state current)"
  if [ "$cur" != "$id" ]; then
    if [ -n "$cur" ]; then echo "$cur" > "$BASE/state/previous"; fi
    echo "$id" > "$BASE/state/current"
  fi
  echo confirmed > "$(rel_dir "$id")/STATUS"
  rm -f "$BASE/state/candidate"; history confirmed "$id"
  log "выпуск $id подтверждён и стал текущим"
}

cmd_rollback() {
  local target="${1:---current}" id="" tag repo dir
  case "$target" in
    --current)  id="$(state current)" ;;
    --previous) id="$(state previous)" ;;
    --tag)
      tag="${2:-}"; [[ "$tag" =~ $TAG_RE ]] || die "неверный формат тега: '$tag'"
      for dir in $(ls -1d "$BASE"/releases/*-"$tag" 2>/dev/null | sort -r); do
        if [ "$(cat "$dir/STATUS" 2>/dev/null)" = confirmed ]; then id="$(basename "$dir")"; break; fi
      done ;;
    *) id="$target" ;;
  esac
  [ -n "$id" ] || die "нет подтверждённого выпуска, на который можно вернуться ($target)"
  check_id "$id"; tag="$(release_tag "$id")"; repo="$(release_repo "$id")"
  docker image inspect "$repo:$tag" >/dev/null 2>&1 \
    || die "образа $repo:$tag нет на сервере: возврат без registry невозможен"
  log "возврат на выпуск $id"
  switch_to "$id"
  wait_healthy "$id" "$HEALTH_TIMEOUT" || die "после возврата выпуск $id не стал здоровым"
  history rollback "$id"
  echo "ROLLED_BACK_TO=$id TAG=$tag"
}

cmd_status() {
  echo "текущий (подтверждён): $(state current)"
  echo "предыдущий:            $(state previous)"
  echo "кандидат:              $(state candidate)"
  echo "--- история"; tail -n 10 "$BASE/state/history.log" 2>/dev/null || true
  echo "--- контейнеры"; docker ps --filter "label=com.docker.compose.project=$PROJECT" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' || true
}

# Удаляет данные, созданные смок-тестом (имена и логины с префиксом smoke-)
cmd_cleanup_smoke() {
  local id; id="$(state candidate)"; [ -n "$id" ] || id="$(state current)"
  [ -n "$id" ] || die "нет выпуска"
  compose_for "$id" exec -T db psql -U postgres -d music_store -v ON_ERROR_STOP=1 -q <<'SQL'
DELETE FROM sales WHERE disc_id IN (SELECT d.id FROM discs d JOIN musicians m ON m.id = d.musician_id WHERE m.name LIKE 'smoke-%');
DELETE FROM discs WHERE musician_id IN (SELECT id FROM musicians WHERE name LIKE 'smoke-%');
DELETE FROM musicians WHERE name LIKE 'smoke-%';
DELETE FROM sales WHERE seller_id IN (SELECT id FROM users WHERE username LIKE 'smoke-%');
DELETE FROM users WHERE username LIKE 'smoke-%';
SQL
  log "данные смок-теста удалены"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  status|verify|cleanup-smoke) ;;
  *) # изменяющие операции не выполняются одновременно
     exec 9>"$BASE/state/deploy.lock"
     flock -n 9 || die "другое развёртывание уже выполняется" ;;
esac

case "$cmd" in
  receive-bundle) cmd_receive_bundle "$@" ;;
  deploy)         cmd_deploy "$@" ;;
  verify)         cmd_verify "$@" ;;
  confirm)        cmd_confirm "$@" ;;
  rollback)       cmd_rollback "$@" ;;
  status)         cmd_status ;;
  cleanup-smoke)  cmd_cleanup_smoke ;;
  *) die "неизвестная команда '$cmd'" ;;
esac
