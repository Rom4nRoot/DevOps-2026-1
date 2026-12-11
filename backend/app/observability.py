import json
import logging
from datetime import datetime, timezone
from time import perf_counter
from uuid import uuid4

from prometheus_client import Counter, Gauge, Histogram
from starlette.datastructures import MutableHeaders
from starlette.responses import JSONResponse
from starlette.types import ASGIApp, Message, Receive, Scope, Send

REQUESTS = Counter(
    "music_store_http_requests", "Completed HTTP requests.", ("method", "route", "status")
)
ERRORS = Counter(
    "music_store_http_errors", "HTTP responses with a 4xx or 5xx status.", ("route", "status")
)
DURATION = Histogram(
    "music_store_http_request_duration_seconds", "Time to produce an HTTP response.", ("route",)
)
DATABASE_READY = Gauge("music_store_database_ready", "Result of the last database health check.")
SALES = Counter("music_store_sales", "Sales committed to the database.")

logger = logging.getLogger("music_store.http")
logger.setLevel(logging.INFO)
logger.addHandler(logging.StreamHandler())
logger.propagate = False

METHODS = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE", "CONNECT"}


class ObserveRequests:
    def __init__(self, app: ASGIApp, instance_id: str) -> None:
        self.app = app
        self.instance_id = instance_id

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        request_id = uuid4().hex
        start = perf_counter()
        status = None

        async def send_response(message: Message) -> None:
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
                headers = MutableHeaders(scope=message)
                headers["X-Request-ID"] = request_id
                headers["X-Instance-ID"] = self.instance_id
            await send(message)

        try:
            await self.app(scope, receive, send_response)
        except Exception:
            if status is not None:
                status = 500
                raise RuntimeError("HTTP response interrupted") from None
            response = JSONResponse({"detail": "Internal server error"}, status_code=500)
            await response(scope, receive, send_response)
        finally:
            route = getattr(scope.get("route"), "path", None) or "__unmatched__"
            if status is not None and route != "/metrics":
                duration = perf_counter() - start
                method = scope["method"] if scope["method"] in METHODS else "OTHER"
                REQUESTS.labels(method, route, str(status)).inc()
                DURATION.labels(route).observe(duration)
                if status >= 400:
                    ERRORS.labels(route, str(status)).inc()
                level = logging.ERROR if status >= 500 else logging.INFO
                dependency = scope.get("state", {}).get("failed_dependency")
                record = {
                    "timestamp": datetime.now(timezone.utc).isoformat(),
                    "level": logging.getLevelName(level),
                    "event": "database_unavailable" if dependency == "database" else "http_request",
                    "request_id": request_id,
                    "instance": self.instance_id,
                    "method": method,
                    "route": route,
                    "status": status,
                    "result": "error" if status >= 400 else "success",
                    "duration_ms": round(duration * 1000, 2),
                }
                # Only log fixed fields: no exception strings, raw URLs, headers or bodies.
                logger.log(level, json.dumps(record))
