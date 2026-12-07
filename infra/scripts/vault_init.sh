#!/usr/bin/env bash
# Создаёт зашифрованный vault.yml со случайными секретами окружения (make infra-vault-init ENV=staging).
# Пароль хранилища берётся из scripts/vault_pass.sh (переменная окружения или файл вне репозитория).
# Открытые значения на диске не остаются: при любой ошибке файл удаляется.
set -euo pipefail
ENV_NAME="${1:?Использование: vault_init.sh <staging|production>}"
cd "$(dirname "$0")/.."
[ -d "inventories/$ENV_NAME" ] || { echo "Нет окружения $ENV_NAME" >&2; exit 1; }
TARGET="inventories/$ENV_NAME/group_vars/all/vault.yml"
[ ! -f "$TARGET" ] || { echo "$TARGET уже существует. Изменить: make infra-vault-edit ENV=$ENV_NAME" >&2; exit 1; }
export INFRA_ENV="$ENV_NAME"
scripts/vault_pass.sh >/dev/null

trap 'rm -f "$TARGET"' ERR
umask 077
cat > "$TARGET" <<VAULT
---
vault_postgres_password: $(openssl rand -hex 16)
vault_app_db_password: $(openssl rand -hex 16)
vault_migrator_db_password: $(openssl rand -hex 16)
vault_app_secret_key: $(openssl rand -hex 32)
VAULT
venv/bin/ansible-vault encrypt "$TARGET" --vault-password-file scripts/vault_pass.sh
head -c 14 "$TARGET" | grep -q 'ANSIBLE_VAULT' || { echo "Файл не зашифрован" >&2; exit 1; }
trap - ERR
chmod 644 "$TARGET"
echo "Создан зашифрованный $TARGET (коммитьте его; пароль хранилища в репозиторий не попадает)"
