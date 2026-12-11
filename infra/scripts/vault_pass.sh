#!/usr/bin/env bash
# Выдаёт пароль хранилища Ansible Vault. Пароль хранится ВНЕ репозитория:
#   ANSIBLE_VAULT_PASSWORD            - пароль напрямую (CI берёт его из секрета);
#   ANSIBLE_VAULT_PASSWORD_<ОКРУЖЕНИЕ> - пароль окружения (STAGING, PRODUCTION), выбирается по INFRA_ENV;
#   файл ~/.music-store-vault-<окружение> - для работы на своём компьютере (права 600).
set -euo pipefail
ENV_NAME="${INFRA_ENV:-staging}"
UPPER="$(printf '%s' "$ENV_NAME" | tr '[:lower:]' '[:upper:]')"
VAR="ANSIBLE_VAULT_PASSWORD_${UPPER}"
if [ -n "${ANSIBLE_VAULT_PASSWORD:-}" ]; then
  printf '%s\n' "$ANSIBLE_VAULT_PASSWORD"
elif [ -n "${!VAR:-}" ]; then
  printf '%s\n' "${!VAR}"
elif [ -f "$HOME/.music-store-vault-$ENV_NAME" ]; then
  cat "$HOME/.music-store-vault-$ENV_NAME"
else
  echo "Нет пароля хранилища для окружения $ENV_NAME: задайте $VAR или создайте файл ~/.music-store-vault-$ENV_NAME" >&2
  exit 1
fi
