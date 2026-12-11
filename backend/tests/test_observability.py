"""Проверки телеметрии и сигналов, используемых для диагностики ЛР № 8."""

import json
from uuid import UUID

import pytest
from fastapi.testclient import TestClient
from prometheus_client.parser import text_string_to_metric_families

from app.database import get_db
from app.main import app
from app.observability import logger


def metric(client, name, **labels):
    response = client.get("/metrics")
    assert response.status_code == 200
    assert response.headers["content-type"].startswith("text/plain")
    for family in text_string_to_metric_families(response.text):
        for sample in family.samples:
            if sample.name == name and sample.labels == labels:
                return sample.value
    raise AssertionError(f"Не найдена метрика {name}{labels}")


@pytest.mark.unit
def test_database_failure_has_safe_diagnostics(monkeypatch, caplog):
    marker = "private-db-connection-details"

    def unavailable():
        raise RuntimeError(marker)

    monkeypatch.setattr("app.main.SessionLocal", unavailable)
    monkeypatch.setattr(logger, "propagate", True)
    with TestClient(app) as client:
        reply = client.get(
            "/health",
            params={"token": marker},
            headers={"Authorization": f"Bearer {marker}", "X-Request-ID": marker},
        )
        assert reply.status_code == 503
        assert marker not in reply.text
        request_id = reply.headers["X-Request-ID"]
        assert UUID(request_id).hex == request_id
        assert metric(client, "music_store_database_ready") == 0
        assert metric(client, "music_store_http_errors_total", route="/health", status="503") >= 1
    records = {r.getMessage() for r in caplog.records if r.name == logger.name}
    (record,) = records
    assert marker not in record
    entry = json.loads(record)
    assert entry["event"] == "database_unavailable"
    assert entry["route"] == "/health"
    assert entry["status"] == 503
    assert entry["level"] == "ERROR"
    assert entry["request_id"] == request_id


@pytest.mark.unit
def test_unexpected_error_does_not_expose_exception(monkeypatch, caplog):
    marker = "private-error-details"

    def broken():
        raise RuntimeError(marker)

    monkeypatch.setitem(app.dependency_overrides, get_db, broken)
    monkeypatch.setattr(logger, "propagate", True)
    with TestClient(app) as client:
        response = client.get("/discs/")
    assert response.status_code == 500
    assert response.json() == {"detail": "Internal server error"}
    assert marker not in caplog.text
    log = next(json.loads(r.getMessage()) for r in caplog.records if r.name == logger.name)
    assert log["request_id"] == response.headers["X-Request-ID"]
    assert log["route"] == "/discs/"


@pytest.mark.integration
def test_route_template_and_committed_sales_metrics(
    client, admin_headers, disc, caplog, monkeypatch
):
    monkeypatch.setattr(logger, "propagate", True)
    assert client.get("/health").status_code == 200
    assert metric(client, "music_store_database_ready") == 1
    restock = client.post(
        f"/discs/{disc['id']}/restock", json={"quantity": 1}, headers=admin_headers
    )
    assert restock.status_code == 200
    assert (
        metric(
            client,
            "music_store_http_requests_total",
            method="POST",
            route="/discs/{disc_id}/restock",
            status="200",
        )
        >= 1
    )
    assert (
        metric(
            client,
            "music_store_http_request_duration_seconds_count",
            route="/discs/{disc_id}/restock",
        )
        >= 1
    )
    assert any(
        json.loads(r.getMessage())["route"] == "/discs/{disc_id}/restock"
        for r in caplog.records
        if r.name == logger.name
    )
    before = metric(client, "music_store_sales_total")
    for quantity, status in ((1, 201), (100, 400)):
        sale = {"disc_id": disc["id"], "quantity": quantity}
        assert client.post("/sales/", json=sale, headers=admin_headers).status_code == status
    assert metric(client, "music_store_sales_total") == before + 1
