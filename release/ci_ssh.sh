#!/usr/bin/env bash
# Выполняет разрешённую операцию выпуска на сервере через ограниченный SSH-ключ pipeline.
# Использование: bash release/ci_ssh.sh "deploy <id> <пользователь>"   (stdin передаётся серверу)
set -euo pipefail
: "${CI_SSH_DIR:?}" "${DEPLOY_HOST:?}" "${DEPLOY_USER:?}"
exec ssh -i "$CI_SSH_DIR/id" -o UserKnownHostsFile="$CI_SSH_DIR/known_hosts" \
  -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 \
  "$DEPLOY_USER@$DEPLOY_HOST" "$1"
