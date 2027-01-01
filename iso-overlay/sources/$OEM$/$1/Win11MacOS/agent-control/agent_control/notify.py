"""Notification and interactive approval coordinator (DESIGN.md 6.6)."""

from __future__ import annotations

import asyncio
import uuid
from datetime import datetime, timezone
from typing import Any

from .backends.protocol import BackendProtocol
from .state import AgentStateManager, PendingApproval
from .webhook import dispatch_webhook


class TooManyPendingApprovalsError(Exception):
    """Raised when more than MAX_PENDING_APPROVALS are concurrently pending."""


async def send_notification(
    *,
    backend: BackendProtocol,
    title: str,
    message: str,
    level: str = "info",
    sound: bool = False,
    webhook_url: str | None = None,
) -> dict[str, Any]:
    request_id = str(uuid.uuid4())
    await asyncio.to_thread(backend.notify, title, message, level, sound)
    if webhook_url:
        asyncio.create_task(
            dispatch_webhook(
                webhook_url,
                {
                    "event": "notify",
                    "request_id": request_id,
                    "title": title,
                    "message": message,
                    "level": level,
                    "ts": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
                },
            )
        )
    return {"delivered": True, "request_id": request_id}


async def run_approval(
    *,
    backend: BackendProtocol,
    state: AgentStateManager,
    title: str,
    message: str,
    action_summary: str,
    timeout_seconds: float = 60.0,
    webhook_url: str | None = None,
) -> dict[str, Any]:
    request_id = str(uuid.uuid4())
    pending = PendingApproval(
        request_id=request_id,
        title=title,
        message=message,
        action_summary=action_summary,
    )
    if not state.register_approval(pending):
        raise TooManyPendingApprovalsError("Maximum concurrent pending approvals (3) reached")

    decision = "denied"
    try:
        def _invoke_backend() -> str:
            try:
                res = backend.request_approval(title, message, action_summary, timeout_seconds)
                if res in ("approved", "denied", "timeout"):
                    return res
                return "denied"
            except Exception:
                return "denied"

        backend_task = asyncio.create_task(asyncio.to_thread(_invoke_backend))
        event_task = asyncio.create_task(asyncio.to_thread(pending.event.wait, timeout_seconds))

        done, other = await asyncio.wait(
            {backend_task, event_task},
            timeout=timeout_seconds,
            return_when=asyncio.FIRST_COMPLETED,
        )

        if pending.decision in ("approved", "denied", "timeout"):
            decision = pending.decision
        elif backend_task in done:
            try:
                decision = backend_task.result()
            except Exception:
                decision = "denied"
        else:
            # Fail-closed on timeout: NEVER approve
            decision = "timeout"
            pending.resolve("timeout")

        for t in other:
            t.cancel()
    finally:
        state.unregister_approval(request_id)

    decided_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
    result = {
        "decision": decision,
        "decided_at": decided_at,
        "request_id": request_id,
    }
    if webhook_url:
        asyncio.create_task(
            dispatch_webhook(
                webhook_url,
                {
                    "event": "approval",
                    "title": title,
                    "action_summary": action_summary,
                    **result,
                },
            )
        )
    return result
