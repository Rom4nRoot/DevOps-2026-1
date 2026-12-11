#!/usr/bin/env bash
# Самопроверка серверных скриптов выпуска на поддельном docker (make release-check).
# Не требует Docker и сервера: проверяет логику release.sh в сценариях защиты:
# неверный тег, отсутствующая переменная, неуспешный healthcheck, недоступный registry,
# возврат версии, блокировка одновременных развёртываний, ограничение SSH-команд.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
FAILS=0
ok()  { echo "  [ok]  $*"; }
bad() { echo "  [FAIL] $*"; FAILS=$((FAILS + 1)); }

mkdir -p "$WORK/bin" "$WORK/base/shared" "$WORK/fake"
export RELEASE_BASE="$WORK/base" RELEASE_HEALTH_TIMEOUT=2 FAKE_DIR="$WORK/fake"
export PATH="$WORK/bin:$PATH"

# --- поддельный docker: ведёт себя как docker compose и docker inspect для release.sh
cat > "$WORK/bin/docker" <<'FAKE'
#!/usr/bin/env bash
args="$*"
case "$1" in
  login) cat >/dev/null; exit "${FAKE_LOGIN_FAIL:-0}" ;;
  logout) exit 0 ;;
  ps) echo "NAMES IMAGE STATUS"; exit 0 ;;
  logs)
    [ "$(cat "$FAKE_DIR/running_tag")" = "${FAKE_MIGRATION_FAIL_TAG:-}" ] || exit 1
    printf '%s\n' 'FATAL: password authentication failed for user "fixture-migrator"' 'fixture-private-value'
    exit 0 ;;
  image)  # docker image inspect -f <шаблон> <образ>
    [ -z "${FAKE_NO_IMAGE:-}" ] || exit 1
    ref="${*: -1}"; echo "${ref##*:sha-}"; exit 0 ;;
  inspect)
    cid="${*: -1}"
    if [[ "$args" == *".State.Health"* ]]; then
      if [ -n "${FAKE_UNHEALTHY:-}" ] && [ "$cid" = cid-app1 ]; then echo unhealthy; else echo healthy; fi
    elif [[ "$args" == *".State.Status"* ]]; then
      tag="$(cat "$FAKE_DIR/running_tag")"
      if [ "$tag" = "${FAKE_MIGRATION_FAIL_TAG:-}" ]; then code=1; else code=0; fi
      echo "ghcr.io/owner/music-store:$tag exited $code"
    elif [[ "$args" == *".Config.Image"* ]]; then echo "ghcr.io/owner/music-store:$(cat "$FAKE_DIR/running_tag")"
    elif [[ "$args" == *"Labels"* ]]; then t="$(cat "$FAKE_DIR/running_tag")"; echo "${t#sha-}"
    elif [[ "$args" == *"ExitCode"* ]]; then echo 0; fi
    exit 0 ;;
  compose)
    case "$args" in
      *" pull "*) if [ -n "${FAKE_PULL_FAIL:-}" ]; then echo "manifest unknown" >&2; exit 1; fi; exit 0 ;;
      *" run "*)
        if [ -n "${FAKE_DATABASE_UNREACHABLE:-}" ]; then echo "connection refused" >&2; exit 1; fi
        if [ -n "${FAKE_DATABASE_REJECT_ALL:-}" ]; then echo "password authentication failed" >&2; exit 1; fi
        expect_env=0
        for arg in "$@"; do
          if [ "$expect_env" = 1 ]; then env_file="$arg"; break; fi
          if [ "$arg" = --env-file ]; then expect_env=1; fi
        done
        if [[ "$args" == *" -T migrate "* ]]; then credential=MIGRATOR_DB_PASSWORD=p3
        else credential=APP_DB_PASSWORD=p2; fi
        if grep -Fxq "$credential" "$env_file"; then exit 0; fi
        echo "password authentication failed" >&2; exit 1 ;;
      *" up "*)
        echo "$APP_VERSION" > "$FAKE_DIR/running_tag"
        [ "$APP_VERSION" != "${FAKE_MIGRATION_FAIL_TAG:-}" ]; exit $? ;;
      *" ps -q "*|*" ps -aq "*) echo "cid-${*: -1}"; exit 0 ;;
      *" ps"*) echo "fake ps"; exit 0 ;;
      *" exec "*) cat >/dev/null; echo "DUMP"; exit 0 ;;
    esac ;;
esac
exit 0
FAKE
chmod +x "$WORK/bin/docker"

TAG_A="sha-$(printf 'a%.0s' $(seq 40))"; TAG_B="sha-$(printf 'b%.0s' $(seq 40))"; TAG_C="sha-$(printf 'c%.0s' $(seq 40))"
write_env() {
  cat > "$RELEASE_BASE/shared/.env.release" <<ENV
IMAGE_REPO=ghcr.io/owner/music-store
HTTP_PORT=8080
POSTGRES_PASSWORD=p1
APP_DB_PASSWORD=p2
MIGRATOR_DB_PASSWORD=p3
SECRET_KEY=${1-s4}
ENV
}
bundle() { tar -czf - -C "$ROOT" compose.yaml docker release; }
rel() { bash "$HERE/release.sh" "$@"; }
new_release() { bundle | rel receive-bundle "$1" 2>/dev/null | sed -n 's/^RELEASE_ID=//p'; }
state() { cat "$RELEASE_BASE/state/$1" 2>/dev/null || true; }

write_env
echo "== Прием пакета и тег"
rel receive-bundle "latest" </dev/null >/dev/null 2>"$WORK/err"; [ $? -ne 0 ] && grep -q "неверный формат тега" "$WORK/err" && ok "тег latest отклонён" || bad "тег latest принят"
rel receive-bundle "sha-123" </dev/null >/dev/null 2>&1; [ $? -ne 0 ] && ok "короткий тег отклонён" || bad "короткий тег принят"
ID_A="$(new_release "$TAG_A")"; [ -n "$ID_A" ] && ok "пакет выпуска принят: $ID_A" || bad "пакет не принят"

echo "== Первый выпуск: развернуть, проверить, подтвердить"
echo token | rel deploy "$ID_A" ci-user >/dev/null 2>&1 && ok "deploy выполнен" || bad "deploy не выполнен"
rel verify "$ID_A" >/dev/null 2>&1 && ok "verify: контейнеры и образ проверены" || bad "verify не прошёл"
[ -z "$(state current)" ] && ok "до подтверждения выпуск не считается текущим" || bad "выпуск стал текущим без подтверждения"
rel confirm "$ID_A" >/dev/null 2>&1; [ "$(state current)" = "$ID_A" ] && ok "после confirm выпуск текущий" || bad "confirm не сработал"

echo "== Неверный тег (образа нет в registry)"
ID_B="$(new_release "$TAG_B")"
echo token | FAKE_PULL_FAIL=1 rel deploy "$ID_B" ci-user >/dev/null 2>"$WORK/err"; code=$?
[ $code -ne 0 ] && grep -q "образ не получен" "$WORK/err" && ok "выпуск остановлен до запуска: $(grep -o 'образ не получен[^;]*' "$WORK/err")" || bad "неверный тег не остановил выпуск"
[ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_A" ] && [ "$(state current)" = "$ID_A" ] && ok "работающая версия не изменилась" || bad "работающая версия изменилась"

echo "== Недоступный registry (вход не удался)"
echo token | FAKE_LOGIN_FAIL=1 rel deploy "$ID_B" ci-user >/dev/null 2>"$WORK/err"; [ $? -ne 0 ] && grep -q "не удалось войти в registry" "$WORK/err" && ok "ошибка входа в registry, версия не изменена" || bad "недоступный registry не обработан"

echo "== Отсутствующая переменная окружения"
write_env ""
echo token | rel deploy "$ID_B" ci-user >/dev/null 2>"$WORK/err"; [ $? -ne 0 ] && grep -q "не заданы переменные: SECRET_KEY" "$WORK/err" && ok "найдена пропущенная переменная: SECRET_KEY" || bad "пропущенная переменная не обнаружена"
write_env

echo "== Неуспешный healthcheck: автоматический возврат"
echo token | FAKE_UNHEALTHY=1 rel deploy "$ID_B" ci-user >/dev/null 2>"$WORK/err"; [ $? -ne 0 ] && ok "выпуск с нездоровым сервисом отклонён" || bad "нездоровый выпуск принят"
[ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_A" ] && [ "$(state current)" = "$ID_A" ] && ok "автоматически восстановлена подтверждённая версия" || bad "версия не восстановлена"

echo "== Ошибка миграции: журнал сохраняется до отката"
echo token | FAKE_MIGRATION_FAIL_TAG="$TAG_B" rel deploy "$ID_B" ci-user >"$WORK/migration-output" 2>&1
code=$?
reports=("$RELEASE_BASE/releases/$ID_B"/migrate-*.log)
if [ "$code" -ne 0 ] && [ -f "${reports[0]}" ] && [ "$(stat -c '%a' "${reports[0]}")" = 600 ] \
  && grep -q 'fixture-private-value' "${reports[0]}" \
  && grep -q 'migrate: password authentication failed' "$WORK/migration-output" \
  && ! grep -q 'fixture-migrator\|fixture-private-value' "$WORK/migration-output" \
  && grep -q 'возврат выполнен' "$WORK/migration-output" \
  && [ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_A" ]; then
  ok "журнал сохранён с правами 0600, в CI только тип ошибки, предыдущий выпуск восстановлен"
else
  bad "журнал не сохранён, в CI появились исходные данные или откат не выполнен"
fi

echo "== Выпуск, возврат на предыдущую версию"
ID_C="$(new_release "$TAG_C")"
echo token | rel deploy "$ID_C" ci-user >/dev/null 2>&1 && rel confirm "$ID_C" >/dev/null 2>&1
[ "$(state current)" = "$ID_C" ] && [ "$(state previous)" = "$ID_A" ] && ok "текущий — C, предыдущий — A" || bad "состояние после второго выпуска неверно"
out="$(rel rollback --previous 2>&1)"; echo "$out" | grep -q "ROLLED_BACK_TO=$ID_A" && [ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_A" ] && ok "ручной возврат восстановил версию A" || bad "возврат не выполнен"
out="$(rel rollback --tag "$TAG_C" 2>&1)"; echo "$out" | grep -q "TAG=$TAG_C" && ok "возврат на конкретный тег" || bad "возврат на тег не выполнен"
FAKE_NO_IMAGE=1 rel rollback --previous >/dev/null 2>"$WORK/err"; [ $? -ne 0 ] && grep -q "образа .* нет на сервере" "$WORK/err" && ok "возврат без образа отклонён понятной ошибкой" || bad "возврат без образа не обработан"

echo "== Проверка паролей staging до переключения выпуска"
ID_D="$(new_release "sha-$(printf 'd%.0s' $(seq 40))")"
ID_E="$(new_release "sha-$(printf 'e%.0s' $(seq 40))")"
sed -i 's/^MIGRATOR_DB_PASSWORD=.*/MIGRATOR_DB_PASSWORD=wrong-fixture/' "$RELEASE_BASE/shared/.env.release"
printf '%s\n' 'RELEASE_RECOVER_CONFIRMED_DB_AUTH=1' >> "$RELEASE_BASE/shared/.env.release"
FAKE_DATABASE_UNREACHABLE=1 rel deploy "$ID_D" ci-user <<< token > "$WORK/db-unreachable" 2>&1
code=$?
if [ "$code" -ne 0 ] && grep -q 'проверка учётных данных PostgreSQL не пройдена' "$WORK/db-unreachable" \
  && ! grep -q 'учётные данные подтверждённого выпуска' "$WORK/db-unreachable" \
  && [ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_C" ]; then
  ok "ошибка сети останавливает выпуск до переключения контейнеров"
else
  bad "ошибка сети обработана как неверный пароль или изменила текущий выпуск"
fi
FAKE_DATABASE_REJECT_ALL=1 rel deploy "$ID_D" ci-user <<< token > "$WORK/db-rejected" 2>&1
code=$?
if [ "$code" -ne 0 ] && grep -q 'с подтверждёнными учётными данными PostgreSQL также недоступен' "$WORK/db-rejected" \
  && [ "$(cat "$FAKE_DIR/running_tag")" = "$TAG_C" ]; then
  ok "если обе пары паролей отклонены, работающий выпуск остаётся запущен"
else
  bad "выпуск переключён с неподтверждёнными паролями"
fi
if rel deploy "$ID_E" ci-user <<< token > "$WORK/db-recovered" 2>&1 \
  && grep -Fxq 'MIGRATOR_DB_PASSWORD=p3' "$RELEASE_BASE/releases/$ID_E/env" \
  && grep -Fxq 'MIGRATOR_DB_PASSWORD=wrong-fixture' "$RELEASE_BASE/shared/.env.release" \
  && grep -q 'обе роли PostgreSQL доступны' "$WORK/db-recovered" \
  && [ "$(state current)" = "$ID_C" ]; then
  ok "новый выпуск применился после проверки обеих ролей, настройки Vault и подтверждённый выпуск сохранены"
else
  cat "$WORK/db-recovered"
  bad "ошибка восстановления паролей staging"
fi

echo "== Блокировка одновременных развёртываний"
( exec 9>"$RELEASE_BASE/state/deploy.lock"; flock 9; sleep 3 ) &
sleep 0.5
rel confirm "$ID_A" >/dev/null 2>"$WORK/err"; code=$?
wait
[ $code -ne 0 ] && grep -q "другое развёртывание уже выполняется" "$WORK/err" && ok "параллельное развёртывание отклонено" || bad "блокировка не сработала"

echo "== Ограничение команд SSH-ключа"
SSH_ORIGINAL_COMMAND="rm -rf /" bash "$HERE/release-entry.sh" >/dev/null 2>&1; [ $? -eq 126 ] && ok "произвольная команда запрещена" || bad "произвольная команда разрешена"
SSH_ORIGINAL_COMMAND="bash -c id" bash "$HERE/release-entry.sh" >/dev/null 2>&1; [ $? -eq 126 ] && ok "запуск оболочки запрещён" || bad "оболочка разрешена"

echo
if [ "$FAILS" -eq 0 ]; then echo "release-check: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"; exit 0; fi
echo "release-check: НЕ ПРОЙДЕНО: $FAILS"; exit 1
