#!/usr/bin/env python3
"""Проверка работающего релиза в целевой среде (после развёртывания).

Выполняет основной пользовательский сценарий через настоящий адрес сервера:
служебный адрес, версия, регистрация, вход, каталог, продажа, изменение остатка.
Любая неудача завершает скрипт с кодом 1: выпуск при этом не считается успешным.
Данные теста помечены префиксом smoke- и удаляются командой cleanup-smoke.

Использование: smoke_test.py --base-url http://адрес:порт --expect-version sha-<коммит>
"""

import argparse
import json
import secrets
import sys
import time
import urllib.error
import urllib.request

PASSWORD = "Smoke-" + secrets.token_hex(8)


class SmokeError(Exception):
    pass


def call(base, method, path, body=None, token=None, timeout=15):
    """Возвращает (код, тело JSON, заголовки). HTTP-ошибки возвращаются как результат."""
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(base + path, data=data, method=method)
    if data is not None:
        request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw, code, headers = response.read(), response.status, response.headers
    except urllib.error.HTTPError as error:
        raw, code, headers = error.read(), error.code, error.headers
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        raise SmokeError(f"{method} {path}: сервер недоступен ({error})") from error
    try:
        payload = json.loads(raw) if raw else None
    except ValueError:
        payload = None
    return code, payload, headers


def expect(step, response, status):
    code, payload, headers = response
    if code != status:
        raise SmokeError(f"{step}: ожидался код {status}, получен {code}: {payload}")
    return payload, headers


def run(base, expected_version):
    stamp = f"{int(time.time())}-{secrets.token_hex(3)}"
    results = []

    def done(message):
        results.append(message)
        print(f"  [ok]  {message}")

    payload, _ = expect("служебный адрес /health", call(base, "GET", "/health"), 200)
    if payload.get("status") != "ok":
        raise SmokeError(f"/health: {payload}")
    done("/health отвечает 200, база данных подключена")

    seen = set()
    for _ in range(12):
        payload, headers = expect("версия /version", call(base, "GET", "/version"), 200)
        if payload.get("version") != expected_version:
            raise SmokeError(f"работает версия '{payload.get('version')}', ожидалась '{expected_version}'")
        seen.add(headers.get("X-Instance-ID", "?"))
    done(f"/version: все ответы {expected_version} (экземпляры: {', '.join(sorted(seen))})")

    username = f"smoke-{stamp}"
    expect("регистрация", call(base, "POST", "/auth/register",
                               {"username": username, "password": PASSWORD, "role": "admin"}), 200)
    payload, _ = expect("вход", call(base, "POST", "/auth/login",
                                     {"username": username, "password": PASSWORD}), 200)
    token = payload["access_token"]
    done("регистрация и вход выполнены")

    payload, _ = expect("профиль /auth/me", call(base, "GET", "/auth/me", token=token), 200)
    if payload.get("username") != username:
        raise SmokeError(f"/auth/me вернул другого пользователя: {payload}")
    done("токен принимается (/auth/me)")

    musician, _ = expect("создание исполнителя", call(
        base, "POST", "/musicians/", {"name": f"smoke-{stamp}", "genre": "Test"}, token), 201)
    disc, _ = expect("создание диска", call(
        base, "POST", "/discs/",
        {"title": f"smoke-{stamp}", "musician_id": musician["id"], "price": 9.99, "stock": 3}, token), 201)
    done("исполнитель и диск созданы")

    sale, _ = expect("продажа", call(
        base, "POST", "/sales/", {"disc_id": disc["id"], "quantity": 2}, token), 201)
    if abs(sale["total_price"] - 19.98) > 0.001:
        raise SmokeError(f"неверная сумма продажи: {sale['total_price']}")
    discs, _ = expect("список дисков", call(base, "GET", "/discs/", token=token), 200)
    stock = next((d["stock"] for d in discs if d["id"] == disc["id"]), None)
    if stock != 1:
        raise SmokeError(f"остаток после продажи {stock}, ожидался 1")
    done("продажа оформлена, остаток уменьшился (3 -> 1)")

    expect("продажа сверх остатка", call(
        base, "POST", "/sales/", {"disc_id": disc["id"], "quantity": 5}, token), 400)
    done("продажа сверх остатка отклоняется")
    return len(results)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--expect-version", required=True)
    args = parser.parse_args()
    base = args.base_url.rstrip("/")
    print(f"Смок-тест релиза: {base}, ожидаемая версия {args.expect_version}")
    try:
        count = run(base, args.expect_version)
    except SmokeError as error:
        print(f"  [FAIL] {error}")
        print("СМОК-ТЕСТ НЕ ПРОЙДЕН: выпуск не принимается")
        return 1
    print(f"Смок-тест пройден ({count} проверок)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
