#!/usr/bin/env python3
"""Требования к инфраструктурному коду (CONTRIBUTING.md, раздел 2б). Входит в make policy и make infra-lint.

Проверяет без запуска Ansible:
 - секреты: нет открытых паролей и ключей; vault.yml только в зашифрованном виде;
 - лишние порты: правила файрвола только из разрешённого списка и только с ограничением источника;
 - минимальные права: нет работы от root, вход root и по паролю запрещён шаблоном sshd;
 - необъяснимые команды: shell/command/raw/script только с комментарием "# justified:" и changed_when;
 - секретные шаблоны выполняются с no_log;
 - повторяемость: зафиксированы версии Ansible и коллекций, исключения анализатора запрещены;
 - не менее двух окружений.
"""

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
INFRA = ROOT / "infra"
ALLOWED_PORTS = {22, 80, 443, 8080}
SECRET_NAME = re.compile(r"(password|passwd|secret|token|private_key|api_key)", re.I)
SAFE_NAME = re.compile(r"(_lock|public_keys?|_file|_path|_minutes|_seconds|_ttl)$", re.I)
SHELL_MODULE = re.compile(r"^\s*(?:ansible\.builtin\.)?(shell|command|raw|script):")
errors: list[str] = []


def fail(message: str) -> None:
    errors.append(message)


def rel(path: Path) -> str:
    return str(path.relative_to(ROOT))


def infra_files(*patterns: str):
    skip = {"venv", "collections"}
    for pattern in patterns:
        for path in sorted(INFRA.rglob(pattern)):
            if path.is_file() and not skip & set(path.relative_to(INFRA).parts):
                yield path


def check_structure() -> None:
    envs = [p for p in (INFRA / "inventories").glob("*") if p.is_dir()]
    if len(envs) < 2:
        fail("Нужно не менее двух окружений в infra/inventories/")
    for env in envs:
        for required in ("hosts.yml", "group_vars/all/vars.yml"):
            if not (env / required).exists():
                fail(f"{rel(env)}: нет {required}")
        if not list((env / "host_vars").glob("*.yml")):
            fail(f"{rel(env)}: нет узловых параметров (host_vars)")
    config = (INFRA / "ansible.cfg").read_text(encoding="utf-8")
    if not re.search(r"^host_key_checking\s*=\s*True", config, re.M | re.I):
        fail("ansible.cfg: проверка ключей хоста SSH должна быть включена")
    lint = yaml.safe_load((INFRA / ".ansible-lint").read_text(encoding="utf-8")) or {}
    if lint.get("skip_list") or lint.get("warn_list"):
        fail(".ansible-lint: исключения анализатора (skip_list, warn_list) запрещены без обоснования")


def check_vault() -> None:
    for env in (INFRA / "inventories").glob("*"):
        vault = env / "group_vars" / "all" / "vault.yml"
        if vault.exists() and not vault.read_text(encoding="utf-8").startswith("$ANSIBLE_VAULT;"):
            fail(f"{rel(vault)}: файл с секретами не зашифрован (ansible-vault)")
        example = env / "group_vars" / "all" / "vault.example.yml"
        if example.exists():
            for line in example.read_text(encoding="utf-8").splitlines():
                match = re.match(r"^(vault_\w+):\s*(.*)$", line)
                if match and match.group(2).strip() != "CHANGE_ME":
                    fail(f"{rel(example)}: образец должен содержать только CHANGE_ME ({match.group(1)})")


def check_plaintext_secrets() -> None:
    for path in infra_files("*.yml", "*.yaml", "*.j2"):
        text = path.read_text(encoding="utf-8")
        if text.startswith("$ANSIBLE_VAULT;"):
            continue
        if re.search(r"BEGIN [A-Z ]*PRIVATE KEY", text):
            fail(f"{rel(path)}: закрытый ключ в репозитории")
        for number, line in enumerate(text.splitlines(), 1):
            match = re.match(r"^\s*-?\s*([A-Za-z_][\w-]*)\s*[:=]\s*(.*)$", line)
            if not match or not SECRET_NAME.search(match.group(1)) or SAFE_NAME.search(match.group(1)):
                continue
            value = match.group(2).strip().strip("'\"")
            if value and "{{" not in value and value not in ("CHANGE_ME", "true", "false"):
                fail(f"{rel(path)}:{number}: секрет в открытом виде ({match.group(1)}); используйте vault")


def tasks_in(items):
    for item in items or []:
        if not isinstance(item, dict):
            continue
        for key in ("block", "rescue", "always"):
            if key in item:
                yield from tasks_in(item[key])
        if any(k in item for k in ("block",)) and "name" not in item:
            continue
        yield item


def check_tasks() -> None:
    files = list(infra_files("*.yml")) 
    task_files = [p for p in files if "tasks" in p.parts or "handlers" in p.parts or p.name in ("site.yml", "verify.yml")]
    for path in task_files:
        data = yaml.safe_load(path.read_text(encoding="utf-8")) or []
        plays = data if (path.name in ("site.yml", "verify.yml")) else [{"tasks": data}]
        for play in plays:
            for task in tasks_in(play.get("tasks")) if isinstance(play, dict) else []:
                if "block" in task:
                    continue
                if "name" not in task:
                    fail(f"{rel(path)}: задача без имени ({[k for k in task][:2]})")
                template_src = ""
                for module in ("ansible.builtin.template", "ansible.builtin.copy", "template", "copy"):
                    if isinstance(task.get(module), dict):
                        template_src = str(task[module].get("src", ""))
                if re.search(r"(env|secret)", template_src, re.I) and not task.get("no_log"):
                    fail(f"{rel(path)}: задача '{task.get('name')}' с секретами должна иметь no_log: true")

        lines = path.read_text(encoding="utf-8").splitlines()
        for index, line in enumerate(lines):
            if not SHELL_MODULE.match(line):
                continue
            start = index
            while start > 0 and not re.match(r"^\s*- name:", lines[start]):
                start -= 1
            # ключ модуля стоит на уровне name задачи; параметры модулей (например shell у user) не считаются
            if len(line) - len(line.lstrip()) != len(lines[start]) - len(lines[start].lstrip()) + 2:
                continue
            end = index + 1
            while end < len(lines) and not re.match(r"^\s*- name:", lines[end]):
                end += 1
            block = "\n".join(lines[start:end])
            before = "\n".join(lines[max(start - 3, 0): index + 1])
            if "# justified:" not in before:
                fail(f"{rel(path)}:{index + 1}: команда shell/command без обоснования ('# justified: <причина>')")
            if "changed_when" not in block and "creates:" not in block and "removes:" not in block:
                fail(f"{rel(path)}:{index + 1}: команда без changed_when/creates (результат не повторяем)")


def check_firewall_and_users() -> None:
    for vars_file in (INFRA / "inventories").glob("*/group_vars/all/vars.yml"):
        data = yaml.safe_load(vars_file.read_text(encoding="utf-8")) or {}
        rules = data.get("firewall_rules") or []
        if not any(int(r.get("port", 0)) == 22 for r in rules):
            fail(f"{rel(vars_file)}: нет правила для SSH (порт 22)")
        for rule in rules:
            port = int(rule.get("port", 0))
            if port not in ALLOWED_PORTS:
                fail(f"{rel(vars_file)}: лишний открытый порт {port} (разрешены {sorted(ALLOWED_PORTS)})")
            if str(rule.get("from", "any")) in ("any", "0.0.0.0/0", "Anywhere"):
                fail(f"{rel(vars_file)}: порт {port} открыт для всех адресов, укажите from")
        if str(data.get("ansible_user", "")) == "root":
            fail(f"{rel(vars_file)}: подключение под root запрещено")
    for host_file in (INFRA / "inventories").glob("*/host_vars/*.yml"):
        if str((yaml.safe_load(host_file.read_text(encoding="utf-8")) or {}).get("ansible_user", "")) == "root":
            fail(f"{rel(host_file)}: подключение под root запрещено")
    sshd = INFRA / "roles" / "base" / "templates" / "sshd_hardening.conf.j2"
    text = sshd.read_text(encoding="utf-8") if sshd.exists() else ""
    for required in ("PermitRootLogin no", "PasswordAuthentication no"):
        if required not in text:
            fail(f"sshd_hardening.conf.j2: нет обязательной настройки '{required}'")


def check_pins() -> None:
    req = INFRA / "requirements.txt"
    if not req.exists():
        fail("infra/requirements.txt отсутствует: выполните make infra-lock")
    else:
        for number, line in enumerate(req.read_text(encoding="utf-8").splitlines(), 1):
            line = line.strip()
            if line and not line.startswith("#") and not re.match(r"^[A-Za-z0-9_.\-\[\]]+==[^=<>~!\s;]+", line):
                fail(f"infra/requirements.txt:{number}: версия не зафиксирована точно: {line}")
    lock = INFRA / "requirements.lock.yml"
    if not lock.exists():
        fail("infra/requirements.lock.yml отсутствует: выполните make infra-lock")
    else:
        for item in (yaml.safe_load(lock.read_text(encoding="utf-8")) or {}).get("collections", []):
            if not re.fullmatch(r"\d+(\.\d+)*", str(item.get("version", ""))):
                fail(f"requirements.lock.yml: коллекция {item.get('name')} без точной версии")


def main() -> int:
    for check in (check_structure, check_vault, check_plaintext_secrets, check_tasks, check_firewall_and_users, check_pins):
        check()
    if errors:
        print("infra-policy: НАРУШЕНИЯ")
        for message in errors:
            print(f"  - {message}")
        return 1
    print("infra-policy: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
