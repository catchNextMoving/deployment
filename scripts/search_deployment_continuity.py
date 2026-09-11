#!/usr/bin/env python3
"""Run an authenticated chart-search probe across a Blue/Green deployment."""

from __future__ import annotations

import argparse
import http.cookies
import json
import math
import os
import re
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable


TERMINAL_STATUSES = {"SUCCEEDED", "FAILED", "NEEDS_INPUT", "IMAGE_REPLACEMENT_REQUIRED", "CANCELLED"}
ALLOWED_BASE_URLS = {
    "https://catchnexttrading.com",
    "http://127.0.0.1:18080",
}


class ProbeError(RuntimeError):
    pass


class NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        return None


def validate_base_url(base_url: str) -> str:
    normalized = base_url.rstrip("/")
    parsed = urllib.parse.urlsplit(normalized)
    if (
        normalized not in ALLOWED_BASE_URLS
        or parsed.username is not None
        or parsed.password is not None
        or parsed.path
        or parsed.query
        or parsed.fragment
    ):
        allowed = ", ".join(sorted(ALLOWED_BASE_URLS))
        raise ProbeError(f"--base-url must be one of: {allowed}")
    return normalized


@dataclass(frozen=True)
class SseEvent:
    name: str
    data: Any
    event_id: str | None
    received_at: float
    connection: int


class SseParser:
    def __init__(self) -> None:
        self.event_name = "message"
        self.data_lines: list[str] = []
        self.event_id: str | None = None
        self.retry_millis: int | None = None

    def feed(self, line: str) -> tuple[str, str, str | None] | None:
        if line == "":
            if not self.data_lines:
                self.event_name = "message"
                return None
            event = (self.event_name, "\n".join(self.data_lines), self.event_id)
            self.event_name = "message"
            self.data_lines = []
            return event
        if line.startswith(":"):
            return None
        field_name, separator, value = line.partition(":")
        if separator and value.startswith(" "):
            value = value[1:]
        if field_name == "event":
            self.event_name = value
        elif field_name == "data":
            self.data_lines.append(value)
        elif field_name == "id" and "\x00" not in value:
            self.event_id = value
        elif field_name == "retry" and value.isdigit():
            self.retry_millis = int(value)
        return None


def encode_multipart(parts: list[tuple[str, bytes, str, str | None]]) -> tuple[bytes, str]:
    boundary = f"----catchnext-{uuid.uuid4().hex}"
    body = bytearray()
    for name, value, content_type, filename in parts:
        body.extend(f"--{boundary}\r\n".encode())
        disposition = f'Content-Disposition: form-data; name="{name}"'
        if filename is not None:
            disposition += f'; filename="{filename}"'
        body.extend(f"{disposition}\r\n".encode())
        body.extend(f"Content-Type: {content_type}\r\n\r\n".encode())
        body.extend(value)
        body.extend(b"\r\n")
    body.extend(f"--{boundary}--\r\n".encode())
    return bytes(body), f"multipart/form-data; boundary={boundary}"


def generate_chart_fixture(path: Path, width: int = 1280, height: int = 720) -> None:
    pixels = bytearray([248, 250, 252] * width * height)

    def pixel(x: int, y: int, color: tuple[int, int, int]) -> None:
        if 0 <= x < width and 0 <= y < height:
            offset = (y * width + x) * 3
            pixels[offset:offset + 3] = bytes(color)

    def line(x0: int, y0: int, x1: int, y1: int, color: tuple[int, int, int]) -> None:
        dx = abs(x1 - x0)
        sx = 1 if x0 < x1 else -1
        dy = -abs(y1 - y0)
        sy = 1 if y0 < y1 else -1
        error = dx + dy
        while True:
            pixel(x0, y0, color)
            if x0 == x1 and y0 == y1:
                break
            twice = 2 * error
            if twice >= dy:
                error += dy
                x0 += sx
            if twice <= dx:
                error += dx
                y0 += sy

    def rectangle(x0: int, y0: int, x1: int, y1: int, color: tuple[int, int, int]) -> None:
        for y in range(max(0, y0), min(height, y1 + 1)):
            for x in range(max(0, x0), min(width, x1 + 1)):
                pixel(x, y, color)

    chart_left, chart_top, chart_right, chart_bottom = 70, 70, width - 50, height - 70
    grid = (222, 228, 236)
    axis = (100, 116, 139)
    for index in range(7):
        y = chart_top + index * (chart_bottom - chart_top) // 6
        line(chart_left, y, chart_right, y, grid)
    for index in range(11):
        x = chart_left + index * (chart_right - chart_left) // 10
        line(x, chart_top, x, chart_bottom, grid)
    line(chart_left, chart_top, chart_left, chart_bottom, axis)
    line(chart_left, chart_bottom, chart_right, chart_bottom, axis)

    candle_count = 64
    step = (chart_right - chart_left - 30) / candle_count
    previous_close = 100.0
    prices: list[tuple[float, float, float, float]] = []
    for index in range(candle_count):
        drift = 0.18 + 1.8 * math.sin(index / 5.2) + 0.8 * math.sin(index / 2.1)
        open_price = previous_close
        close_price = open_price + drift
        high = max(open_price, close_price) + 1.1 + 0.5 * math.sin(index / 3.0) ** 2
        low = min(open_price, close_price) - 1.0 - 0.6 * math.cos(index / 4.0) ** 2
        prices.append((open_price, high, low, close_price))
        previous_close = close_price
    minimum = min(item[2] for item in prices) - 1
    maximum = max(item[1] for item in prices) + 1

    def price_y(value: float) -> int:
        ratio = (value - minimum) / (maximum - minimum)
        return int(chart_bottom - ratio * (chart_bottom - chart_top))

    for index, (open_price, high, low, close_price) in enumerate(prices):
        center = int(chart_left + 20 + index * step)
        color = (16, 185, 129) if close_price >= open_price else (239, 68, 68)
        line(center, price_y(high), center, price_y(low), color)
        top = min(price_y(open_price), price_y(close_price))
        bottom = max(price_y(open_price), price_y(close_price))
        rectangle(center - 4, top, center + 4, max(top + 2, bottom), color)

    raw = bytearray()
    row_bytes = width * 3
    for y in range(height):
        raw.append(0)
        start = y * row_bytes
        raw.extend(pixels[start:start + row_bytes])

    def chunk(name: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + name + data + struct.pack(">I", zlib.crc32(name + data))

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    path.write_bytes(png)


class ApiClient:
    def __init__(self, base_url: str, session_value: str, timeout: float) -> None:
        self.base_url = validate_base_url(base_url)
        self.session_cookie = (
            session_value if session_value.startswith("WEASEL_SESSION=")
            else f"WEASEL_SESSION={session_value}"
        )
        self.csrf_cookie_value: str | None = None
        self.csrf_header_value: str | None = None
        self.timeout = timeout
        self.ssl_context = ssl.create_default_context()
        self.opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            NoRedirectHandler(),
            urllib.request.HTTPSHandler(context=self.ssl_context),
        )

    def open(self, request: urllib.request.Request, timeout: float):
        return self.opener.open(request, timeout=timeout)

    def bootstrap_csrf(self) -> None:
        _, _, headers = self.request("GET", "/api/v1/public/ping")
        set_cookie = next(
            (value for name, value in headers.items() if name.lower() == "set-cookie"),
            None,
        )
        if not set_cookie:
            raise ProbeError("CSRF bootstrap did not return a Set-Cookie header")
        cookies = http.cookies.SimpleCookie()
        cookies.load(set_cookie)
        morsel = cookies.get("XSRF-TOKEN")
        if morsel is None or not morsel.value:
            raise ProbeError("CSRF bootstrap did not return an XSRF-TOKEN cookie")
        self.csrf_cookie_value = morsel.value
        self.csrf_header_value = urllib.parse.unquote(morsel.value)

    def request_headers(self, method: str) -> dict[str, str]:
        cookies = [self.session_cookie]
        headers = {"Accept": "application/json"}
        if self.csrf_cookie_value is not None:
            cookies.append(f"XSRF-TOKEN={self.csrf_cookie_value}")
        if method.upper() in {"DELETE", "PATCH", "POST", "PUT"}:
            if self.csrf_header_value is None:
                raise ProbeError("CSRF token was not initialized before an unsafe request")
            headers["X-XSRF-TOKEN"] = self.csrf_header_value
        headers["Cookie"] = "; ".join(cookies)
        return headers

    def request(
        self,
        method: str,
        path: str,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, bytes, dict[str, str]]:
        request_headers = self.request_headers(method)
        if headers:
            request_headers.update(headers)
        request = urllib.request.Request(
            f"{self.base_url}{path}", data=body, headers=request_headers, method=method
        )
        try:
            with self.open(request, self.timeout) as response:
                return response.status, response.read(), dict(response.headers.items())
        except urllib.error.HTTPError as error:
            response_body = error.read().decode("utf-8", errors="replace")
            raise ProbeError(f"{method} {path} returned HTTP {error.code}: {response_body[:500]}") from error
        except urllib.error.URLError as error:
            raise ProbeError(f"{method} {path} failed: {error.reason}") from error

    def json_request(self, method: str, path: str) -> dict[str, Any]:
        status, body, _ = self.request(method, path)
        if status < 200 or status >= 300:
            raise ProbeError(f"{method} {path} returned unexpected HTTP {status}")
        return json.loads(body or b"{}")

    def multipart_request(
        self, method: str, path: str, parts: list[tuple[str, bytes, str, str | None]]
    ) -> dict[str, Any]:
        body, content_type = encode_multipart(parts)
        status, response_body, _ = self.request(
            method,
            path,
            body,
            {"Content-Type": content_type, "Content-Length": str(len(body))},
        )
        if status < 200 or status >= 300:
            raise ProbeError(f"{method} {path} returned unexpected HTTP {status}")
        return json.loads(response_body or b"{}")

    def auth_me(self) -> dict[str, Any]:
        return self.json_request("GET", "/api/v1/auth/me")

    def create_thread(self, label: str) -> int:
        response = self.multipart_request(
            "POST",
            "/api/v1/chat/threads",
            [
                ("title", label.encode(), "text/plain; charset=utf-8", None),
                ("content", b"Automated deployment continuity probe setup.", "text/plain; charset=utf-8", None),
            ],
        )
        return int(response["id"])

    def submit_search(self, thread_id: int, image_path: Path, sequence: int) -> int:
        preferences = {
            "resultLimit": 10,
            "resultOffset": 0,
            "searchPreferences": {
                "searchProfile": "fixed_window",
                "timeframeMode": "ANY_TIMEFRAME",
                "symbolMode": "ANY_SYMBOL",
                "assetScope": "ANY_ASSET_CLASS",
                "instrumentTypeScope": "ANY",
                "productFormScope": "ANY",
            },
        }
        response = self.multipart_request(
            "POST",
            f"/api/v1/chat/threads/{thread_id}/messages",
            [
                ("content", f"deployment-continuity-{sequence}".encode(), "text/plain; charset=utf-8", None),
                ("contentJson", json.dumps(preferences).encode(), "application/json", None),
                ("images", image_path.read_bytes(), "image/png", image_path.name),
            ],
        )
        return int(response["id"])

    def request_status(self, request_id: int) -> dict[str, Any]:
        return self.json_request("GET", f"/api/v1/chart-search/requests/{request_id}")

    def delete_thread(self, thread_id: int) -> None:
        status, _, _ = self.request("DELETE", f"/api/v1/chat/threads/{thread_id}")
        if status != 204:
            raise ProbeError(f"DELETE thread {thread_id} returned HTTP {status}")


class SseObserver:
    def __init__(self, client: ApiClient, thread_id: int, request_timeout: float) -> None:
        self.client = client
        self.thread_id = thread_id
        self.request_timeout = request_timeout
        self.events: list[SseEvent] = []
        self.errors: list[str] = []
        self.last_event_id: str | None = None
        self.retry_seconds = 3.0
        self.connection_count = 0
        self._condition = threading.Condition()
        self._stop = threading.Event()
        self._response: Any = None
        self._thread = threading.Thread(target=self._run, name=f"sse-{thread_id}", daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        response = self._response
        if response is not None:
            try:
                response.close()
            except Exception:
                pass
        self._thread.join(timeout=5)

    def _run(self) -> None:
        while not self._stop.is_set():
            headers = {
                "Accept": "text/event-stream",
                "Cache-Control": "no-cache",
                "Cookie": self.client.request_headers("GET")["Cookie"],
            }
            if self.last_event_id:
                headers["Last-Event-ID"] = self.last_event_id
            request = urllib.request.Request(
                f"{self.client.base_url}/api/v1/chart-search/stream?threadId={self.thread_id}",
                headers=headers,
                method="GET",
            )
            parser = SseParser()
            try:
                self._response = self.client.open(request, self.request_timeout)
                self.connection_count += 1
                for raw_line in self._response:
                    if self._stop.is_set():
                        break
                    parsed = parser.feed(raw_line.decode("utf-8", errors="replace").rstrip("\r\n"))
                    if parser.retry_millis is not None:
                        self.retry_seconds = max(0.1, parser.retry_millis / 1000)
                    if parsed is None:
                        continue
                    event_name, raw_data, event_id = parsed
                    if event_id:
                        self.last_event_id = event_id
                    try:
                        data: Any = json.loads(raw_data)
                    except json.JSONDecodeError:
                        data = raw_data
                    event = SseEvent(event_name, data, event_id, time.time(), self.connection_count)
                    with self._condition:
                        self.events.append(event)
                        self._condition.notify_all()
            except Exception as error:
                if not self._stop.is_set():
                    with self._condition:
                        self.errors.append(f"{type(error).__name__}: {error}")
                        self._condition.notify_all()
            finally:
                response = self._response
                self._response = None
                if response is not None:
                    try:
                        response.close()
                    except Exception:
                        pass
            if not self._stop.wait(self.retry_seconds):
                continue

    def wait_for(self, predicate: Callable[[SseEvent], bool], timeout: float) -> SseEvent:
        deadline = time.monotonic() + timeout
        with self._condition:
            while True:
                for event in self.events:
                    if predicate(event):
                        return event
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ProbeError(f"Timed out waiting for SSE event on thread {self.thread_id}")
                self._condition.wait(remaining)

    def wait_until_ready(self, timeout: float) -> None:
        self.wait_for(lambda event: event.name == "connected", timeout)
        self.wait_for(lambda event: event.name == "snapshot", timeout)

    def request_id_for_message(self, user_message_id: int, timeout: float) -> int:
        def match(event: SseEvent) -> bool:
            if event.name == "chart-search" and isinstance(event.data, dict):
                return event.data.get("userMessageId") == user_message_id
            if event.name == "snapshot" and isinstance(event.data, dict):
                return any(item.get("userMessageId") == user_message_id for item in event.data.get("requests", []))
            return False

        event = self.wait_for(match, timeout)
        if event.name == "chart-search":
            return int(event.data["requestId"])
        request = next(item for item in event.data["requests"] if item.get("userMessageId") == user_message_id)
        return int(request["requestId"])

    def wait_for_terminal_request(self, request_id: int, timeout: float) -> SseEvent:
        def match(event: SseEvent) -> bool:
            if event.name == "chart-search" and isinstance(event.data, dict):
                return event.data.get("requestId") == request_id and event.data.get("status") in TERMINAL_STATUSES
            if event.name == "snapshot" and isinstance(event.data, dict):
                return any(
                    item.get("requestId") == request_id and item.get("status") in TERMINAL_STATUSES
                    for item in event.data.get("requests", [])
                )
            return False

        return self.wait_for(match, timeout)


@dataclass
class SearchRecord:
    sequence: int
    phase: str
    thread_id: int
    user_message_id: int
    request_id: int
    response_received_at: float
    created_at: int
    completed_at: int | None = None
    status: str | None = None
    stage: str | None = None
    error_code: str | None = None

    def as_dict(self) -> dict[str, Any]:
        return {
            "sequence": self.sequence,
            "phase": self.phase,
            "threadId": self.thread_id,
            "userMessageId": self.user_message_id,
            "requestId": self.request_id,
            "responseReceivedAt": self.response_received_at,
            "createdAt": self.created_at,
            "completedAt": self.completed_at,
            "status": self.status,
            "stage": self.stage,
            "errorCode": self.error_code,
        }


def spans_cutover(record: SearchRecord, cutover_at: int) -> bool:
    return (
        record.completed_at is not None
        and record.created_at < cutover_at
        and record.completed_at > cutover_at
    )


def reconnect_evidence(observer: SseObserver, cutover_received_at: float) -> tuple[SseEvent, SseEvent] | None:
    for restart in observer.events:
        if restart.name != "server-restarting" or restart.received_at < cutover_received_at:
            continue
        for snapshot in observer.events:
            if (
                snapshot.name == "snapshot"
                and snapshot.connection > restart.connection
                and snapshot.received_at > restart.received_at
            ):
                return restart, snapshot
    return None


def wait_for_reconnect_evidence(
    observer: SseObserver, cutover_received_at: float, timeout: float
) -> tuple[SseEvent, SseEvent]:
    deadline = time.monotonic() + timeout
    with observer._condition:
        while True:
            evidence = reconnect_evidence(observer, cutover_received_at)
            if evidence is not None:
                return evidence
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ProbeError(
                    f"threadId={observer.thread_id} did not observe ordered SSE restart and reconnect snapshot"
                )
            observer._condition.wait(remaining)


class DeploymentProcess:
    def __init__(self, command: list[str], service: str, sensitive_env_names: set[str] | None = None) -> None:
        self.command = command
        self.service = service
        self.sensitive_env_names = sensitive_env_names or set()
        self.cutover_at: int | None = None
        self.cutover_received_at: float | None = None
        self.completed_at: float | None = None
        self.exit_code: int | None = None
        self.lines: list[str] = []
        self._process: subprocess.Popen[str] | None = None
        self._thread: threading.Thread | None = None
        self._started_monotonic: float | None = None

    def start(self) -> None:
        child_environment = os.environ.copy()
        for name in self.sensitive_env_names:
            child_environment.pop(name, None)
        self._started_monotonic = time.monotonic()
        self._process = subprocess.Popen(
            self.command,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
            env=child_environment,
        )
        self._thread = threading.Thread(target=self._read, name="deployment-output", daemon=True)
        self._thread.start()

    def _read(self) -> None:
        assert self._process is not None and self._process.stdout is not None
        marker = re.compile(rf"^Traffic switched: {re.escape(self.service)} (blue|green) at ([0-9]+)\.$")
        for raw_line in self._process.stdout:
            line = raw_line.rstrip("\n")
            self.lines.append(line)
            print(f"[deploy] {line}", flush=True)
            match = marker.match(line)
            if self.cutover_at is None and match:
                self.cutover_at = int(match.group(2))
                self.cutover_received_at = time.time()

    def wait(self, timeout: float) -> int:
        assert self._process is not None and self._thread is not None and self._started_monotonic is not None
        remaining = timeout - (time.monotonic() - self._started_monotonic)
        if remaining <= 0:
            self._process.terminate()
            raise ProbeError("Deployment command timed out")
        try:
            self.exit_code = self._process.wait(timeout=remaining)
        except subprocess.TimeoutExpired as error:
            self._process.terminate()
            raise ProbeError("Deployment command timed out") from error
        self._thread.join(timeout=5)
        self.completed_at = time.time()
        return self.exit_code


def load_session(args: argparse.Namespace) -> str:
    value = os.environ.get(args.session_env, "").strip()
    if not value and args.session_file:
        value = Path(args.session_file).read_text(encoding="utf-8").strip()
    if not value:
        raise ProbeError(
            f"Set {args.session_env} or provide --session-file with a protected WEASEL_SESSION value"
        )
    return value


def summarize_event(event: SseEvent) -> dict[str, Any]:
    data = event.data if isinstance(event.data, dict) else {}
    return {
        "event": event.name,
        "id": event.event_id,
        "receivedAt": event.received_at,
        "connection": event.connection,
        "requestId": data.get("requestId"),
        "status": data.get("status"),
        "stage": data.get("stage"),
    }


def run(args: argparse.Namespace) -> dict[str, Any]:
    session = load_session(args)
    deployment_command = list(args.deployment_command)
    if deployment_command and deployment_command[0] == "--":
        deployment_command = deployment_command[1:]
    if not deployment_command:
        raise ProbeError("A deployment command is required after --")

    client = ApiClient(args.base_url, session, args.http_timeout)
    client.bootstrap_csrf()
    before_auth = client.auth_me()
    run_id = uuid.uuid4().hex
    records: list[SearchRecord] = []
    thread_ids: list[int] = []
    observers: list[SseObserver] = []
    failures: list[str] = []
    deployment = DeploymentProcess(
        deployment_command,
        args.service,
        {args.session_env, "SEARCH_CONTINUITY_WEASEL_SESSION", "WEASEL_SESSION"},
    )
    result: dict[str, Any] | None = None
    run_error: Exception | None = None
    cleanup_failures: list[str] = []

    with tempfile.TemporaryDirectory(prefix="catchnext-search-continuity-") as temp_directory:
        image_path = Path(args.image) if args.image else Path(temp_directory) / "chart-fixture.png"
        if not args.image:
            generate_chart_fixture(image_path)

        try:
            for index in range(2):
                thread_id = client.create_thread(f"deployment-continuity-{run_id[:8]}-{index + 1}")
                thread_ids.append(thread_id)
                observer = SseObserver(client, thread_id, args.sse_read_timeout)
                observers.append(observer)
                observer.start()
                observer.wait_until_ready(args.event_timeout)

            active_by_thread: dict[int, SearchRecord] = {}
            next_sequence = 1

            def submit(thread_index: int, phase: str) -> SearchRecord:
                nonlocal next_sequence
                message_id = client.submit_search(thread_ids[thread_index], image_path, next_sequence)
                response_received_at = time.time()
                request_id = observers[thread_index].request_id_for_message(message_id, args.event_timeout)
                status = client.request_status(request_id)
                created_at = status.get("createdAt")
                if not isinstance(created_at, int):
                    raise ProbeError(f"requestId={request_id} did not return an integer createdAt")
                record = SearchRecord(
                    sequence=next_sequence,
                    phase=phase,
                    thread_id=thread_ids[thread_index],
                    user_message_id=message_id,
                    request_id=request_id,
                    response_received_at=response_received_at,
                    created_at=created_at,
                )
                next_sequence += 1
                records.append(record)
                active_by_thread[thread_index] = record
                print(
                    f"[probe] submitted phase={phase} sequence={record.sequence} "
                    f"requestId={record.request_id} threadId={record.thread_id}",
                    flush=True,
                )
                return record

            def refresh() -> None:
                for thread_index, record in list(active_by_thread.items()):
                    status = client.request_status(record.request_id)
                    current_status = str(status["status"])
                    if current_status not in TERMINAL_STATUSES:
                        continue
                    completed_at = status.get("completedAt")
                    if not isinstance(completed_at, int):
                        raise ProbeError(f"terminal requestId={record.request_id} did not return an integer completedAt")
                    record.status = current_status
                    record.stage = status.get("stage")
                    record.error_code = status.get("errorCode")
                    record.completed_at = completed_at
                    active_by_thread.pop(thread_index)
                    print(
                        f"[probe] terminal sequence={record.sequence} requestId={record.request_id} status={record.status}",
                        flush=True,
                    )

            def wait_for_active(deadline: float, label: str) -> None:
                while active_by_thread:
                    refresh()
                    if not active_by_thread:
                        return
                    if time.monotonic() >= deadline:
                        raise ProbeError(f"Timed out waiting for {label} search terminal state")
                    time.sleep(args.poll_interval)

            baseline = submit(0, "baseline")
            wait_for_active(time.monotonic() + args.terminal_timeout, "baseline")
            observers[0].wait_for_terminal_request(baseline.request_id, args.event_timeout)
            if baseline.status != "SUCCEEDED":
                raise ProbeError(
                    f"Baseline search ended as {baseline.status}; deployment was not started "
                    f"(errorCode={baseline.error_code})"
                )

            submit(0, "overlap")
            deployment.start()
            cutover_deadline = time.monotonic() + args.cutover_timeout
            while deployment.cutover_at is None:
                refresh()
                overlap_count = sum(record.phase == "overlap" for record in records)
                if overlap_count < args.overlap_searches:
                    for thread_index in range(2):
                        overlap_count = sum(record.phase == "overlap" for record in records)
                        if thread_index not in active_by_thread and overlap_count < args.overlap_searches:
                            submit(thread_index, "overlap")
                if deployment._process is not None and deployment._process.poll() is not None:
                    break
                if time.monotonic() >= cutover_deadline:
                    raise ProbeError("Timed out waiting for deployment cutover marker")
                time.sleep(args.poll_interval)

            if deployment.cutover_at is None:
                raise ProbeError("Deployment ended without a Blue/Green cutover marker")
            print(f"[probe] cutover detected at {deployment.cutover_at}", flush=True)

            observation_started = time.monotonic()
            assert deployment._started_monotonic is not None
            observation_deadline = deployment._started_monotonic + args.deployment_timeout
            observation_submitted = 0
            while observation_submitted < args.observation_searches or active_by_thread:
                refresh()
                next_submission_at = observation_started + observation_submitted * args.observation_interval
                if observation_submitted < args.observation_searches and time.monotonic() >= next_submission_at:
                    for thread_index in range(2):
                        if thread_index not in active_by_thread:
                            submit(thread_index, "observation")
                            observation_submitted += 1
                            break
                if (
                    deployment._process is not None
                    and deployment._process.poll() is not None
                    and observation_submitted < args.observation_searches
                ):
                    raise ProbeError("Deployment ended before all observation-window searches were submitted")
                if time.monotonic() >= observation_deadline:
                    raise ProbeError("Timed out during observation-window search verification")
                time.sleep(args.poll_interval)

            exit_code = deployment.wait(args.deployment_timeout)
            if exit_code != 0:
                failures.append(f"deployment exited with code {exit_code}")

            post_record = submit(0, "post-deployment")
            terminal_deadline = time.monotonic() + args.terminal_timeout
            wait_for_active(terminal_deadline, "post-deployment")

            observer_by_thread = {observer.thread_id: observer for observer in observers}
            for record in records:
                observer_by_thread[record.thread_id].wait_for_terminal_request(
                    record.request_id, args.event_timeout
                )

            after_auth = client.auth_me()
            spanning = [
                record for record in records
                if spans_cutover(record, deployment.cutover_at)
            ]
            if not spanning:
                failures.append("no accepted search spanned the recorded traffic cutover")
            if any(record.status != "SUCCEEDED" for record in records):
                failures.append("one or more planned-deployment searches did not succeed")
            if post_record.status != "SUCCEEDED":
                failures.append("post-deployment search did not succeed")
            observation_records = [record for record in records if record.phase == "observation"]
            if len(observation_records) != args.observation_searches:
                failures.append("not all observation-window searches were submitted")
            if any(record.status != "SUCCEEDED" for record in observation_records):
                failures.append("one or more observation-window searches did not succeed")
            if (
                before_auth.get("userId") != after_auth.get("userId")
                or before_auth.get("sub") != after_auth.get("sub")
            ):
                failures.append("authenticated account changed across deployment")

            if args.service == "weasel-api":
                assert deployment.cutover_received_at is not None
                for observer in observers:
                    try:
                        wait_for_reconnect_evidence(
                            observer, deployment.cutover_received_at, args.event_timeout
                        )
                    except ProbeError as error:
                        failures.append(
                            str(error)
                        )

            result = {
                "runId": run_id,
                "baseUrl": args.base_url,
                "service": args.service,
                "startedAt": min(record.created_at for record in records),
                "cutoverAt": deployment.cutover_at,
                "cutoverMarkerReceivedAt": deployment.cutover_received_at,
                "deploymentCompletedAt": deployment.completed_at,
                "deploymentExitCode": deployment.exit_code,
                "searches": [record.as_dict() for record in records],
                "spanningRequestIds": [record.request_id for record in spanning],
                "sse": [
                    {
                        "threadId": observer.thread_id,
                        "connectionCount": observer.connection_count,
                        "errors": observer.errors,
                        "events": [summarize_event(event) for event in observer.events],
                    }
                    for observer in observers
                ],
                "failures": failures,
            }
        except Exception as error:
            run_error = error
        finally:
            process = deployment._process
            if process is not None and process.poll() is None:
                print("[probe] waiting for the active deployment command to finish safely", flush=True)
                try:
                    deployment.wait(args.deployment_timeout)
                except Exception as error:
                    cleanup_failures.append(f"deployment wait failed during cleanup: {error}")
            for observer in observers:
                observer.stop()
            if not args.keep_threads:
                for thread_id in thread_ids:
                    try:
                        client.delete_thread(thread_id)
                    except Exception as error:
                        cleanup_failures.append(f"threadId={thread_id} cleanup failed: {error}")

    if run_error is not None:
        if cleanup_failures:
            raise ProbeError(f"{run_error}; {'; '.join(cleanup_failures)}") from run_error
        raise run_error
    if result is None:
        raise ProbeError("Probe finished without a result")
    result["cleanupFailures"] = cleanup_failures
    result["failures"].extend(cleanup_failures)
    result["passed"] = not result["failures"]
    return result


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default="https://catchnexttrading.com")
    parser.add_argument("--service", choices=("weasel-api", "analyize-server"), default="weasel-api")
    parser.add_argument("--session-env", default="SEARCH_CONTINUITY_WEASEL_SESSION")
    parser.add_argument("--session-file")
    parser.add_argument("--image")
    parser.add_argument("--report", default="search-deployment-continuity-report.json")
    parser.add_argument("--overlap-searches", type=int, default=8)
    parser.add_argument("--observation-searches", type=int, default=3)
    parser.add_argument("--observation-interval", type=float, default=300)
    parser.add_argument("--http-timeout", type=float, default=30)
    parser.add_argument("--sse-read-timeout", type=float, default=30)
    parser.add_argument("--event-timeout", type=float, default=30)
    parser.add_argument("--cutover-timeout", type=float, default=300)
    parser.add_argument("--deployment-timeout", type=float, default=1500)
    parser.add_argument("--terminal-timeout", type=float, default=240)
    parser.add_argument("--poll-interval", type=float, default=1)
    parser.add_argument("--keep-threads", action="store_true")
    parser.add_argument("deployment_command", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    if args.overlap_searches < 1 or args.overlap_searches > 15:
        parser.error("--overlap-searches must be between 1 and 15")
    if args.observation_searches < 1 or args.observation_searches > 3:
        parser.error("--observation-searches must be between 1 and 3")
    if args.observation_interval < 0:
        parser.error("--observation-interval must not be negative")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    report_path = Path(args.report)
    try:
        report = run(args)
    except Exception as error:
        report = {"passed": False, "failures": [f"{type(error).__name__}: {error}"]}
    report_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps({"passed": report["passed"], "failures": report.get("failures", [])}, ensure_ascii=False))
    print(f"[probe] report={report_path.resolve()}")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
