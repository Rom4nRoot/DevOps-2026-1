#!/usr/bin/env bash
# Проверка идемпотентности: повторный запуск playbook не должен ничего менять (changed=0).
# Использование: idempotence.sh <окружение> [дополнительные аргументы ansible-playbook]
set -euo pipefail
ENV_NAME="${1:-staging}"
cd "$(dirname "$0")/.."
export INFRA_ENV="$ENV_NAME"
OUT="$(mktemp)"
trap 'rm -f "$OUT"' EXIT

venv/bin/ansible-playbook --vault-password-file scripts/vault_pass.sh \
  -i "inventories/$ENV_NAME/hosts.yml" site.yml "${@:2}" | tee "$OUT"

venv/bin/python - "$OUT" <<'PY'
import re
import sys

task, changed_tasks, recap = "", [], []
for line in open(sys.argv[1], encoding="utf-8"):
    match = re.match(r"TASK \[(.*?)\]", line)
    if match:
        task = match.group(1)
    if line.startswith("changed:"):
        changed_tasks.append(f"{task} {line.strip()}")
    found = re.match(r"(\S+)\s*:\s*ok=(\d+)\s+changed=(\d+)\s+unreachable=(\d+)\s+failed=(\d+)", line)
    if found:
        recap.append(found.groups())

if not recap:
    print("Идемпотентность: итоговая сводка Ansible не найдена")
    sys.exit(1)
bad = [r for r in recap if int(r[2]) or int(r[3]) or int(r[4])]
if bad:
    print("\nИДЕМПОТЕНТНОСТЬ НАРУШЕНА: повторный запуск изменил систему")
    for item in changed_tasks:
        print(f"  - {item}")
    sys.exit(1)
print("\nИдемпотентность подтверждена: повторный запуск не внёс изменений (changed=0)")
PY
