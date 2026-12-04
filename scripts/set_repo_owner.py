#!/usr/bin/env python3
"""Переносит проект на другой репозиторий GitHub (безопасно запускать повторно).

Использование: python3 scripts/set_repo_owner.py ВЛАДЕЛЕЦ/РЕПОЗИТОРИЙ   (например Rom4nRoot/DevOps-2026-1)

Что меняется:
1. имя прежнего владельца (Skilzarik) в адресах и примерах заменяется на нового. Файл CODEOWNERS НЕ меняется:
   владельцев-подтверждающих задаёт scripts/set_code_owners.py (нужны минимум двое, автор PR не одобряет себя сам);
2. Makefile: ссылка на репозиторий для метки образа берётся из GITHUB_REPOSITORY (в CI) и не зашита в код.
   Метка org.opencontainers.image.source связывает пакет GHCR с репозиторием; неверная ссылка ломает публикацию;
3. ci/run.sh: переменная GITHUB_REPOSITORY передаётся в контейнер CI.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OLD_OWNER = "Skilzarik"
SKIP_DIRS = {".git", "venv", ".venv", "node_modules", "__pycache__", ".ci-cache", ".trivycache", "reports", "backups"}
SKIP_FILES = {"set_repo_owner.py", "CODEOWNERS", "set_code_owners.py"}


def text_files():
    for path in sorted(ROOT.rglob("*")):
        if not path.is_file() or SKIP_DIRS & set(path.relative_to(ROOT).parts) or path.name in SKIP_FILES:
            continue
        yield path


def main() -> int:
    if len(sys.argv) != 2 or not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+", sys.argv[1]):
        print(__doc__)
        return 2
    new_repo = sys.argv[1]
    new_owner = new_repo.split("/")[0]

    changed = []
    for path in text_files():
        try:
            raw = path.read_bytes().decode("utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        updated = raw.replace(OLD_OWNER, new_owner).replace(OLD_OWNER.lower(), new_owner.lower())
        if updated != raw:
            path.write_bytes(updated.encode("utf-8"))
            changed.append(str(path.relative_to(ROOT)))

    makefile = ROOT / "Makefile"
    text = makefile.read_bytes().decode("utf-8")
    new_line = f"REPO_URL ?= https://github.com/$(if $(GITHUB_REPOSITORY),$(GITHUB_REPOSITORY),{new_repo})"
    updated = re.sub(r"^REPO_URL \?=.*$", new_line, text, flags=re.M)
    if updated != text:
        makefile.write_bytes(updated.encode("utf-8"))
        changed.append("Makefile (REPO_URL из GITHUB_REPOSITORY)")

    run_sh = ROOT / "ci" / "run.sh"
    if run_sh.exists():
        text = run_sh.read_bytes().decode("utf-8")
        if "-e GITHUB_REPOSITORY" not in text:
            text = text.replace("-e GITHUB_REF \\", "-e GITHUB_REF -e GITHUB_REPOSITORY \\", 1)
            run_sh.write_bytes(text.encode("utf-8"))
            changed.append("ci/run.sh (передача GITHUB_REPOSITORY)")

    print("Изменено:" if changed else "Изменений нет (уже перенесено)")
    print("Не забудьте: python3 scripts/set_code_owners.py @владелец @второй_участник")
    for name in changed:
        print(f"  - {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
