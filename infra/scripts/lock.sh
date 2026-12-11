#!/usr/bin/env bash
# Фиксирует точные версии Ansible и коллекций (make infra-lock):
# infra/requirements.txt и infra/requirements.lock.yml. Версия Python должна подходить для ansible-core (3.11+).
set -euo pipefail
cd "$(dirname "$0")/.."
PYTHON="${PYTHON:-python3}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

"$PYTHON" -m venv "$TMP/v"
"$TMP/v/bin/pip" install -q --upgrade pip
"$TMP/v/bin/pip" install -q -r requirements.in
{ echo "# Сгенерировано командой make infra-lock. Руками не править."; "$TMP/v/bin/pip" freeze; } > requirements.txt

"$TMP/v/bin/ansible-galaxy" collection install -r requirements.yml -p "$TMP/collections" >/dev/null
"$TMP/v/bin/ansible-galaxy" collection list -p "$TMP/collections" --format json > "$TMP/collections.json"
"$TMP/v/bin/python" - "$TMP/collections.json" > requirements.lock.yml <<'PY'
import json
import sys

data = json.load(open(sys.argv[1], encoding="utf-8"))
print("---")
print("# Сгенерировано командой make infra-lock. Руками не править.")
print("collections:")
for collections in data.values():
    for name, info in sorted(collections.items()):
        print(f"  - name: {name}")
        print(f"    version: {info['version']}")
PY
echo "Зафиксировано: infra/requirements.txt, infra/requirements.lock.yml"
