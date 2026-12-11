#!/usr/bin/env python3
"""Сохраняет версию и состояние приложения до и после выпуска."""

import argparse
import json
from datetime import datetime, timezone

from smoke_test import SmokeError, call


def probe(base, path, fields):
    try:
        status, payload, _ = call(base, "GET", path, timeout=5)
    except SmokeError:
        return {"http_status": None, "reachable": False}
    result = {"http_status": status}
    if isinstance(payload, dict):
        result.update({field: payload[field] for field in fields if field in payload})
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", required=True)
    args = parser.parse_args()
    base = args.base_url.rstrip("/")
    result = {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "health": probe(base, "/health", ("status", "database")),
        "version": probe(base, "/version", ("version", "commit", "instance")),
    }
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
