"""Run the existing model catalog synchronization under the Bridge supervisor."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone


def resolve_gateway_config_path() -> Path:
    explicit = os.environ.get("OPL_BRIDGE_GATEWAY_CONFIG", "").strip()
    if explicit:
        return Path(explicit).expanduser()
    home = Path.home()
    opl_config_home = os.environ.get("OPL_CONFIG_HOME", "").strip()
    candidates: list[Path] = []
    if opl_config_home:
        candidates.append(Path(opl_config_home).expanduser() / "opl-fleet-bridge" / "config.json")
    if sys.platform == "darwin":
        opl_home = Path(os.environ.get("OPL_HOME", home / "Library" / "Application Support" / "OPL")).expanduser()
        candidates.extend([
            opl_home / "config" / "opl-fleet-bridge" / "config.json",
            home / "Library" / "Application Support" / "CodexModelManager" / "config.json",
        ])
    default_config_dir = Path(os.environ.get("LOCALAPPDATA", home / ".config"))
    candidates.extend([
        default_config_dir / "OPL" / "config" / "opl-fleet-bridge" / "config.json",
        default_config_dir / "opl" / "opl-fleet-bridge" / "config.json",
        default_config_dir / "CodexModelManager" / "config.json",
    ])
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    return candidates[0]


state = Path(os.environ["OPL_FLEET_BRIDGE_STATE_DIR"]) / "slots"
state.mkdir(parents=True, exist_ok=True)
while True:
    config = resolve_gateway_config_path()
    error = None
    if config.is_file():
        try:
            result = subprocess.run(
                [sys.executable, "-m", "codex_model_manager", "--config", str(config), "sync"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
            )
            if result.returncode:
                error = f"目录同步退出状态 {result.returncode}"
        except subprocess.TimeoutExpired:
            error = "目录同步超时"
    envelope = {
        "schema": "opl.fleet.bridge.slot.v1", "slotId": "gateway",
        "pid": os.getpid(), "priority": 40, "canLead": False,
        "appName": "OPL Fleet Bridge", "updatedAt": datetime.now(timezone.utc).isoformat(),
        "gateway": {"status": "ready" if config.is_file() and not error else "waiting", "lastError": error},
    }
    with tempfile.NamedTemporaryFile(mode="w", dir=state, delete=False) as pending:
        json.dump(envelope, pending)
    os.replace(pending.name, state / "gateway.json")
    time.sleep(15)
