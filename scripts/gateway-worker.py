"""Run the existing model catalog synchronization under the Bridge supervisor."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

state = Path(os.environ["OPL_FLEET_BRIDGE_STATE_DIR"]) / "slots"
state.mkdir(parents=True, exist_ok=True)
default_config_dir = Path(os.environ.get("LOCALAPPDATA", Path.home() / ".config"))
config = Path(os.environ.get(
    "OPL_BRIDGE_GATEWAY_CONFIG", default_config_dir / "CodexModelManager" / "config.json"
))
while True:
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
