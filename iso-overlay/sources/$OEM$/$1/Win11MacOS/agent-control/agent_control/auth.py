"""Bearer token loading and constant-time verification."""

from __future__ import annotations

import base64
import hmac
import secrets
from pathlib import Path


def generate_token() -> str:
    """Generate a 256-bit URL-safe bearer token."""
    return base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii").rstrip("=")


def load_token(token_path: str | Path) -> str:
    path = Path(token_path)
    if not path.is_file():
        raise FileNotFoundError(f"Bearer token file not found: {path}")
    token = path.read_text(encoding="utf-8").strip()
    if len(token) < 32:
        raise ValueError("Bearer token is unexpectedly short (<32 chars)")
    return token


def verify_bearer_header(auth_header: str | None, expected_token: str) -> bool:
    """Constant-time verification of an Authorization: Bearer <token> header."""
    if not auth_header or not expected_token:
        return False
    parts = auth_header.split(" ", 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        return False
    supplied = parts[1].strip()
    if not supplied:
        return False
    return hmac.compare_digest(supplied.encode("utf-8"), expected_token.encode("utf-8"))
