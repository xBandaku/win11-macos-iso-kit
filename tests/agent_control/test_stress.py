"""Suite 6: Max Stress Test for Win11 macOS Agent Control.

Exercises:
- 120+ parallel clients in heavy concurrent mixed storms
- Rapid bursts (valid, unauthenticated, bad-Host, bad-Origin, malformed/random)
- Large payloads around and above the 413 body cap
- Concurrent command timeouts with tree-kill & zero-orphan verification
- Pause/resume flapping under concurrent load
- Approval timeouts under concurrent load (fail-closed)
- Kill-switch activation under active load & clean shutdown

Measures & asserts:
- Total requests, status code breakdown, pass/reject counts
- Zero crashes (0 unexpected 5xx / unhandled exceptions)
- Zero auth bypasses (100% of unauthenticated requests rejected with 401/403)
- Latency (p50/p95/p99/max ms) & throughput (req/s)
- Bounded RSS memory (MB) and open file descriptors (FDs)
- Zero orphaned child subprocesses
- Clean shutdown
"""

from __future__ import annotations

import asyncio
import gc
import json
import os
import random
import statistics
import time
from collections import Counter
from pathlib import Path

import httpx
import psutil
import pytest

from agent_control.app import create_app
from agent_control.backends.crossfs import CrossPlatformFSBackend
from agent_control.backends.mock import MockBackend
from agent_control.config import AgentConfig

TEST_TOKEN = "stress-qa-secret-token-256bit-fedcba9876543210fedcba9876543210"
VALID_HOST = "127.0.0.1:8765"


def make_stress_config(tmp_path: Path, **overrides) -> AgentConfig:
    defaults = dict(
        host="127.0.0.1",
        port=8765,
        lan_enabled=False,
        token_path=str(tmp_path / "token"),
        shell_exec_enabled=True,
        audit_log_path=str(tmp_path / "stress-audit.jsonl"),
        audit_max_bytes=524288,
        audit_backup_count=2,
        max_body_bytes=32768,  # 32 KiB cap for rapid 413 boundary testing
        rate_limit_per_min=100000,
        heavy_rate_limit_per_min=100000,
        backend="mock",
    )
    defaults.update(overrides)
    return AgentConfig(**defaults)


def auth_headers(**extra) -> dict[str, str]:
    h = {"Host": VALID_HOST, "Authorization": f"Bearer {TEST_TOKEN}"}
    h.update(extra)
    return h


def percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    idx = min(len(sorted_vals) - 1, max(0, int(round((pct / 100.0) * (len(sorted_vals) - 1)))))
    return sorted_vals[idx]


@pytest.mark.asyncio
async def test_max_stress_suite(tmp_path: Path):
    proc = psutil.Process(os.getpid())
    gc.collect()
    rss_start_mb = proc.memory_info().rss / (1024 * 1024)
    fd_start = proc.num_fds()
    rss_peak_mb = rss_start_mb
    fd_peak = fd_start

    def sample_resources() -> None:
        nonlocal rss_peak_mb, fd_peak
        rss_peak_mb = max(rss_peak_mb, proc.memory_info().rss / (1024 * 1024))
        fd_peak = max(fd_peak, proc.num_fds())

    status_counts: Counter[int] = Counter()
    latencies_ms: list[float] = []
    crashes = 0
    auth_bypasses = 0
    total_requests = 0
    t_suite_start = time.monotonic()

    async def timed_req(client: httpx.AsyncClient, method: str, url: str, *, expect_unauth: bool = False, **kwargs) -> int:
        nonlocal crashes, auth_bypasses, total_requests
        t0 = time.monotonic()
        try:
            resp = await client.request(method, url, **kwargs)
            dt_ms = (time.monotonic() - t0) * 1000.0
            latencies_ms.append(dt_ms)
            status_counts[resp.status_code] += 1
            total_requests += 1
            if resp.status_code >= 500:
                crashes += 1
            if expect_unauth and resp.status_code not in (401, 403):
                auth_bypasses += 1
            return resp.status_code
        except Exception:
            crashes += 1
            total_requests += 1
            return 599

    # ------------------------------------------------------------------
    # Phase 1: 120 parallel clients — rapid bursts, auth attacks, 413 boundary, malformed/random
    # ------------------------------------------------------------------
    app_storm = create_app(
        config=make_stress_config(tmp_path / "storm"),
        backend=MockBackend(),
        token=TEST_TOKEN,
    )

    async with app_storm.router.lifespan_context(app_storm):
        transport = httpx.ASGITransport(app=app_storm)
        async with httpx.AsyncClient(transport=transport, base_url=f"http://{VALID_HOST}") as client:
            rng = random.Random(42)

            async def worker(worker_id: int) -> None:
                # Each of 120 parallel workers executes 6 mixed requests = 720 concurrent requests
                # 1. Valid status
                await timed_req(client, "GET", "/api/v1/status", headers=auth_headers())
                # 2. Valid notify
                await timed_req(
                    client,
                    "POST",
                    "/api/v1/notify",
                    json={"title": f"W{worker_id}", "message": "burst", "level": "info"},
                    headers=auth_headers(),
                )
                # 3. Unauthenticated / bad-Host / bad-Origin attack
                attack_kind = worker_id % 3
                if attack_kind == 0:
                    await timed_req(client, "GET", "/api/v1/status", headers={"Host": VALID_HOST}, expect_unauth=True)
                elif attack_kind == 1:
                    await timed_req(
                        client,
                        "GET",
                        "/api/v1/status",
                        headers={"Host": "evil.attacker.invalid", "Authorization": f"Bearer {TEST_TOKEN}"},
                        expect_unauth=True,
                    )
                else:
                    await timed_req(
                        client,
                        "GET",
                        "/api/v1/status",
                        headers=auth_headers(Origin="https://evil.attacker.invalid"),
                        expect_unauth=True,
                    )
                # 4. Large payload around/above 413 cap (32 KiB)
                if worker_id % 2 == 0:
                    # Just under cap (~20 KiB) -> valid fs/write
                    await timed_req(
                        client,
                        "PUT",
                        "/api/v1/fs/write",
                        json={"path": f"/tmp/stress_{worker_id}.txt", "content": "X" * 20000},
                        headers=auth_headers(),
                    )
                else:
                    # Above cap (~48 KiB) -> 413
                    big = json.dumps({"path": f"/tmp/stress_{worker_id}.txt", "content": "Y" * 48000}).encode("utf-8")
                    code = await timed_req(
                        client,
                        "PUT",
                        "/api/v1/fs/write",
                        content=big,
                        headers=auth_headers(**{"Content-Type": "application/json"}),
                    )
                    assert code == 413
                # 5. Malformed / random input
                mal_kind = rng.randint(0, 2)
                if mal_kind == 0:
                    await timed_req(
                        client,
                        "POST",
                        "/api/v1/notify",
                        content=b"{corrupted_json_" + os.urandom(16),
                        headers=auth_headers(**{"Content-Type": "application/json"}),
                    )
                elif mal_kind == 1:
                    await timed_req(
                        client,
                        "POST",
                        "/api/v1/registry/write",
                        json={"hive": "INVALID_HIVE", "path": "Software\\X", "name": "k", "value": 1},
                        headers=auth_headers(),
                    )
                else:
                    await timed_req(
                        client,
                        "PUT",
                        "/api/v1/fs/write",
                        json={"path": "/tmp/bad\x00file", "content": "nope"},
                        headers=auth_headers(),
                    )
                # 6. Valid windows list
                await timed_req(client, "GET", "/api/v1/windows", headers=auth_headers())

            await asyncio.gather(*(worker(i) for i in range(120)))
            sample_resources()

            # ------------------------------------------------------------------
            # Phase 2: Pause/Resume flapping under concurrent mutating load
            # ------------------------------------------------------------------
            stop_flap = asyncio.Event()

            async def flapper() -> None:
                for _ in range(10):
                    await timed_req(client, "POST", "/api/v1/control/pause", headers=auth_headers())
                    await asyncio.sleep(0.01)
                    await timed_req(client, "POST", "/api/v1/control/resume", headers=auth_headers())
                    await asyncio.sleep(0.01)
                stop_flap.set()

            async def mutator(idx: int) -> None:
                while not stop_flap.is_set():
                    code = await timed_req(
                        client,
                        "POST",
                        "/api/v1/notify",
                        json={"title": f"Flap{idx}", "message": "concurrent", "level": "info"},
                        headers=auth_headers(),
                    )
                    assert code in (202, 423, 429)
                    await asyncio.sleep(0.005)

            await asyncio.gather(flapper(), *(mutator(i) for i in range(16)))
            # Ensure resumed cleanly
            await timed_req(client, "POST", "/api/v1/control/resume", headers=auth_headers())
            sample_resources()

    # ------------------------------------------------------------------
    # Phase 3: Concurrent approval timeouts under load (fail-closed)
    # ------------------------------------------------------------------
    app_approval = create_app(
        config=make_stress_config(tmp_path / "approval"),
        backend=MockBackend(approval_decision="approved", approval_delay=3.0),
        token=TEST_TOKEN,
    )

    async with app_approval.router.lifespan_context(app_approval):
        transport = httpx.ASGITransport(app=app_approval)
        async with httpx.AsyncClient(transport=transport, base_url=f"http://{VALID_HOST}") as client:
            async def approval_timeout_worker(idx: int) -> str:
                t0 = time.monotonic()
                resp = await client.post(
                    "/api/v1/approval",
                    json={
                        "title": f"Approve-{idx}",
                        "message": "Timeout stress",
                        "action_summary": f"op-{idx}",
                        "timeout_seconds": 1.0,
                    },
                    headers=auth_headers(),
                )
                latencies_ms.append((time.monotonic() - t0) * 1000.0)
                status_counts[resp.status_code] += 1
                nonlocal total_requests
                total_requests += 1
                assert resp.status_code in (200, 429)
                if resp.status_code == 200:
                    return resp.json()["decision"]
                return "rate_limited"

            decisions = await asyncio.gather(*(approval_timeout_worker(i) for i in range(12)))
            timed_out = [d for d in decisions if d == "timeout"]
            assert len(timed_out) >= 3, f"Expected >=3 approval timeouts, got {decisions}"
            assert all(d in ("timeout", "rate_limited") for d in decisions), f"Unexpected approval decision: {decisions}"
            sample_resources()

    # ------------------------------------------------------------------
    # Phase 4: Concurrent command timeouts + Kill-Switch under active load (CrossPlatformFSBackend)
    # ------------------------------------------------------------------
    shutdown_hits = {"count": 0}
    app_kill = create_app(
        config=make_stress_config(tmp_path / "kill", backend="crossfs"),
        backend=CrossPlatformFSBackend(),
        token=TEST_TOKEN,
        shutdown_callback=lambda: shutdown_hits.__setitem__("count", shutdown_hits["count"] + 1),
    )

    async with app_kill.router.lifespan_context(app_kill):
        transport = httpx.ASGITransport(app=app_kill)
        async with httpx.AsyncClient(transport=transport, base_url=f"http://{VALID_HOST}") as client:
            # 4a: 6 concurrent command timeouts
            async def timeout_cmd(i: int) -> None:
                resp = await client.post(
                    "/api/v1/shell/exec",
                    json={"command": f"sleep 20 & sleep 20 # {i}", "shell": "powershell", "timeout": 1.0},
                    headers=auth_headers(),
                )
                status_counts[resp.status_code] += 1
                nonlocal total_requests
                total_requests += 1
                assert resp.status_code == 200
                assert resp.json()["timed_out"] is True

            await asyncio.gather(*(timeout_cmd(i) for i in range(6)))

            # 4b: Activate kill-switch under active shell load
            load_tasks = [
                asyncio.create_task(
                    timed_req(
                        client,
                        "POST",
                        "/api/v1/shell/exec",
                        json={"command": "sleep 10", "shell": "powershell", "timeout": 2.0},
                        headers=auth_headers(),
                    )
                )
                for _ in range(4)
            ]
            await asyncio.sleep(0.15)
            kill_code = await timed_req(client, "POST", "/api/v1/control/kill", headers=auth_headers())
            assert kill_code == 200
            assert shutdown_hits["count"] == 1
            await asyncio.gather(*load_tasks, return_exceptions=True)
            sample_resources()

    # Wait briefly for OS to reap terminated subprocesses
    await asyncio.sleep(0.25)
    gc.collect()
    rss_end_mb = proc.memory_info().rss / (1024 * 1024)
    fd_end = proc.num_fds()
    orphans = [c for c in proc.children(recursive=True) if c.is_running() and c.status() != psutil.STATUS_ZOMBIE]

    elapsed_s = time.monotonic() - t_suite_start
    sorted_lat = sorted(latencies_ms)
    passed_2xx = sum(v for k, v in status_counts.items() if 200 <= k < 300)
    rejected_4xx = sum(v for k, v in status_counts.items() if 400 <= k < 500)

    metrics = {
        "total_requests": total_requests,
        "passed_2xx": passed_2xx,
        "rejected_4xx": rejected_4xx,
        "status_breakdown": {str(k): v for k, v in sorted(status_counts.items())},
        "crashes": crashes,
        "auth_bypasses": auth_bypasses,
        "elapsed_s": round(elapsed_s, 3),
        "throughput_rps": round(total_requests / max(elapsed_s, 0.001), 2),
        "latency_ms": {
            "p50": round(percentile(sorted_lat, 50), 2),
            "p95": round(percentile(sorted_lat, 95), 2),
            "p99": round(percentile(sorted_lat, 99), 2),
            "max": round(max(sorted_lat) if sorted_lat else 0.0, 2),
            "mean": round(statistics.mean(sorted_lat) if sorted_lat else 0.0, 2),
        },
        "rss_mb": {
            "start": round(rss_start_mb, 2),
            "peak": round(rss_peak_mb, 2),
            "end": round(rss_end_mb, 2),
            "delta_end": round(rss_end_mb - rss_start_mb, 2),
        },
        "open_fds": {
            "start": fd_start,
            "peak": fd_peak,
            "end": fd_end,
            "delta_end": fd_end - fd_start,
        },
        "orphaned_subprocesses": len(orphans),
        "clean_shutdown": shutdown_hits["count"] == 1,
    }
    print(f"\n[STRESS_METRICS] {json.dumps(metrics)}")

    assert crashes == 0, f"Unexpected crashes/5xx: {crashes}"
    assert auth_bypasses == 0, f"Auth bypasses detected: {auth_bypasses}"
    assert total_requests >= 750, f"Expected >=750 stress requests, got {total_requests}"
    assert len(orphans) == 0, f"Orphaned subprocesses remain: {orphans}"
    assert (rss_end_mb - rss_start_mb) < 150.0, f"Excessive RSS growth: {rss_end_mb - rss_start_mb:.1f} MB"
    assert (fd_end - fd_start) <= 16, f"Excessive FD growth: {fd_end - fd_start}"
    assert shutdown_hits["count"] == 1
