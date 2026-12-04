#!/usr/bin/env python3
"""Правки для лабораторной 6 (безопасно запускать повторно).

1. backend/app/main.py: адрес GET /version (версия и коммит работающего приложения).
2. backend/tests/test_service.py: тест этого адреса; quality-baseline.txt: TESTS_MIN +1;
   docs/TRACEABILITY.md: строка R25.
3. Dockerfile: версия и коммит сборки попадают в образ (ARG, ENV).
4. compose.yaml: передача APP_VERSION при сборке; срок токена берётся из окружения (по умолчанию 30).
5. Makefile: make image передаёт версию и коммит в сборку.
6. .github/CODEOWNERS и ci/critical-files.txt: каталог release/ и скрипты выпуска считаются критическими.
7. Makefile: цель release-check; .github/workflows/ci.yml: шаг release-check в job policy.
После запуска: make format, затем make verify.
"""

import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> tuple[str, str]:
    text = (ROOT / path).read_bytes().decode("utf-8")
    return text, ("\r\n" if "\r\n" in text else "\n")


def write(path: str, text: str) -> None:
    (ROOT / path).write_bytes(text.encode("utf-8"))


def patch_main() -> None:
    text, eol = read("backend/app/main.py")
    if "APP_VERSION" in text:
        print("main.py: /version уже есть")
        return
    anchor = '@app.get("/health")'
    if anchor not in text:
        raise SystemExit('main.py: не найден @app.get("/health")')
    block = eol.join(
        [
            'APP_VERSION = os.environ.get("APP_VERSION", "dev")',
            'GIT_SHA = os.environ.get("GIT_SHA", "unknown")',
            "",
            "",
            '@app.get("/version")',
            "def version():",
            '    """Версия работающего приложения: тег образа и коммит (Лаб. 6)."""',
            '    return {"version": APP_VERSION, "commit": GIT_SHA, "instance": INSTANCE_ID}',
            "",
            "",
            anchor,
        ]
    )
    write("backend/app/main.py", text.replace(anchor, block, 1))
    print("main.py: добавлен GET /version")


def patch_tests() -> bool:
    text, eol = read("backend/tests/test_service.py")
    if "test_version_endpoint_reports_build_info" in text:
        print("test_service.py: тест уже есть")
        return False
    addition = eol.join(
        [
            "",
            "",
            "def test_version_endpoint_reports_build_info(client, monkeypatch):",
            "    from app import main",
            "",
            '    monkeypatch.setattr(main, "APP_VERSION", "sha-test")',
            '    monkeypatch.setattr(main, "GIT_SHA", "abc123")',
            '    response = client.get("/version")',
            "    assert response.status_code == 200",
            "    assert response.json() == {",
            '        "version": "sha-test",',
            '        "commit": "abc123",',
            '        "instance": main.INSTANCE_ID,',
            "    }",
            "",
        ]
    )
    write("backend/tests/test_service.py", text.rstrip("\r\n") + eol + addition)
    print("test_service.py: добавлен тест /version")
    return True


def patch_baseline_and_traceability(test_added: bool) -> None:
    if test_added:
        text, _ = read("quality-baseline.txt")
        match = re.search(r"TESTS_MIN=(\d+)", text)
        if not match:
            raise SystemExit("quality-baseline.txt: нет TESTS_MIN")
        write("quality-baseline.txt", text.replace(match.group(0), f"TESTS_MIN={int(match.group(1)) + 1}", 1))
        print(f"quality-baseline.txt: TESTS_MIN={int(match.group(1)) + 1}")
    text, eol = read("docs/TRACEABILITY.md")
    if "| R25 |" not in text:
        row = "| R25 | Лаб. 6. Адрес /version показывает версию и коммит работающего приложения | test_service.py::test_version_endpoint_reports_build_info |"
        write("docs/TRACEABILITY.md", text.rstrip("\r\n") + eol + row + eol)
        print("TRACEABILITY.md: добавлена строка R25")


def replace_once(path: str, old: str, new: str, marker: str) -> None:
    text, eol = read(path)
    if marker in text:
        print(f"{path}: уже обновлён")
        return
    old_n, new_n = old.replace("\n", eol), new.replace("\n", eol)
    if old_n not in text:
        raise SystemExit(f"{path}: не найден фрагмент {old!r}")
    write(path, text.replace(old_n, new_n, 1))
    print(f"{path}: обновлён")


def patch_files() -> None:
    replace_once(
        "Dockerfile",
        "USER 10001:10001\n",
        "# Версия и коммит сборки: приложение показывает их на адресе /version\n"
        "ARG APP_VERSION=dev\nARG GIT_SHA=unknown\n"
        "ENV APP_VERSION=$APP_VERSION \\\n    GIT_SHA=$GIT_SHA\n\nUSER 10001:10001\n",
        "ARG APP_VERSION",
    )
    replace_once(
        "compose.yaml",
        '  ACCESS_TOKEN_EXPIRE_MINUTES: "30"\n',
        "  ACCESS_TOKEN_EXPIRE_MINUTES: ${ACCESS_TOKEN_EXPIRE_MINUTES:-30}\n",
        "ACCESS_TOKEN_EXPIRE_MINUTES:-30",
    )
    replace_once(
        "compose.yaml",
        "    build:\n      context: .\n      dockerfile: Dockerfile\n",
        "    build:\n      context: .\n      dockerfile: Dockerfile\n      args:\n        APP_VERSION: ${APP_VERSION}\n",
        "APP_VERSION: ${APP_VERSION}\n",
    )
    replace_once(
        "Makefile",
        "docker build -t music-store:$(APP_VERSION) --label",
        "docker build -t music-store:$(APP_VERSION) --build-arg APP_VERSION=$(APP_VERSION) --build-arg GIT_SHA=$(GIT_SHA) --label",
        "--build-arg APP_VERSION",
    )


def patch_owners() -> None:
    text, eol = read(".github/CODEOWNERS")
    if "/release/" not in text:
        owner = re.search(r"@\S+", text.split("/.github/", 1)[1]).group(0) if "/.github/" in text else "@Skilzarik"
        write(".github/CODEOWNERS", text.rstrip("\r\n") + eol + f"/release/{' ' * 27}{owner}" + eol)
        print("CODEOWNERS: добавлен /release/")
    text, eol = read("ci/critical-files.txt")
    if "release/*" not in text:
        write("ci/critical-files.txt", text.rstrip("\r\n") + eol + "release/*" + eol)
        print("critical-files.txt: добавлен release/*")


def patch_makefile_target() -> None:
    text, eol = read("Makefile")
    if "release-check:" in text:
        print("Makefile: release-check уже есть")
        return
    block = eol.join(
        [
            "",
            "release-check: ## Самопроверка скриптов выпуска на поддельном docker (без сервера)",
            "\tbash release/selftest.sh",
            "",
        ]
    )
    write("Makefile", text.rstrip("\r\n") + eol + block)
    print("Makefile: добавлена цель release-check")


def patch_ci_step() -> None:
    text, eol = read(".github/workflows/ci.yml")
    if "make release-check" in text:
        print("ci.yml: шаг release-check уже есть")
        return
    anchor = "        run: bash ci/run.sh make policy"
    if anchor not in text:
        raise SystemExit("ci.yml: не найден шаг make policy")
    step = eol.join(
        [
            anchor,
            "      - name: Самопроверка скриптов выпуска (неверный тег, переменные, healthcheck, возврат)",
            "        run: bash ci/run.sh make release-check",
        ]
    )
    write(".github/workflows/ci.yml", text.replace(anchor, step, 1))
    print("ci.yml: добавлен шаг release-check")


if __name__ == "__main__":
    patch_main()
    patch_baseline_and_traceability(patch_tests())
    patch_files()
    patch_owners()
    patch_makefile_target()
    patch_ci_step()
