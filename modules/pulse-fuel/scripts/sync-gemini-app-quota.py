#!/usr/bin/env python3
"""Optional fail-open sidecar updater for Gemini App 5h/weekly subscription pools.

Follows TASTE v3 L0 Zero-Dependency Floor (Python stdlib only).
Writes `~/.local/state/opl-fleet/fuel-plugins/gemini_app.json` with 0600 permissions
when a valid Gemini web session header file is configured; otherwise exits 0 silently.
"""

from __future__ import annotations

import datetime as dt
import json
import os
from pathlib import Path
import tempfile
import urllib.parse
import urllib.request

QUERY_ID = "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g="
ENDPOINT = "https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
VARIABLES = {
    "g1Request": {"entrypoints": ["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},
    "workspaceRequest": {"recommendationsForSurfaceRequests": []},
}


def resolve_header_file() -> Path:
    override = os.environ.get("OPL_GEMINI_APP_HEADER_FILE", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".config/opl-fleet/gemini-app-header.txt"


def resolve_output_dir() -> Path:
    override = os.environ.get("OPL_FLEET_FUEL_PLUGIN_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    return Path.home() / ".local/state/opl-fleet/fuel-plugins"


def atomic_write_0600(target: Path, payload: dict) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(target.parent, 0o700)
    except OSError:
        pass
    fd, tmp_name = tempfile.mkstemp(prefix=".gemini_app.", suffix=".tmp", dir=str(target.parent))
    tmp_path = Path(tmp_name)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
        os.replace(tmp_path, target)
    finally:
        if tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass


def main() -> int:
    header_path = resolve_header_file()
    if not header_path.is_file():
        return 0
    try:
        raw_header = header_path.read_text(encoding="utf-8").strip()
    except OSError:
        return 0
    if not raw_header:
        return 0

    params = urllib.parse.urlencode(
        {
            "query_signature": QUERY_ID,
            "variables": json.dumps(VARIABLES, separators=(",", ":")),
        }
    )
    for prefix in ("", "/u/1", "/u/2", "/u/3"):
        url = (
            f"https://gemini.google.com{prefix}"
            f"/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?{params}"
        )
        req = urllib.request.Request(
            url,
            headers={
                "Cookie": raw_header,
                "Accept": "application/json",
                "Referer": "https://gemini.google.com/usage",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15",
            },
            method="GET",
        )
        try:
            with urllib.request.urlopen(req, timeout=8) as resp:
                if resp.status < 200 or resp.status >= 300:
                    return 0
                body = resp.read().decode("utf-8", errors="replace")
        except Exception:
            return 0

        cleaned = body.lstrip()
        if cleaned.startswith(")]}'"):
            cleaned = cleaned[4:].lstrip()
        try:
            parsed = json.loads(cleaned)
        except json.JSONDecodeError:
            return 0

        candidates = parsed if isinstance(parsed, list) else [parsed]
        retry_next = False
        for entry in candidates:
            if not isinstance(entry, dict):
                continue
            data = entry.get("data")
            if not isinstance(data, dict) or "viewer" not in data:
                continue
            viewer = data.get("viewer")
            if viewer is None:
                return 0
            usage_info = viewer.get("rpcs", {}).get("getUsageInfo") if isinstance(viewer, dict) else None
            if usage_info is None:
                errors = entry.get("errors") or []
                usage_errs = [
                    e for e in errors
                    if isinstance(e, dict) and e.get("path") == ["viewer", "rpcs", "getUsageInfo"]
                ]
                if usage_errs and all(
                    (e.get("extensions", {}).get("status", {}) or {}).get("code") in (7, 16)
                    for e in usage_errs
                ):
                    retry_next = True
                break
            pools = usage_info.get("pools") if isinstance(usage_info, dict) else None
            if isinstance(pools, list) and pools:
                now_iso = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                out_payload = {
                    "schema": "opl.fleet.fuel.sidecar.v1",
                    "provider": "gemini_app",
                    "updatedAt": now_iso,
                    "pools": pools,
                }
                atomic_write_0600(resolve_output_dir() / "gemini_app.json", out_payload)
                return 0
        if not retry_next:
            break
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
