#!/usr/bin/env python3
"""Подключает инфраструктурный код (Лаб. 7) к проекту (безопасно запускать повторно).

1. Makefile: цели infra-* (Ansible).
2. scripts/check_policy.py: проверка инфраструктурной политики входит в make policy.
3. CONTRIBUTING.md: раздел о требованиях к инфраструктурному коду.
4. .github/CODEOWNERS и ci/critical-files.txt: infra/ и скрипты проверки считаются критическими.
5. .gitignore и .dockerignore: каталоги, которые не должны попадать в git и образ.
После запуска: make infra-lock, затем make verify.
"""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> tuple[str, str]:
    text = (ROOT / path).read_bytes().decode("utf-8")
    return text, ("\r\n" if "\r\n" in text else "\n")


def write(path: str, text: str) -> None:
    (ROOT / path).write_bytes(text.encode("utf-8"))


MAKE_BLOCK = """

# ---------- Лаб. 7: инфраструктура как код (Ansible) ----------
.PHONY: infra-lock infra-deps infra-lint infra-check infra-apply infra-bootstrap infra-verify \\
        infra-idempotence infra-vault-init infra-vault-edit infra-vault-view
INFRA := infra
INFRA_ENV ?= staging
INFRA_PLAY = cd $(INFRA) && INFRA_ENV=$(INFRA_ENV) venv/bin/ansible-playbook -i inventories/$(INFRA_ENV)/hosts.yml

infra-lock: ## Зафиксировать версии Ansible и коллекций (infra/requirements*.txt, *.lock.yml)
    PYTHON=$(PYTHON) bash $(INFRA)/scripts/lock.sh

infra-deps: ## Поставить Ansible в infra/venv (версии из lock-файлов)
    [ -f $(INFRA)/requirements.txt ] || PYTHON=$(PYTHON) bash $(INFRA)/scripts/lock.sh
    [ -x $(INFRA)/venv/bin/python ] || $(PYTHON) -m venv $(INFRA)/venv
    $(INFRA)/venv/bin/pip install -q -r $(INFRA)/requirements.txt
    cd $(INFRA) && venv/bin/ansible-galaxy collection install -r requirements.lock.yml -p collections

infra-lint: ## Проверка кода инфраструктуры: yamllint, ansible-lint, синтаксис, политика
    cd $(INFRA) && venv/bin/yamllint -c .yamllint .
    cd $(INFRA) && venv/bin/ansible-lint
    cd $(INFRA) && venv/bin/ansible-playbook -i 'localhost,' -c local --syntax-check site.yml
    $(INFRA)/venv/bin/python scripts/check_infra_policy.py

infra-check: ## Показать, что изменится на узлах (INFRA_ENV=staging|production), ничего не меняя
    $(INFRA_PLAY) site.yml --check --diff $(ARGS)

infra-apply: ## Привести узлы к требуемому состоянию
    $(INFRA_PLAY) site.yml $(ARGS)

infra-bootstrap: ## Первая настройка чистой машины от администратора с паролем sudo (aurora)
    $(INFRA_PLAY) site.yml -e ansible_user=aurora --ask-become-pass $(ARGS)

infra-verify: ## Проверка состояния и доступности приложения без изменений
    $(INFRA_PLAY) playbooks/verify.yml $(ARGS)

infra-idempotence: ## Повторный запуск не должен ничего менять (changed=0)
    bash $(INFRA)/scripts/idempotence.sh $(INFRA_ENV) $(ARGS)

infra-vault-init: ## Создать зашифрованные секреты окружения (случайные пароли)
    INFRA_ENV=$(INFRA_ENV) bash $(INFRA)/scripts/vault_init.sh $(INFRA_ENV)

infra-vault-edit: ## Изменить зашифрованные секреты окружения
    cd $(INFRA) && INFRA_ENV=$(INFRA_ENV) venv/bin/ansible-vault edit inventories/$(INFRA_ENV)/group_vars/all/vault.yml

infra-vault-view: ## Показать зашифрованные секреты окружения
    cd $(INFRA) && INFRA_ENV=$(INFRA_ENV) venv/bin/ansible-vault view inventories/$(INFRA_ENV)/group_vars/all/vault.yml
"""


def patch_makefile() -> None:
    text, eol = read("Makefile")
    if "infra-apply:" in text:
        print("Makefile: цели infra-* уже есть")
        return
    head, rest = MAKE_BLOCK.split("infra-lock: ##", 1)
    rest = "infra-lock: ##" + rest
    rest = "\n".join(("\t" + ln[4:]) if ln.startswith("    ") else ln for ln in rest.split("\n"))
    block = (head + rest).replace("\n", eol)
    write("Makefile", text.rstrip("\r\n") + eol + block)
    print("Makefile: добавлены цели infra-*")


def patch_policy() -> None:
    text, eol = read("scripts/check_policy.py")
    if "check_infra_policy" in text:
        print("check_policy.py: проверка инфраструктуры уже подключена")
        return
    func = '''def check_infra_policy() -> None:
    script = ROOT / "scripts" / "check_infra_policy.py"
    if not (ROOT / "infra").exists() or not script.exists():
        return
    result = subprocess.run([sys.executable, str(script)], capture_output=True, text=True, check=False)
    if result.returncode != 0:
        for line in result.stdout.splitlines()[1:]:
            fail("infra: " + line.strip().lstrip("- ").strip())


'''.replace("\n", eol)
    if "def main() -> int:" not in text or "        check_cd_pipeline,\n".replace("\n", eol) not in text:
        raise SystemExit("check_policy.py: не найдены ожидаемые фрагменты (нужна версия из лаб. 6)")
    text = text.replace("def main() -> int:", func + "def main() -> int:", 1)
    text = text.replace("        check_cd_pipeline,\n".replace("\n", eol), ("        check_cd_pipeline,\n        check_infra_policy,\n").replace("\n", eol), 1)
    write("scripts/check_policy.py", text)
    print("check_policy.py: проверка инфраструктуры подключена")


def patch_contributing() -> None:
    text, eol = read("CONTRIBUTING.md")
    if "2б. Инфраструктурный код" in text:
        print("CONTRIBUTING.md: раздел уже есть")
        return
    marker = "## 3. Стиль коммитов"
    if marker not in text:
        raise SystemExit("CONTRIBUTING.md: не найден раздел '## 3. Стиль коммитов'")
    section = """## 2б. Инфраструктурный код (Лаб. 7)

Каталог `infra/` (Ansible). Описание: [docs/INFRA.md](docs/INFRA.md). Проверяется `make infra-lint` и `make policy`.

**Требования:**

- секреты только в зашифрованном `vault.yml` (ansible-vault); пароль хранилища, ключи и токены в репозиторий не попадают;
- только необходимые порты: правила файрвола перечислены в `inventories/*/group_vars/all/vars.yml`, каждое с ограничением источника;
- минимальные права: вход root и по паролю запрещён, работа под root запрещена, секретные файлы с правами 0600;
- команды `shell`, `command`, `raw`, `script` допускаются только с комментарием `# justified:` и `changed_when`;
  изменения делаются модулями Ansible;
- повторяемость: версии Ansible и коллекций зафиксированы (`make infra-lock`), повторный запуск ничего не меняет
  (`make infra-idempotence`), исключения `ansible-lint` запрещены без обоснования.

**Критические файлы приёмки:** `infra/roles/`, шаблоны, `infra/inventories/` (включая `vault.yml`),
`infra/ansible.cfg`, `infra/.ansible-lint`, `scripts/check_infra_policy.py`, `.github/workflows/infra.yml`.
Их изменения согласует другой участник (CODEOWNERS).

---

""".replace("\n", eol)
    write("CONTRIBUTING.md", text.replace(marker, section + marker, 1))
    print("CONTRIBUTING.md: добавлен раздел 2б")


def patch_owners_and_critical() -> None:
    text, eol = read(".github/CODEOWNERS")
    if "/infra/" not in text:
        line = next((ln for ln in text.splitlines() if ln.strip().startswith("/.github/")), "")
        owners = " ".join(re.findall(r"@\S+", line)) or "@Rom4nRoot"
        extra = eol.join(f"{path.ljust(36)} {owners}" for path in ("/infra/", "/scripts/check_infra_policy.py"))
        write(".github/CODEOWNERS", text.rstrip("\r\n") + eol + extra + eol)
        print("CODEOWNERS: добавлен /infra/")
    text, eol = read("ci/critical-files.txt")
    if "infra/*" not in text:
        write("ci/critical-files.txt", text.rstrip("\r\n") + eol + "infra/*" + eol + "scripts/check_infra_policy.py" + eol)
        print("critical-files.txt: добавлен infra/*")


def patch_ignores() -> None:
    for name, title, items in (
        (".gitignore", "# Лаб. 7: окружение Ansible", ["infra/venv/", "infra/collections/", "*.retry"]),
        (".dockerignore", "# Лаб. 7: инфраструктурный код не нужен образу", ["infra"]),
    ):
        text, eol = read(name)
        present = {ln.strip() for ln in text.splitlines()}
        missing = [i for i in items if i not in present]
        if missing:
            write(name, text.rstrip("\r\n") + eol + eol + title + eol + eol.join(missing) + eol)
            print(f"{name}: добавлено {', '.join(missing)}")


if __name__ == "__main__":
    patch_makefile()
    patch_policy()
    patch_contributing()
    patch_owners_and_critical()
    patch_ignores()
