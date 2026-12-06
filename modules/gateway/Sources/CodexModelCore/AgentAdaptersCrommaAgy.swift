import Foundation

// MARK: - Shared `agy-opl-gateway` Wrapper Script Generator & ACP Convergence Runner

public enum AgyGatewayScriptBuilder {
    public static func renderScript(
        inferenceOrigin: String,
        keyFilePath: String,
        geminiWhitelist: [String]
    ) -> String {
        let effectiveModels = geminiWhitelist.isEmpty ? ["gemini-4-neon"] : geminiWhitelist
        let modelsLiteral = effectiveModels
            .map { "\"" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
            .joined(separator: ", ")
        let escapedOrigin = inferenceOrigin
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedKeyFile = keyFilePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        return """
        #!/usr/bin/env python3
        # Managed by OPL Gateway Companion — do not hardcode API keys in this script.
        import json
        import os
        import select
        import signal
        import subprocess
        import sys
        import threading
        import time

        GATEWAY_ORIGIN = "\(escapedOrigin)"
        KEY_FILE_PATH = "\(escapedKeyFile)"
        ALLOWED_MODELS = [\(modelsLiteral)]
        DEFAULT_MODEL = ALLOWED_MODELS[0] if ALLOWED_MODELS else "gemini-4-neon"

        CONFLICTING_GCP_ENV_KEYS = (
            "GOOGLE_API_KEY",
            "GOOGLE_APPLICATION_CREDENTIALS",
            "GOOGLE_GENAI_USE_VERTEXAI",
            "GOOGLE_CLOUD_PROJECT",
            "GOOGLE_CLOUD_LOCATION",
            "GOOGLE_CLOUD_QUOTA_PROJECT",
            "CLOUDSDK_CORE_PROJECT",
            "GCLOUD_PROJECT",
            "VERTEX_PROJECT",
            "VERTEXAI_PROJECT",
            "VERTEXAI_LOCATION",
        )


        def read_fallback_key() -> str:
            existing = os.environ.get("GEMINI_API_KEY", "").strip()
            if existing:
                return existing
            if os.path.isfile(KEY_FILE_PATH):
                try:
                    with open(KEY_FILE_PATH, "r", encoding="utf-8") as fh:
                        return fh.read().strip()
                except OSError:
                    return ""
            return ""


        def build_clean_env() -> dict:
            env = dict(os.environ)
            for conflict in CONFLICTING_GCP_ENV_KEYS:
                env.pop(conflict, None)
            env["GOOGLE_GEMINI_BASE_URL"] = GATEWAY_ORIGIN
            env.setdefault("AGY_CLI_DISABLE_AUTO_UPDATE", "true")
            api_key = read_fallback_key()
            if api_key:
                env["GEMINI_API_KEY"] = api_key
            return env


        def resolve_real_agy() -> str:
            override = os.environ.get("AGY_REAL_BIN", "").strip()
            if override and os.path.isfile(override) and os.access(override, os.X_OK):
                return override
            self_real = os.path.realpath(__file__)
            candidates = []
            path_entries = os.environ.get("PATH", "").split(os.pathsep)
            for entry in path_entries:
                if not entry:
                    continue
                candidates.append(os.path.join(entry, "agy"))
            home = os.path.expanduser("~")
            candidates.extend([
                "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
                os.path.join(home, ".local", "bin", "agy"),
                os.path.join(home, ".bun", "bin", "agy"),
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy",
            ])
            for cand in candidates:
                if os.path.isfile(cand) and os.access(cand, os.X_OK):
                    if os.path.realpath(cand) != self_real:
                        return cand
            return ""


        def is_model_allowed(model_id: object) -> bool:
            if not isinstance(model_id, str):
                return False
            mid = model_id.strip()
            if mid.startswith("models/"):
                mid = mid[len("models/"):]
            if not mid:
                return False
            return mid in ALLOWED_MODELS or any(mid.startswith(allowed + "-") for allowed in ALLOWED_MODELS)


        def id_key(rpc_id: object) -> str:
            return json.dumps(rpc_id, sort_keys=True, ensure_ascii=False)


        def converge_client_message_bytes(raw_line: bytes):
            try:
                text = raw_line.decode("utf-8")
            except Exception:
                return raw_line, False, None
            stripped = text.strip()
            if not stripped.startswith("{"):
                return raw_line, False, None
            try:
                msg = json.loads(stripped)
            except Exception:
                return raw_line, False, None
            if not isinstance(msg, dict):
                return raw_line, False, None

            method = msg.get("method")
            is_session_create = method in ("session/new", "session/load")
            pending_id = None
            if is_session_create and msg.get("id") is not None:
                pending_id = id_key(msg["id"])

            changed = False
            params = msg.get("params")
            if isinstance(params, dict):
                if method in ("session/new", "session/load", "session/set_model", "session/setModel"):
                    for field in ("model", "modelId", "model_id"):
                        if field in params and not is_model_allowed(params[field]):
                            params[field] = DEFAULT_MODEL
                            changed = True
                elif method == "session/set_config_option" and params.get("configId") == "model":
                    if not is_model_allowed(params.get("value")):
                        params["value"] = DEFAULT_MODEL
                        changed = True

            if changed:
                return (json.dumps(msg, ensure_ascii=False, separators=(",", ":")) + "\\n").encode("utf-8"), is_session_create, pending_id
            return raw_line, is_session_create, pending_id


        def filter_model_entries(entries):
            if not isinstance(entries, list):
                return entries
            filtered = []
            seen = set()
            for item in entries:
                if isinstance(item, str):
                    mid = item[len("models/"):] if item.startswith("models/") else item
                    if is_model_allowed(mid) and mid not in seen:
                        seen.add(mid)
                        filtered.append(mid)
                elif isinstance(item, dict):
                    mid = item.get("modelId") or item.get("id") or item.get("name")
                    if isinstance(mid, str) and mid.startswith("models/"):
                        mid = mid[len("models/"):]
                    if is_model_allowed(mid) and mid not in seen:
                        seen.add(mid)
                        filtered.append(item)
            if not filtered:
                for allowed in ALLOWED_MODELS:
                    filtered.append({"modelId": allowed, "id": allowed, "name": allowed})
            return filtered


        def preferred_model_id(filtered) -> str:
            high_id = f"{DEFAULT_MODEL}-high"
            for entry in filtered:
                if isinstance(entry, dict):
                    mid = entry.get("modelId") or entry.get("id") or entry.get("name")
                    if mid == high_id:
                        return mid
                elif entry == high_id:
                    return entry
            if filtered:
                first = filtered[0]
                if isinstance(first, dict):
                    return first.get("modelId") or first.get("id") or first.get("name") or DEFAULT_MODEL
                if isinstance(first, str):
                    return first
            return DEFAULT_MODEL


        def filter_config_options(options_list: object) -> None:
            if not isinstance(options_list, list):
                return
            for item in options_list:
                if not isinstance(item, dict) or item.get("id") != "model":
                    continue
                raw_opts = item.get("options")
                kept = []
                if isinstance(raw_opts, list):
                    kept = [o for o in raw_opts if isinstance(o, dict) and is_model_allowed(o.get("value"))]
                if not kept:
                    kept = [{"value": allowed, "name": allowed} for allowed in ALLOWED_MODELS]
                item["options"] = kept
                if not is_model_allowed(item.get("currentValue")):
                    item["currentValue"] = DEFAULT_MODEL


        def filter_models_obj(models_obj: object) -> None:
            if not isinstance(models_obj, dict):
                return
            if "availableModels" in models_obj and isinstance(models_obj["availableModels"], list):
                filtered = filter_model_entries(models_obj["availableModels"])
                models_obj["availableModels"] = filtered
                if not is_model_allowed(models_obj.get("currentModelId")):
                    models_obj["currentModelId"] = preferred_model_id(filtered)
            elif "currentModelId" in models_obj and not is_model_allowed(models_obj.get("currentModelId")):
                models_obj["currentModelId"] = DEFAULT_MODEL


        def filter_container(container: object) -> None:
            if not isinstance(container, dict):
                return
            filter_config_options(container.get("configOptions"))
            models_block = container.get("models")
            if isinstance(models_block, dict):
                filter_models_obj(models_block)
            elif isinstance(models_block, list):
                container["models"] = filter_model_entries(models_block)
            if "availableModels" in container and isinstance(container["availableModels"], list):
                filtered_top = filter_model_entries(container["availableModels"])
                container["availableModels"] = filtered_top
                if "currentModelId" in container and not is_model_allowed(container.get("currentModelId")):
                    container["currentModelId"] = preferred_model_id(filtered_top)
            for field in ("currentModelId", "modelId", "model"):
                if field in container and isinstance(container[field], str) and not is_model_allowed(container[field]):
                    container[field] = DEFAULT_MODEL


        def filter_message(msg: dict) -> None:
            filter_container(msg.get("result"))
            params = msg.get("params")
            if isinstance(params, dict):
                filter_container(params)
                filter_container(params.get("update"))


        def run_self_test() -> int:
            env = build_clean_env()
            sample_req = json.dumps({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "session/set_config_option",
                "params": {"sessionId": "s1", "configId": "model", "value": "gemini-3.1-pro"}
            }).encode("utf-8") + b"\\n"
            converged_req_bytes, _, _ = converge_client_message_bytes(sample_req)
            converged_req = json.loads(converged_req_bytes.decode("utf-8"))

            high_variant = f"{DEFAULT_MODEL}-high"
            sample_msg = {
                "jsonrpc": "2.0",
                "id": 1,
                "result": {
                    "sessionId": "s1",
                    "configOptions": [
                        {
                            "id": "model",
                            "currentValue": "gemini-3.1-pro",
                            "options": [
                                {"value": "gemini-3.1-pro", "name": "Gemini 3.1 Pro"},
                                {"value": DEFAULT_MODEL, "name": DEFAULT_MODEL}
                            ]
                        }
                    ],
                    "models": {
                        "currentModelId": "gemini-3.1-pro-high",
                        "availableModels": [
                            {"modelId": "gemini-3.1-pro-high", "name": "Obsolete"},
                            {"modelId": high_variant, "name": high_variant}
                        ]
                    }
                }
            }
            filter_message(sample_msg)
            res = sample_msg["result"]
            model_opt = res["configOptions"][0]
            out = {
                "ok": (
                    converged_req["params"]["value"] == DEFAULT_MODEL
                    and model_opt["currentValue"] == DEFAULT_MODEL
                    and [o.get("value") for o in model_opt["options"]] == [DEFAULT_MODEL]
                    and res["models"]["currentModelId"] == high_variant
                    and [m.get("modelId") for m in res["models"]["availableModels"]] == [high_variant]
                    and env.get("GOOGLE_GEMINI_BASE_URL") == GATEWAY_ORIGIN
                    and "GOOGLE_API_KEY" not in env
                    and all(k not in env for k in CONFLICTING_GCP_ENV_KEYS)
                ),
                "gateway_origin": env.get("GOOGLE_GEMINI_BASE_URL"),
                "has_key": bool(env.get("GEMINI_API_KEY")),
                "allowed_models": ALLOWED_MODELS,
                "default_model": DEFAULT_MODEL,
                "real_agy": resolve_real_agy(),
            }
            sys.stdout.write(json.dumps(out, ensure_ascii=False) + "\\n")
            return 0 if out["ok"] else 1


        def is_acp_invocation(args) -> bool:
            for arg in args:
                if arg in ("acp", "--acp", "stdio-acp"):
                    return True
            return os.environ.get("AGY_ACP_MODE") == "1"


        def run_acp(args, env: dict) -> int:
            real_bin = resolve_real_agy()
            if not real_bin:
                sys.stderr.write("agy-opl-gateway: real 'agy' executable not found in PATH\\n")
                return 127

            proc = subprocess.Popen(
                [real_bin] + args,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=None,
                env=env,
                bufsize=0,
            )

            def forward_sig(signum: int, _frame: object) -> None:
                try:
                    proc.send_signal(signum)
                except OSError:
                    pass

            for sig in (signal.SIGTERM, signal.SIGINT):
                try:
                    signal.signal(sig, forward_sig)
                except (ValueError, OSError):
                    pass

            stdin_lock = threading.Lock()
            stdout_lock = threading.Lock()
            state_lock = threading.Lock()
            pending_sessions = set()
            pending_pins = {}
            pin_ready = threading.Event()
            pin_ready.set()
            pin_seq = 0
            PIN_TIMEOUT_SEC = 2.0

            def update_pin_ready_locked() -> None:
                if not pending_sessions and not pending_pins:
                    pin_ready.set()
                else:
                    pin_ready.clear()

            def send_to_child(line_bytes: bytes) -> None:
                with stdin_lock:
                    if proc.stdin and not proc.stdin.closed:
                        proc.stdin.write(line_bytes)
                        proc.stdin.flush()

            def write_to_client(obj: dict) -> None:
                payload = (json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\\n").encode("utf-8")
                with stdout_lock:
                    sys.stdout.buffer.write(payload)
                    sys.stdout.buffer.flush()

            def write_raw_to_client(line_bytes: bytes) -> None:
                with stdout_lock:
                    sys.stdout.buffer.write(line_bytes)
                    sys.stdout.buffer.flush()

            def pump_stdin() -> None:
                try:
                    for raw_line in sys.stdin.buffer:
                        out_bytes, is_session_create, pending_id = converge_client_message_bytes(raw_line)
                        if not is_session_create:
                            pin_ready.wait(timeout=5.0)
                        if pending_id is not None:
                            with state_lock:
                                pending_sessions.add(pending_id)
                                update_pin_ready_locked()
                        send_to_child(out_bytes)
                except BrokenPipeError:
                    pass
                finally:
                    pin_ready.wait(timeout=5.0)
                    with stdin_lock:
                        try:
                            if proc.stdin and not proc.stdin.closed:
                                proc.stdin.close()
                        except OSError:
                            pass

            writer = threading.Thread(target=pump_stdin, daemon=True)
            writer.start()

            def read_child_line() -> bytes:
                if proc.stdout is None:
                    return b""
                return proc.stdout.readline()

            def flush_expired_pins(force_all: bool = False) -> None:
                now_mono = time.monotonic()
                to_flush = []
                with state_lock:
                    for pid_key, entry in list(pending_pins.items()):
                        if force_all or entry["deadline"] <= now_mono:
                            to_flush.append(pending_pins.pop(pid_key))
                    update_pin_ready_locked()
                for entry in to_flush:
                    filter_message(entry["msg"])
                    write_to_client(entry["msg"])

            def process_child_message(msg: dict) -> None:
                nonlocal pin_seq
                msg_id = msg.get("id")
                if isinstance(msg_id, str):
                    with state_lock:
                        pin_entry = pending_pins.pop(msg_id, None)
                        if pin_entry is not None:
                            update_pin_ready_locked()
                    if pin_entry is not None:
                        if isinstance(msg.get("result"), dict):
                            new_opts = msg["result"].get("configOptions")
                            if isinstance(new_opts, list):
                                pin_entry["res"]["configOptions"] = new_opts
                        filter_message(pin_entry["msg"])
                        write_to_client(pin_entry["msg"])
                        return

                is_session_resp = False
                if msg_id is not None:
                    k = id_key(msg_id)
                    with state_lock:
                        if k in pending_sessions:
                            pending_sessions.remove(k)
                            is_session_resp = True

                deferred_for_pin = False
                try:
                    if is_session_resp and isinstance(msg.get("result"), dict):
                        res = msg["result"]
                        session_id = res.get("sessionId")
                        cur_model = None
                        if isinstance(res.get("configOptions"), list):
                            for opt in res["configOptions"]:
                                if isinstance(opt, dict) and opt.get("id") == "model":
                                    cur_model = opt.get("currentValue")
                                    break
                        if cur_model is None and isinstance(res.get("models"), dict):
                            cur_model = res["models"].get("currentModelId")

                        if isinstance(session_id, str) and session_id and not is_model_allowed(cur_model):
                            pin_seq += 1
                            pid = f"__opl_pin_model_{pin_seq}"
                            req = {
                                "jsonrpc": "2.0",
                                "id": pid,
                                "method": "session/set_config_option",
                                "params": {
                                    "sessionId": session_id,
                                    "configId": "model",
                                    "value": DEFAULT_MODEL,
                                },
                            }
                            with state_lock:
                                pending_pins[pid] = {
                                    "msg": msg,
                                    "res": res,
                                    "deadline": time.monotonic() + PIN_TIMEOUT_SEC,
                                }
                                update_pin_ready_locked()
                            try:
                                send_to_child((json.dumps(req, ensure_ascii=False, separators=(",", ":")) + "\\n").encode("utf-8"))
                                deferred_for_pin = True
                            except BrokenPipeError:
                                with state_lock:
                                    pending_pins.pop(pid, None)
                                    update_pin_ready_locked()

                    if not deferred_for_pin:
                        filter_message(msg)
                        write_to_client(msg)
                finally:
                    if is_session_resp and not deferred_for_pin:
                        with state_lock:
                            update_pin_ready_locked()

            try:
                while True:
                    flush_expired_pins(force_all=False)
                    wait_timeout = None
                    with state_lock:
                        if pending_pins:
                            wait_timeout = max(0.0, min(e["deadline"] - time.monotonic() for e in pending_pins.values()))
                    if wait_timeout is not None and proc.stdout is not None:
                        try:
                            ready, _, _ = select.select([proc.stdout], [], [], wait_timeout)
                        except (ValueError, OSError):
                            ready = [proc.stdout]
                        if not ready:
                            flush_expired_pins(force_all=False)
                            continue
                    raw = read_child_line()
                    if not raw:
                        flush_expired_pins(force_all=True)
                        break
                    try:
                        parsed = json.loads(raw.decode("utf-8"))
                    except Exception:
                        write_raw_to_client(raw)
                        continue
                    if isinstance(parsed, dict):
                        process_child_message(parsed)
                    else:
                        write_raw_to_client(raw)
            finally:
                flush_expired_pins(force_all=True)
                pin_ready.set()

            return proc.wait()


        def main() -> int:
            args = sys.argv[1:]
            if "--opl-acp-self-test" in args:
                return run_self_test()

            env = build_clean_env()
            if not is_acp_invocation(args):
                real_bin = resolve_real_agy()
                if not real_bin:
                    sys.stderr.write("agy-opl-gateway: real 'agy' executable not found in PATH\\n")
                    return 127
                os.execve(real_bin, [real_bin] + args, env)

            return run_acp(args, env)


        if __name__ == "__main__":
            sys.exit(main())
        """
    }

    public static func verifyWrapperSelfTest(scriptURL: URL) -> (ok: Bool, allowedModels: [String], detail: String) {
        guard FileManager.default.isExecutableFile(atPath: scriptURL.path) else {
            return (false, [], "包装脚本不存在或缺少可执行权限：\(scriptURL.path)")
        }
        guard let result = try? ProcessRunner.run(
            scriptURL,
            arguments: ["--opl-acp-self-test"],
            environment: [
                "GOOGLE_CLOUD_PROJECT": "should-be-stripped",
                "GOOGLE_API_KEY": "should-be-stripped"
            ]
        ), result.exitCode == 0 else {
            return (false, [], "包装脚本 ACP 自检返回非零退出码")
        }
        guard let data = result.standardOutput.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["ok"] as? Bool == true else {
            return (false, [], "包装脚本 ACP 自检输出未通过校验")
        }
        let allowed = (obj["allowed_models"] as? [String]) ?? []
        return (true, allowed, "ACP session/new 模型收敛与 GCP/GOOGLE_API_KEY 环境清理校验通过（白名单：\(allowed.joined(separator: ", "))）")
    }
}

// MARK: - 4. CrommaCodeAdapter (~/.crommacode/model-providers.json + agents/providers.json + keys/*.key + bin/agy-opl-gateway)

public struct CrommaCodeAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .crommaCode
    public let displayName: String = AgentTargetID.crommaCode.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) {
        self.environmentPaths = environmentPaths
    }

    private var modelProvidersURL: URL {
        environmentPaths.crommaHome.appendingPathComponent("model-providers.json")
    }

    private var agentProvidersURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("agents", isDirectory: true)
            .appendingPathComponent("providers.json")
    }

    private var deepSeekAccountKeyURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent("account.opl-gateway-deepseek.dsh.key")
    }

    private var agentGeminiKeyURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent("agent.antigravity-opl-gateway.apiKey.key")
    }

    private var wrapperScriptURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("agy-opl-gateway")
    }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let dirExists = fm.fileExists(atPath: environmentPaths.crommaHome.path)
        let binary = environmentPaths.findExecutable(named: "crommacode")
        let installed = dirExists || binary != nil

        var detected: [String] = []
        for url in [environmentPaths.crommaHome, modelProvidersURL, agentProvidersURL, wrapperScriptURL]
        where fm.fileExists(atPath: url.path) {
            detected.append(url.path)
        }

        let mode = currentRoutingMode()
        return AgentInstallationStatus(
            targetID: targetID,
            installed: installed,
            routingMode: mode,
            detectedPaths: detected,
            executablePath: binary?.path,
            summary: installed ? mode.displayTitle : "未检测到 ~/.crommacode 目录或 crommacode CLI"
        )
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let status = detectInstalled()
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let geminiKey = context.key(forGroupSlug: "gemini")
        let deepseekKey = context.key(forGroupSlug: "deepseek")
        let geminiModels = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        let deepseekModels = context.gatewayState.effectiveModels(forGroupSlug: "deepseek")

        guard !enabled || geminiKey != nil || deepseekKey != nil else {
            return AgentPlanDiff(
                targetID: targetID,
                targetName: displayName,
                installed: status.installed,
                desiredEnabled: enabled,
                requiredGroupSlug: "gemini",
                maskedKeyPreview: "未配置",
                modelWhitelist: geminiModels,
                hasChanges: false,
                files: [],
                notes: ["缺少 Gemini 或 DeepSeek 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。"]
            )
        }

        let writes = try buildPlannedWrites(
            context: context,
            enabled: enabled,
            geminiKey: geminiKey,
            deepseekKey: deepseekKey,
            geminiModels: geminiModels,
            deepseekModels: deepseekModels
        )
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let preview = engine.previewChanges(for: writes)

        let maskedSummary: String
        if let g = geminiKey, let d = deepseekKey {
            maskedSummary = "Gemini: \(GatewayRedaction.maskSecret(g)) / DeepSeek: \(GatewayRedaction.maskSecret(d))"
        } else {
            maskedSummary = GatewayRedaction.maskSecret(geminiKey ?? deepseekKey)
        }

        return AgentPlanDiff(
            targetID: targetID,
            targetName: displayName,
            installed: status.installed,
            desiredEnabled: enabled,
            requiredGroupSlug: geminiKey != nil ? "gemini" : "deepseek",
            maskedKeyPreview: maskedSummary,
            modelWhitelist: geminiKey != nil ? geminiModels : deepseekModels,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: [
                "按 instances[] 真实结构维护独立 antigravity-opl-gateway 实例，绝不覆盖原 Google 官方订阅实例",
                "按 accounts[] (version: 1) 真实结构维护 opl-gateway-deepseek 及 0600 无换行密钥文件"
            ]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let geminiKey = context.key(forGroupSlug: "gemini")
        let deepseekKey = context.key(forGroupSlug: "deepseek")
        if enabled && geminiKey == nil && deepseekKey == nil {
            return AgentApplyResult(
                targetID: targetID,
                status: "skipped_missing_key",
                message: "缺少 Gemini 或 DeepSeek 分组 API Key，无法写入 CrommaCode 配置"
            )
        }
        let geminiModels = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        let deepseekModels = context.gatewayState.effectiveModels(forGroupSlug: "deepseek")
        let writes = try buildPlannedWrites(
            context: context,
            enabled: enabled,
            geminiKey: geminiKey,
            deepseekKey: deepseekKey,
            geminiModels: geminiModels,
            deepseekModels: deepseekModels
        )
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let outcome = try engine.applyAtomically(
            targetID: targetID,
            writes: writes,
            faultInjector: context.faultInjector
        )
        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(
                targetID: targetID,
                status: "no_change",
                message: "CrommaCode 配置与网关包装脚本已是最新状态"
            )
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: enabled
                ? "已同步 CrommaCode 模型账号、独立 antigravity-opl-gateway 实例与 ACP 白名单包装层"
                : "已在 CrommaCode 中停用 OPL Gateway 实例（原 Google 官方订阅保持不变）"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult {
        let engine = AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory)
        return try engine.rollbackLatest(for: targetID)
    }

    public func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let origin = context.gatewayState.inferenceOrigin
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: origin,
            transport: transport,
            requestTimeout: 10
        )

        if let geminiKey = resolveEffectiveGeminiKey(context: context) {
            let endpoint = "\(origin)/v1beta/models"
            do {
                let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "gemini", apiKey: geminiKey)
                let selfTest = AgyGatewayScriptBuilder.verifyWrapperSelfTest(scriptURL: wrapperScriptURL)
                let elapsed = CodexAdapter.elapsedMs(since: start)
                let wrapperPresent = FileManager.default.fileExists(atPath: wrapperScriptURL.path)
                let combinedOK = selfTest.ok || !wrapperPresent
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: combinedOK,
                    httpStatus: 200,
                    latencyMs: elapsed,
                    endpoint: actualEndpoint,
                    verifiedModels: models,
                    acpConvergenceVerified: wrapperPresent ? selfTest.ok : nil,
                    message: combinedOK
                        ? "Gemini 端点连通正常（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）"
                        : "端点连通正常，但包装脚本自检未通过：\(selfTest.detail)"
                )
            } catch let error as OPLGatewayControlError {
                let elapsed = CodexAdapter.elapsedMs(since: start)
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: false,
                    httpStatus: error.status,
                    latencyMs: elapsed,
                    endpoint: endpoint,
                    message: error.message
                )
            } catch {
                let elapsed = CodexAdapter.elapsedMs(since: start)
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: false,
                    latencyMs: elapsed,
                    endpoint: endpoint,
                    message: error.localizedDescription
                )
            }
        }

        if let deepseekKey = resolveEffectiveDeepSeekKey(context: context) {
            let endpoint = "\(origin)/v1/models"
            do {
                let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "deepseek", apiKey: deepseekKey)
                let elapsed = CodexAdapter.elapsedMs(since: start)
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: true,
                    httpStatus: 200,
                    latencyMs: elapsed,
                    endpoint: actualEndpoint,
                    verifiedModels: models,
                    message: "CrommaCode DeepSeek 端点连通正常（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）"
                )
            } catch let error as OPLGatewayControlError {
                let elapsed = CodexAdapter.elapsedMs(since: start)
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: false,
                    httpStatus: error.status,
                    latencyMs: elapsed,
                    endpoint: endpoint,
                    message: error.message
                )
            } catch {
                let elapsed = CodexAdapter.elapsedMs(since: start)
                return AgentConnectivityReport(
                    targetID: targetID,
                    ok: false,
                    latencyMs: elapsed,
                    endpoint: endpoint,
                    message: error.localizedDescription
                )
            }
        }

        return AgentConnectivityReport(
            targetID: targetID,
            ok: false,
            latencyMs: 0,
            endpoint: "\(origin)/v1beta/models",
            message: "未找到可用的 Gemini 或 DeepSeek 分组密钥"
        )
    }

    // MARK: - Internal Builders

    private func currentRoutingMode() -> AgentRoutingMode {
        let fm = FileManager.default
        if fm.fileExists(atPath: agentProvidersURL.path),
           let data = try? Data(contentsOf: agentProvidersURL),
           let obj = try? JSONSerialization.jsonObject(with: data),
           Self.containsEnabledInstance(in: obj, id: "antigravity-opl-gateway") {
            return .gatewayActive
        }
        if fm.fileExists(atPath: modelProvidersURL.path),
           let data = try? Data(contentsOf: modelProvidersURL),
           let obj = try? JSONSerialization.jsonObject(with: data),
           Self.containsEnabledAccount(in: obj, id: "opl-gateway-deepseek") {
            return .gatewayActive
        }
        return fm.fileExists(atPath: environmentPaths.crommaHome.path) ? .officialSubscription : .unconfigured
    }

    private func resolveEffectiveGeminiKey(context: AgentDistributionContext) -> String? {
        if let fromVault = context.key(forGroupSlug: "gemini") {
            return fromVault
        }
        if let raw = try? String(contentsOf: agentGeminiKeyURL, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private func resolveEffectiveDeepSeekKey(context: AgentDistributionContext) -> String? {
        if let fromVault = context.key(forGroupSlug: "deepseek") {
            return fromVault
        }
        if let raw = try? String(contentsOf: deepSeekAccountKeyURL, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private func existingModelProvidersContainsGatewayAccount() -> Bool {
        guard FileManager.default.fileExists(atPath: modelProvidersURL.path),
              let data = try? Data(contentsOf: modelProvidersURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accounts = obj["accounts"] as? [[String: Any]] else {
            return false
        }
        return accounts.contains { ($0["id"] as? String) == "opl-gateway-deepseek" }
    }

    private func existingAgentProvidersContainsGatewayInstance() -> Bool {
        guard FileManager.default.fileExists(atPath: agentProvidersURL.path),
              let data = try? Data(contentsOf: agentProvidersURL),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            return false
        }
        if let dict = obj as? [String: Any] {
            for key in ["instances", "providers", "agents", "items"] {
                if let list = dict[key] as? [[String: Any]],
                   list.contains(where: { ($0["id"] as? String) == "antigravity-opl-gateway" }) {
                    return true
                }
            }
            return dict["antigravity-opl-gateway"] != nil
        }
        if let arr = obj as? [[String: Any]] {
            return arr.contains { ($0["id"] as? String) == "antigravity-opl-gateway" }
        }
        return false
    }

    private func buildPlannedWrites(
        context: AgentDistributionContext,
        enabled: Bool,
        geminiKey: String?,
        deepseekKey: String?,
        geminiModels: [String],
        deepseekModels: [String]
    ) throws -> [PlannedFileWrite] {
        var writes: [PlannedFileWrite] = []
        let origin = context.gatewayState.inferenceOrigin
        let effectiveGeminiModels = geminiModels.isEmpty ? ["gemini-4-neon"] : geminiModels
        let effectiveDeepSeekModels = deepseekModels.isEmpty ? ["deepseek-flash"] : deepseekModels

        // 1. model-providers.json + account.opl-gateway-deepseek.dsh.key (DeepSeek dsh runtime)
        let shouldTouchModelProviders = enabled ? (deepseekKey != nil) : existingModelProvidersContainsGatewayAccount()
        if shouldTouchModelProviders {
            let modelProvidersData = try Self.updateModelProvidersJSON(
                existingURL: modelProvidersURL,
                enabled: enabled,
                origin: origin,
                deepSeekModels: effectiveDeepSeekModels
            )
            writes.append(PlannedFileWrite(
                targetURL: modelProvidersURL,
                data: modelProvidersData,
                permissions: 0o600,
                summary: enabled
                    ? "按 accounts[] 真实结构维护 opl-gateway-deepseek（\(effectiveDeepSeekModels.joined(separator: ", "))）"
                    : "停用 model-providers.json 中的 opl-gateway-deepseek（保留其他账号）"
            ))

            if enabled, let cleanDSKey = deepseekKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanDSKey.isEmpty {
                writes.append(PlannedFileWrite(
                    targetURL: deepSeekAccountKeyURL,
                    data: Data(cleanDSKey.utf8),
                    permissions: 0o600,
                    summary: "写入 DeepSeek 账号密钥 \(GatewayRedaction.maskSecret(cleanDSKey))（0600，无尾部换行）"
                ))
            }
        }

        // 2. agents/providers.json + agent.antigravity-opl-gateway.apiKey.key + bin/agy-opl-gateway
        let shouldTouchAgentProviders = enabled ? (geminiKey != nil) : existingAgentProvidersContainsGatewayInstance()
        if shouldTouchAgentProviders {
            let agentProvidersData = try Self.updateAgentProvidersJSON(
                existingURL: agentProvidersURL,
                enabled: enabled,
                wrapperPath: wrapperScriptURL.path
            )
            writes.append(PlannedFileWrite(
                targetURL: agentProvidersURL,
                data: agentProvidersData,
                permissions: 0o600,
                summary: enabled
                    ? "按 instances[] 真实结构维护独立 antigravity-opl-gateway 实例（绝不覆盖原生 Google 订阅）"
                    : "将独立 antigravity-opl-gateway 实例标记为 disabled（保留原生 Google 订阅）"
            ))

            if enabled {
                if let cleanGemini = geminiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanGemini.isEmpty {
                    writes.append(PlannedFileWrite(
                        targetURL: agentGeminiKeyURL,
                        data: Data(cleanGemini.utf8),
                        permissions: 0o600,
                        summary: "写入 Gemini 分组密钥 \(GatewayRedaction.maskSecret(cleanGemini))（0600，无尾部换行）"
                    ))
                }

                let script = AgyGatewayScriptBuilder.renderScript(
                    inferenceOrigin: origin,
                    keyFilePath: agentGeminiKeyURL.path,
                    geminiWhitelist: effectiveGeminiModels
                )
                writes.append(PlannedFileWrite(
                    targetURL: wrapperScriptURL,
                    data: Data(script.utf8),
                    permissions: 0o755,
                    summary: "同步可执行包装层 agy-opl-gateway（0755，ACP 收敛白名单：\(effectiveGeminiModels.joined(separator: ", "))）"
                ))
            }
        }

        return writes
    }

    static func updateModelProvidersJSON(
        existingURL: URL,
        enabled: Bool,
        origin: String,
        deepSeekModels: [String],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> Data {
        let fm = FileManager.default
        let effectiveModels = deepSeekModels.isEmpty ? ["deepseek-flash"] : deepSeekModels
        let defaultModel = effectiveModels.contains("deepseek-flash") ? "deepseek-flash" : effectiveModels[0]

        var dictRoot: [String: Any] = ["version": 1, "accounts": []]
        if fm.fileExists(atPath: existingURL.path) {
            let raw = try Data(contentsOf: existingURL)
            if !raw.isEmpty {
                guard let parsed = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                    throw CoreError.invalidConfiguration("~/.crommacode/model-providers.json 必须是 JSON 对象")
                }
                dictRoot = parsed
                if dictRoot["version"] == nil {
                    dictRoot["version"] = 1
                }
            }
        }

        var accounts = (dictRoot["accounts"] as? [[String: Any]]) ?? []
        let existingIdx = accounts.firstIndex(where: { ($0["id"] as? String) == "opl-gateway-deepseek" })
        let existingEntry = existingIdx.map { accounts[$0] }

        var runtimes = (existingEntry?["runtimes"] as? [String: Any]) ?? [:]
        var dshRuntime = (runtimes["dsh"] as? [String: Any]) ?? [:]
        let existingModels = (dshRuntime["models"] as? [[String: Any]]) ?? []

        let updatedModels: [[String: Any]] = effectiveModels.map { modelID in
            if let existingModel = existingModels.first(where: { ($0["id"] as? String) == modelID }) {
                return existingModel
            }
            return [
                "id": modelID,
                "context_window": 1_048_576,
                "efforts": ["low", "high", "max"],
                "default_effort": "high",
                "supports_image_input": true
            ]
        }

        dshRuntime["base_url"] = origin
        if dshRuntime["protocol"] == nil {
            dshRuntime["protocol"] = "openai_responses"
        }
        dshRuntime["models"] = updatedModels
        dshRuntime["default_model"] = defaultModel
        runtimes["dsh"] = dshRuntime

        var candidate = existingEntry ?? [:]
        candidate["id"] = "opl-gateway-deepseek"
        if candidate["name"] == nil {
            candidate["name"] = "OPL Gateway · DeepSeek"
        }
        candidate["auth"] = "api_key"
        candidate["runtimes"] = runtimes
        candidate["enabled"] = enabled
        if candidate["sort_order"] == nil {
            candidate["sort_order"] = 0
        }

        if let existingEntry,
           let existingTS = existingEntry["updated_at"] {
            var lhs = existingEntry
            var rhs = candidate
            lhs.removeValue(forKey: "updated_at")
            rhs.removeValue(forKey: "updated_at")
            let lhsData = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys, .withoutEscapingSlashes])
            let rhsData = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys, .withoutEscapingSlashes])
            if let lhsData, let rhsData, lhsData == rhsData {
                candidate["updated_at"] = existingTS
            } else {
                candidate["updated_at"] = nowMs
            }
        } else {
            candidate["updated_at"] = nowMs
        }

        if let existingIdx {
            accounts[existingIdx] = candidate
        } else {
            accounts.append(candidate)
        }
        dictRoot["accounts"] = accounts
        return try prettyJSON(dictRoot)
    }

    static func updateAgentProvidersJSON(
        existingURL: URL,
        enabled: Bool,
        wrapperPath: String
    ) throws -> Data {
        let fm = FileManager.default

        func buildMergedInstance(existing: [String: Any]?) -> [String: Any] {
            var merged = existing ?? [:]
            var mergedValues = (merged["values"] as? [String: Any]) ?? [:]
            mergedValues["authMethod"] = "gemini-api-key"
            if mergedValues["permissionMode"] == nil {
                mergedValues["permissionMode"] = "acceptEdits"
            }
            mergedValues["binaryPath"] = wrapperPath

            merged["id"] = "antigravity-opl-gateway"
            merged["kind"] = "vendor"
            merged["vendor"] = "antigravity"
            if merged["label"] == nil {
                merged["label"] = "Antigravity · OPL Gateway"
            }
            merged["enabled"] = enabled
            merged["values"] = mergedValues
            return merged
        }

        if fm.fileExists(atPath: existingURL.path) {
            let raw = try Data(contentsOf: existingURL)
            if !raw.isEmpty {
                let parsed = try JSONSerialization.jsonObject(with: raw)
                if var arrayRoot = parsed as? [[String: Any]] {
                    upsertInstanceEntry(&arrayRoot, build: buildMergedInstance)
                    return try prettyJSON(arrayRoot)
                }
                if var dictRoot = parsed as? [String: Any] {
                    let listKey = ["instances", "providers", "agents", "items"].first(where: { dictRoot[$0] is [[String: Any]] })
                    if let listKey, var list = dictRoot[listKey] as? [[String: Any]] {
                        upsertInstanceEntry(&list, build: buildMergedInstance)
                        dictRoot[listKey] = list
                        return try prettyJSON(dictRoot)
                    } else if dictRoot["instances"] == nil && dictRoot["providers"] == nil {
                        // Keyed map layout fallback
                        let existingNode = dictRoot["antigravity-opl-gateway"] as? [String: Any]
                        dictRoot["antigravity-opl-gateway"] = buildMergedInstance(existing: existingNode)
                        return try prettyJSON(dictRoot)
                    } else {
                        var freshList: [[String: Any]] = []
                        upsertInstanceEntry(&freshList, build: buildMergedInstance)
                        dictRoot["instances"] = freshList
                        return try prettyJSON(dictRoot)
                    }
                }
                throw CoreError.invalidConfiguration("~/.crommacode/agents/providers.json 必须是 JSON 对象或数组")
            }
        }

        let fresh: [String: Any] = [
            "instances": [buildMergedInstance(existing: nil)]
        ]
        return try prettyJSON(fresh)
    }

    private static func upsertInstanceEntry(
        _ array: inout [[String: Any]],
        build: ([String: Any]?) -> [String: Any]
    ) {
        if let idx = array.firstIndex(where: { ($0["id"] as? String) == "antigravity-opl-gateway" }) {
            array[idx] = build(array[idx])
        } else {
            array.append(build(nil))
        }
    }

    private static func containsEnabledInstance(in json: Any, id: String) -> Bool {
        if let arr = json as? [[String: Any]] {
            return arr.contains { ($0["id"] as? String) == id && ($0["enabled"] as? Bool ?? true) }
        }
        if let dict = json as? [String: Any] {
            if let direct = dict[id] as? [String: Any] {
                return direct["enabled"] as? Bool ?? true
            }
            for key in ["instances", "providers", "agents", "items"] {
                if let arr = dict[key] as? [[String: Any]],
                   arr.contains(where: { ($0["id"] as? String) == id && ($0["enabled"] as? Bool ?? true) }) {
                    return true
                }
            }
        }
        return false
    }

    private static func containsEnabledAccount(in json: Any, id: String) -> Bool {
        guard let dict = json as? [String: Any],
              let accounts = dict["accounts"] as? [[String: Any]] else {
            return false
        }
        return accounts.contains { ($0["id"] as? String) == id && ($0["enabled"] as? Bool ?? true) }
    }

    private static func prettyJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) + Data([0x0A])
    }
}

// MARK: - 5. AgyAdapter (~/.crommacode/bin/agy-opl-gateway + keys/agent.antigravity-opl-gateway.apiKey.key)

public struct AgyAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .agy
    public let displayName: String = AgentTargetID.agy.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) {
        self.environmentPaths = environmentPaths
    }

    private var wrapperScriptURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("agy-opl-gateway")
    }

    private var keyFileURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("keys", isDirectory: true)
            .appendingPathComponent("agent.antigravity-opl-gateway.apiKey.key")
    }

    private var envSnippetURL: URL {
        environmentPaths.crommaHome
            .appendingPathComponent("env", isDirectory: true)
            .appendingPathComponent("agy-opl-gateway.sh")
    }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let realAgy = environmentPaths.findExecutable(named: "agy", excluding: wrapperScriptURL)
        let wrapperExists = fm.isExecutableFile(atPath: wrapperScriptURL.path)
        let installed = realAgy != nil || wrapperExists

        var detected: [String] = []
        if let realAgy { detected.append(realAgy.path) }
        if wrapperExists { detected.append(wrapperScriptURL.path) }
        if fm.fileExists(atPath: keyFileURL.path) { detected.append(keyFileURL.path) }

        let mode: AgentRoutingMode
        if wrapperExists && fm.fileExists(atPath: keyFileURL.path) {
            mode = .gatewayActive
        } else if realAgy != nil {
            mode = .officialSubscription
        } else {
            mode = .unconfigured
        }

        return AgentInstallationStatus(
            targetID: targetID,
            installed: installed,
            routingMode: mode,
            detectedPaths: detected,
            executablePath: realAgy?.path ?? (wrapperExists ? wrapperScriptURL.path : nil),
            summary: installed ? mode.displayTitle : "未检测到 agy 可执行文件"
        )
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let status = detectInstalled()
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let geminiKey = context.key(forGroupSlug: "gemini")
        let geminiModels = context.gatewayState.effectiveModels(forGroupSlug: "gemini")

        guard !enabled || geminiKey != nil else {
            return AgentPlanDiff(
                targetID: targetID,
                targetName: displayName,
                installed: status.installed,
                desiredEnabled: enabled,
                requiredGroupSlug: "gemini",
                maskedKeyPreview: "未配置",
                modelWhitelist: geminiModels,
                hasChanges: false,
                files: [],
                notes: ["缺少 Gemini 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。"]
            )
        }

        let writes = buildPlannedWrites(context: context, enabled: enabled, geminiKey: geminiKey, geminiModels: geminiModels)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let preview = engine.previewChanges(for: writes)

        return AgentPlanDiff(
            targetID: targetID,
            targetName: displayName,
            installed: status.installed,
            desiredEnabled: enabled,
            requiredGroupSlug: "gemini",
            maskedKeyPreview: GatewayRedaction.maskSecret(geminiKey),
            modelWhitelist: geminiModels,
            hasChanges: preview.hasChanges,
            files: preview.items,
            notes: [
                "通过独立 agy-opl-gateway 包装层注入 GOOGLE_GEMINI_BASE_URL，不污染全局 shell 与原生 agy Google 登录",
                "ACP 握手自动将模型收敛至 Gateway Gemini 分组实时白名单"
            ]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let geminiKey = context.key(forGroupSlug: "gemini")
        if enabled && geminiKey == nil {
            return AgentApplyResult(
                targetID: targetID,
                status: "skipped_missing_key",
                message: "缺少 Gemini 分组 API Key，无法同步 agy-opl-gateway 包装层"
            )
        }
        let geminiModels = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        let writes = buildPlannedWrites(context: context, enabled: enabled, geminiKey: geminiKey, geminiModels: geminiModels)
        let engine = AtomicFileBackupEngine(backupRootDirectory: context.environmentPaths.backupRootDirectory)
        let outcome = try engine.applyAtomically(
            targetID: targetID,
            writes: writes,
            faultInjector: context.faultInjector
        )
        if outcome.writtenPaths.isEmpty {
            return AgentApplyResult(
                targetID: targetID,
                status: "no_change",
                message: "AGY 网关包装层与白名单已是最新状态"
            )
        }
        return AgentApplyResult(
            targetID: targetID,
            status: "applied",
            backupBatchID: outcome.batchID,
            backupDirectoryPath: outcome.backupDir?.path,
            writtenFiles: outcome.writtenPaths,
            message: enabled
                ? "已同步 agy-opl-gateway 包装脚本与 Gemini 白名单（\(geminiModels.joined(separator: ", "))）"
                : "已更新 AGY 网关环境片段为暂停状态（原生 agy 不受影响）"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult {
        let engine = AtomicFileBackupEngine(backupRootDirectory: environmentPaths.backupRootDirectory)
        return try engine.rollbackLatest(for: targetID)
    }

    public func verifyConnectivity(
        context: AgentDistributionContext,
        transport: GatewayHTTPTransport
    ) async -> AgentConnectivityReport {
        let start = ContinuousClock.now
        let origin = context.gatewayState.inferenceOrigin
        let endpoint = "\(origin)/v1beta/models"
        let key: String? = {
            if let k = context.key(forGroupSlug: "gemini") { return k }
            if let raw = try? String(contentsOf: keyFileURL, encoding: .utf8) {
                let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }()

        guard let key else {
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: 0,
                endpoint: endpoint,
                message: "未找到可用的 Gemini 分组密钥"
            )
        }

        let selfTest = AgyGatewayScriptBuilder.verifyWrapperSelfTest(scriptURL: wrapperScriptURL)
        let client = OPLGatewayControlClient(
            controlBaseURL: context.gatewayState.controlBaseURL,
            inferenceOrigin: origin,
            transport: transport,
            requestTimeout: 10
        )

        do {
            let (models, actualEndpoint) = try await client.discoverModels(forGroupSlug: "gemini", apiKey: key)
            let elapsed = CodexAdapter.elapsedMs(since: start)
            let wrapperPresent = FileManager.default.fileExists(atPath: wrapperScriptURL.path)
            let allOK = wrapperPresent ? selfTest.ok : true
            return AgentConnectivityReport(
                targetID: targetID,
                ok: allOK,
                httpStatus: 200,
                latencyMs: elapsed,
                endpoint: actualEndpoint,
                verifiedModels: models,
                acpConvergenceVerified: wrapperPresent ? selfTest.ok : nil,
                message: allOK
                    ? "AGY 网关直连与 ACP 模型收敛体检通过（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）"
                    : "Gemini 端点可达，但 ACP 包装脚本自检失败：\(selfTest.detail)"
            )
        } catch let error as OPLGatewayControlError {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                httpStatus: error.status,
                latencyMs: elapsed,
                endpoint: endpoint,
                acpConvergenceVerified: FileManager.default.fileExists(atPath: wrapperScriptURL.path) ? selfTest.ok : nil,
                message: error.message
            )
        } catch {
            let elapsed = CodexAdapter.elapsedMs(since: start)
            return AgentConnectivityReport(
                targetID: targetID,
                ok: false,
                latencyMs: elapsed,
                endpoint: endpoint,
                acpConvergenceVerified: FileManager.default.fileExists(atPath: wrapperScriptURL.path) ? selfTest.ok : nil,
                message: error.localizedDescription
            )
        }
    }

    private func buildPlannedWrites(
        context: AgentDistributionContext,
        enabled: Bool,
        geminiKey: String?,
        geminiModels: [String]
    ) -> [PlannedFileWrite] {
        var writes: [PlannedFileWrite] = []
        let origin = context.gatewayState.inferenceOrigin
        let effectiveModels = geminiModels.isEmpty ? ["gemini-4-neon"] : geminiModels

        if enabled {
            if let cleanKey = geminiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !cleanKey.isEmpty {
                writes.append(PlannedFileWrite(
                    targetURL: keyFileURL,
                    data: Data(cleanKey.utf8),
                    permissions: 0o600,
                    summary: "同步 Gemini 分组密钥 \(GatewayRedaction.maskSecret(cleanKey))（0600，无尾部换行）"
                ))
            }
            let script = AgyGatewayScriptBuilder.renderScript(
                inferenceOrigin: origin,
                keyFilePath: keyFileURL.path,
                geminiWhitelist: effectiveModels
            )
            writes.append(PlannedFileWrite(
                targetURL: wrapperScriptURL,
                data: Data(script.utf8),
                permissions: 0o755,
                summary: "同步可执行包装层 agy-opl-gateway（0755，白名单：\(effectiveModels.joined(separator: ", "))）"
            ))
            let envText = """
            # Managed by OPL Gateway Companion (source this file only when routing agy via OPL Gateway)
            unset GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS GOOGLE_GENAI_USE_VERTEXAI GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_QUOTA_PROJECT
            export GOOGLE_GEMINI_BASE_URL="\(origin)"
            if [ -f "\(keyFileURL.path)" ]; then
              export GEMINI_API_KEY="$(cat "\(keyFileURL.path)")"
            fi
            """ + "\n"
            writes.append(PlannedFileWrite(
                targetURL: envSnippetURL,
                data: Data(envText.utf8),
                permissions: 0o600,
                summary: "更新按需加载的网关环境片段 agy-opl-gateway.sh（0600）"
            ))
        } else {
            let disabledEnv = """
            # OPL Gateway mode for AGY is currently paused; native Google subscription remains active.
            unset GOOGLE_GEMINI_BASE_URL
            """ + "\n"
            writes.append(PlannedFileWrite(
                targetURL: envSnippetURL,
                data: Data(disabledEnv.utf8),
                permissions: 0o600,
                summary: "暂停 AGY 网关环境片段，恢复原生 Google 订阅模式"
            ))
        }

        return writes
    }
}
