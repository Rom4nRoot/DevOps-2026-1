#!/usr/bin/env bash
# Настройка окружения GitHub "staging" через gh: развёртывание разрешено только из ветки main.
# Для ручного подтверждения добавьте обязательных рецензентов в Settings, Environments, staging.
set -euo pipefail
command -v gh >/dev/null || { echo "Установите GitHub CLI (gh)" >&2; exit 1; }
REPO="${REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner)}"

gh api -X PUT "repos/$REPO/environments/staging" --input - <<JSON >/dev/null
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
gh api -X POST "repos/$REPO/environments/staging/deployment-branch-policies" -f name=main -f type=branch >/dev/null 2>&1 \
  || echo "Правило для ветки main уже существует"
echo "Окружение staging: развёртывание только из main"
gh api "repos/$REPO/environments/staging" --jq '{name: .name, branch_policy: .deployment_branch_policy}'
