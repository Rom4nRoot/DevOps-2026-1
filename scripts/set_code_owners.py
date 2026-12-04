#!/usr/bin/env python3
"""Задаёт владельцев критических файлов в .github/CODEOWNERS (безопасно запускать повторно).

Использование: python3 scripts/set_code_owners.py @участник1 @участник2 [...]
Пример:        python3 scripts/set_code_owners.py @Rom4nRoot @Skilzarik

Для каждого критического пути записываются ВСЕ перечисленные участники. Изменение критического файла
сливается после отзыва любого владельца, кроме автора запроса: автор не может одобрить собственный PR,
поэтому подтверждение всегда даёт другой участник. Все владельцы должны быть участниками репозитория
с правом записи (Settings, Collaborators), иначе GitHub считает запись недействительной.
"""

import re
import sys
from pathlib import Path

PATH = Path(__file__).resolve().parents[1] / ".github" / "CODEOWNERS"
WIDTH = 36


def main() -> int:
    owners = [name if name.startswith("@") else f"@{name}" for name in sys.argv[1:]]
    if len(owners) < 2 or not all(re.fullmatch(r"@[A-Za-z0-9-]+(/[A-Za-z0-9_-]+)?", o) for o in owners):
        print(__doc__)
        print("Нужно указать не менее двух участников, иначе независимого подтверждения не будет.")
        return 2
    raw = PATH.read_bytes().decode("utf-8")
    eol = "\r\n" if "\r\n" in raw else "\n"
    lines = []
    for line in raw.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            lines.append(line)
            continue
        path = stripped.split()[0]
        lines.append(f"{path.ljust(WIDTH)} {' '.join(owners)}")
    PATH.write_bytes((eol.join(lines) + eol).encode("utf-8"))
    print(f"Владельцы критических файлов: {' '.join(owners)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
