#!/usr/bin/env bash
# Разовая подготовка целевого сервера (тестового окружения). Запуск от root:
#   sudo bash release/server_setup.sh <файл_публичного_ключа.pub> <ghcr.io/владелец/music-store> [HTTP_PORT]
# Создаёт отдельную учётную запись deploy (без sudo и пароля), каталоги, файл настроек окружения
# и ограничивает SSH-ключ pipeline: через него можно выполнять только операции release.sh.
# Скрипт можно запускать повторно (существующие настройки не перезаписываются).
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Запустите через sudo" >&2; exit 1; }
PUBKEY_FILE="${1:?Укажите файл публичного ключа pipeline}"
IMAGE_REPO="${2:?Укажите репозиторий образа, например ghcr.io/skilzarik/music-store}"
HTTP_PORT="${3:-8080}"
HERE="$(cd "$(dirname "$0")" && pwd)"
BASE=/opt/music-store

command -v docker >/dev/null || { echo "Docker не установлен" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "Нет плагина docker compose" >&2; exit 1; }
[[ "$IMAGE_REPO" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$ ]] || { echo "Неверный репозиторий образа (только строчные буквы)" >&2; exit 1; }
grep -qE '^ssh-(ed25519|rsa) ' "$PUBKEY_FILE" || { echo "$PUBKEY_FILE не похож на публичный ключ" >&2; exit 1; }
command -v flock >/dev/null || apt-get install -y -qq util-linux >/dev/null

echo "== Учётная запись deploy"
id deploy >/dev/null 2>&1 || adduser --disabled-password --gecos "" deploy
usermod -aG docker deploy
passwd -l deploy >/dev/null

echo "== Каталоги и скрипты ($BASE)"
install -d -o deploy -g deploy -m 750 "$BASE" "$BASE/shared" "$BASE/releases" "$BASE/state" "$BASE/backups"
install -d -o root -g root -m 755 "$BASE/bin"
# Скрипты принадлежат root: учётная запись deploy не может их изменить
install -m 755 -o root -g root "$HERE/release.sh" "$BASE/bin/release.sh"
install -m 755 -o root -g root "$HERE/release-entry.sh" "$BASE/bin/release-entry.sh"

echo "== SSH-ключ pipeline (только операции выпуска)"
install -d -o root -g root -m 755 /home/deploy/.ssh
printf 'command="%s/bin/release-entry.sh",restrict %s\n' "$BASE" "$(head -n1 "$PUBKEY_FILE")" \
  > /home/deploy/.ssh/authorized_keys
chown root:root /home/deploy/.ssh/authorized_keys
chmod 644 /home/deploy/.ssh/authorized_keys

echo "== Настройки окружения (отдельно от образа)"
ENV_FILE="$BASE/shared/.env.release"
if [ -f "$ENV_FILE" ]; then
  echo "уже есть: $ENV_FILE (не изменялся)"
else
  umask 077
  cat > "$ENV_FILE" <<ENV
IMAGE_REPO=$IMAGE_REPO
HTTP_PORT=$HTTP_PORT
POSTGRES_PASSWORD=$(openssl rand -hex 16)
APP_DB_PASSWORD=$(openssl rand -hex 16)
MIGRATOR_DB_PASSWORD=$(openssl rand -hex 16)
SECRET_KEY=$(openssl rand -hex 32)
ACCESS_TOKEN_EXPIRE_MINUTES=30
ENV
  chown deploy:deploy "$ENV_FILE"
  echo "создан $ENV_FILE со случайными паролями"
fi

echo
echo "Готово. Отпечаток ключа хоста для переменной DEPLOY_KNOWN_HOSTS:"
ssh-keyscan -t ed25519 localhost 2>/dev/null | sed 's/^localhost/АДРЕС_СЕРВЕРА/'
