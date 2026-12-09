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
from typing import Any
import urllib.error
import urllib.parse
import urllib.request

QUERY_ID = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg="
ENDPOINT = "https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
VARIABLES = {
    "includeUsageLimits": True,
    "g1Request": {"entrypoints": ["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},
    "workspaceRequest": {"recommendationsForSurfaceRequests": []},
}


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[override]
        return None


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


def atomic_write_0600(target: Path, payload: dict[str, Any]) -> None:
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


def _extract_balanced_json_values(raw: str) -> list[Any]:
    decoder = json.JSONDecoder()
    values: list[Any] = []
    idx = 0
    length = len(raw)
    while idx < length:
        ch = raw[idx]
        if ch not in ("{", "["):
            idx += 1
            continue
        try:
            obj, end = decoder.raw_decode(raw, idx)
            values.append(obj)
            idx = end
        except json.JSONDecodeError:
            idx += 1
    return values


def _extract_graphql_chunks(body: str) -> list[dict[str, Any]]:
    cleaned = body.lstrip()
    if cleaned.startswith(")]}'"):
        cleaned = cleaned[4:].lstrip()
    if not cleaned:
        return []

    top_values: list[Any] = []
    try:
        top_values.append(json.loads(cleaned))
    except json.JSONDecodeError:
        stripped = "\n".join(
            line[4:].lstrip() if line.lstrip().startswith(")]}'") else line
            for line in cleaned.splitlines()
        )
        top_values.extend(_extract_balanced_json_values(stripped))

    chunks: list[dict[str, Any]] = []

    def push_chunk(candidate: Any) -> None:
        if not isinstance(candidate, dict):
            return
        chunks.append(candidate)
        incremental = candidate.get("incremental")
        if isinstance(incremental, list):
            for inc in incremental:
                if isinstance(inc, dict):
                    chunks.append(inc)

    for val in top_values:
        if isinstance(val, list):
            for item in val:
                push_chunk(item)
        else:
            push_chunk(val)
    return chunks


def _normalize_pool_type(pool: dict[str, Any]) -> str:
    for key in ("poolType", "pool_type", "budgetPoolType", "budget_pool_type", "type"):
        val = pool.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip().upper()
    return ""


def _extract_pool_used_percent(pool: dict[str, Any]) -> float | None:
    direct = pool.get("usedPercent", pool.get("used_percent"))
    if isinstance(direct, (int, float)) and not isinstance(direct, bool) and direct >= 0:
        return min(100.0, max(0.0, float(direct)))
    frac_or_pct = pool.get("percentageUsed", pool.get("pct_used"))
    if isinstance(frac_or_pct, (int, float)) and not isinstance(frac_or_pct, bool) and frac_or_pct >= 0:
        val = float(frac_or_pct)
        scaled = val * 100.0 if val <= 1.0 else val
        return min(100.0, max(0.0, scaled))
    return None


def _normalize_iso_timestamp(raw: Any) -> str | None:
    if isinstance(raw, (int, float)) and not isinstance(raw, bool) and raw > 0:
        sec = float(raw) / 1000.0 if raw > 10_000_000_000 else float(raw)
        try:
            return dt.datetime.fromtimestamp(sec, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        except (OSError, OverflowError, ValueError):
            return None
    if isinstance(raw, str):
        trimmed = raw.strip()
        if trimmed:
            return trimmed
    return None


def _collect_usage_pools_from_data(
    node: Any,
    sink: list[dict[str, Any]],
    depth: int = 0,
) -> None:
    if not isinstance(node, dict) or depth > 8:
        return
    if "getUsageInfo" in node:
        usage_info = node.get("getUsageInfo")
        if isinstance(usage_info, dict):
            pools = usage_info.get("pools")
            if isinstance(pools, list):
                for item in pools:
                    if isinstance(item, dict):
                        sink.append(item)
    for key, child in node.items():
        if key in ("pools", "errors"):
            continue
        if isinstance(child, dict):
            _collect_usage_pools_from_data(child, sink, depth + 1)


def parse_gemini_graphql_response(
    body: str,
    now_iso: str | None = None,
) -> tuple[str, dict[str, Any] | None]:
    """Parses GEMINI_WEB_GRAPHQL responses (new `if_can_see_usage_limits` + `@defer` and legacy `viewer.rpcs`).

    Returns `(status, payload)` where `status` is one of:
    `'ok'`, `'retry_next_account'`, `'signed_out'`, or `'invalid'`.
    """
    chunks = _extract_graphql_chunks(body)
    if not chunks:
        return ("invalid", None)

    viewer_chunks = [
        c for c in chunks if isinstance(c.get("data"), dict) and "viewer" in c["data"]
    ]
    has_deferred_viewer_path = any(
        isinstance(c.get("path"), list) and len(c["path"]) > 0 and c["path"][0] == "viewer"
        for c in chunks
    )
    if not viewer_chunks and not has_deferred_viewer_path:
        return ("invalid", None)

    viewers: list[dict[str, Any]] = []
    for vc in viewer_chunks:
        viewer = vc["data"].get("viewer")
        if viewer is None:
            return ("signed_out", None)
        if not isinstance(viewer, dict):
            return ("invalid", None)
        viewers.append(viewer)

    raw_pools: list[dict[str, Any]] = []
    for chunk in chunks:
        data_obj = chunk.get("data")
        if isinstance(data_obj, dict):
            _collect_usage_pools_from_data(data_obj, raw_pools)
            path_list = chunk.get("path")
            if (
                isinstance(path_list, list)
                and "getUsageInfo" in path_list
                and isinstance(data_obj.get("pools"), list)
            ):
                for item in data_obj["pools"]:
                    if isinstance(item, dict):
                        raw_pools.append(item)

    pools: list[dict[str, Any]] = []
    seen_typed: set[str] = set()
    for pool in raw_pools:
        norm_type = _normalize_pool_type(pool)
        has_pct = _extract_pool_used_percent(pool) is not None
        if norm_type and has_pct:
            if norm_type in seen_typed:
                continue
            seen_typed.add(norm_type)
        pools.append(pool)

    def convert_window(tokens: tuple[str, ...], window_minutes: int) -> dict[str, Any] | None:
        matched = next(
            (
                p
                for p in pools
                if any(tok == _normalize_pool_type(p) or tok in _normalize_pool_type(p) for tok in tokens)
            ),
            None,
        )
        if matched is None:
            return None
        used_pct = _extract_pool_used_percent(matched)
        if used_pct is None:
            return None
        gxu = matched.get("gxu") if isinstance(matched.get("gxu"), dict) else {}
        resets_at = _normalize_iso_timestamp(
            gxu.get("windowRefreshesAt")
            or gxu.get("window_refreshes_at")
            or matched.get("windowRefreshesAt")
            or matched.get("window_refreshes_at")
            or matched.get("resetsAt")
            or matched.get("resets_at")
        )
        win: dict[str, Any] = {
            "windowMinutes": window_minutes,
            "usedPercent": used_pct,
        }
        if resets_at:
            win["resetsAt"] = resets_at
        return win

    primary = convert_window(("GXU_FIVE_HOURLY", "5H"), 300)
    secondary = convert_window(("GXU_WEEKLY", "WEEKLY"), 10_080)
    if primary is not None or secondary is not None:
        resolved_now = now_iso or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        out_payload: dict[str, Any] = {
            "schema": "opl.fleet.fuel.sidecar.v1",
            "provider": "gemini_app",
            "updatedAt": resolved_now,
            "pools": pools,
        }
        if primary is not None:
            out_payload["primary"] = primary
        if secondary is not None:
            out_payload["secondary"] = secondary
        return ("ok", out_payload)

    usage_errs: list[dict[str, Any]] = []
    for chunk in chunks:
        errors = chunk.get("errors")
        if not isinstance(errors, list):
            continue
        for err in errors:
            if not isinstance(err, dict):
                continue
            err_path = err.get("path")
            if isinstance(err_path, list) and "getUsageInfo" in err_path:
                usage_errs.append(err)

    if usage_errs and all(
        ((e.get("extensions") or {}).get("status") or {}).get("code") in (7, 16)
        for e in usage_errs
    ):
        return ("retry_next_account", None)

    if viewers and all(
        "if_can_see_usage_limits" in v and v.get("if_can_see_usage_limits") is None and "rpcs" not in v
        for v in viewers
    ):
        return ("retry_next_account", None)

    return ("invalid", None)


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

    base_origin = os.environ.get("OPL_GEMINI_WEB_ORIGIN", "https://gemini.google.com").rstrip("/")
    params = urllib.parse.urlencode(
        {
            "query_signature": QUERY_ID,
            "variables": json.dumps(VARIABLES, separators=(",", ":")),
        }
    )
    opener = urllib.request.build_opener(_NoRedirectHandler())

    for prefix in ("", "/u/1", "/u/2", "/u/3"):
        url = (
            f"{base_origin}{prefix}"
            f"/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?{params}"
        )
        req = urllib.request.Request(
            url,
            headers={
                "Cookie": raw_header,
                "Accept": "application/json",
                "Origin": "https://gemini.google.com",
                "Referer": "https://gemini.google.com/usage",
                "User-Agent": (
                    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
                ),
            },
            method="GET",
        )
        try:
            with opener.open(req, timeout=8) as resp:
                if resp.status < 200 or resp.status >= 300:
                    return 0
                body = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError:
            return 0
        except Exception:
            return 0

        if body.lstrip().startswith("<"):
            return 0

        status, out_payload = parse_gemini_graphql_response(body)
        if status == "ok" and out_payload is not None:
            atomic_write_0600(resolve_output_dir() / "gemini_app.json", out_payload)
            return 0
        if status == "retry_next_account":
            continue
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
