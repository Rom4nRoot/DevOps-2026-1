#!/usr/bin/env bash
# Принудительная команда SSH-ключа pipeline (command="..." в authorized_keys).
# Через этот ключ можно выполнить только перечисленные операции выпуска, а не произвольную команду.
set -euo pipefail
read -r -a args <<< "${SSH_ORIGINAL_COMMAND:-}"
case "${args[0]:-}" in
  receive-bundle|deploy|verify|confirm|rollback|status|cleanup-smoke)
    exec /opt/music-store/bin/release.sh "${args[@]}" ;;
  *)
    echo "Команда не разрешена: '${args[0]:-}'" >&2
    exit 126 ;;
esac
