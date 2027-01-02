import Foundation

// MARK: - Shared `agy-opl-gateway` Wrapper Script Generator & ACP Convergence Runner

public enum AgyGatewayScriptBuilder {
    public static func renderScript(inferenceOrigin: String, keyFilePath: String, geminiWhitelist: [String]) -> String {
        let effectiveModels = geminiWhitelist.isEmpty ? ["gemini-4-neon"] : geminiWhitelist
        let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let modelsLiteral = effectiveModels.map { "\"\(esc($0))\"" }.joined(separator: ", ")
        return """
        #!/usr/bin/env python3
        # Managed by OPL Gateway Companion — do not hardcode API keys in this script.
        import json, os, select, signal, subprocess, sys, threading, time

        GATEWAY_ORIGIN = "\(esc(inferenceOrigin))"
        KEY_FILE_PATH = "\(esc(keyFilePath))"
        ALLOWED_MODELS = [\(modelsLiteral)]
        DEFAULT_MODEL = ALLOWED_MODELS[0] if ALLOWED_MODELS else "gemini-4-neon"
        CONFLICTING_GCP_ENV_KEYS = ("GOOGLE_API_KEY","GOOGLE_APPLICATION_CREDENTIALS","GOOGLE_GENAI_USE_VERTEXAI","GOOGLE_CLOUD_PROJECT","GOOGLE_CLOUD_LOCATION","GOOGLE_CLOUD_QUOTA_PROJECT","CLOUDSDK_CORE_PROJECT","GCLOUD_PROJECT","VERTEX_PROJECT","VERTEXAI_PROJECT","VERTEXAI_LOCATION")

        def read_fallback_key() -> str:
            existing = os.environ.get("GEMINI_API_KEY", "").strip()
            if existing: return existing
            try:
                with open(KEY_FILE_PATH, "r", encoding="utf-8") as fh: return fh.read().strip()
            except OSError: return ""

        def build_clean_env() -> dict:
            env = {k: v for k, v in os.environ.items() if k not in CONFLICTING_GCP_ENV_KEYS}
            env["GOOGLE_GEMINI_BASE_URL"] = GATEWAY_ORIGIN
            env.setdefault("AGY_CLI_DISABLE_AUTO_UPDATE", "true")
            if k := read_fallback_key(): env["GEMINI_API_KEY"] = k
            return env

        def resolve_real_agy() -> str:
            ov = os.environ.get("AGY_REAL_BIN", "").strip()
            if ov and os.path.isfile(ov) and os.access(ov, os.X_OK): return ov
            self_real, home = os.path.realpath(__file__), os.path.expanduser("~")
            cands = [os.path.join(p, "agy") for p in os.environ.get("PATH", "").split(os.pathsep) if p] + [
                "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
                os.path.join(home, ".local", "bin", "agy"), os.path.join(home, ".bun", "bin", "agy"),
                "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
            ]
            return next((c for c in cands if os.path.isfile(c) and os.access(c, os.X_OK) and os.path.realpath(c) != self_real), "")

        def is_model_allowed(mid: object) -> bool:
            if not isinstance(mid, str): return False
            mid = mid.strip().removeprefix("models/")
            return bool(mid) and (mid in ALLOWED_MODELS or any(mid.startswith(a + "-") for a in ALLOWED_MODELS))

        def id_key(rpc_id: object) -> str: return json.dumps(rpc_id, sort_keys=True, ensure_ascii=False)

        def converge_client_message_bytes(raw_line: bytes):
            try:
                stripped = raw_line.decode("utf-8").strip()
                msg = json.loads(stripped) if stripped.startswith("{") else None
            except Exception: return raw_line, False, None
            if not isinstance(msg, dict): return raw_line, False, None
            method, is_create = msg.get("method"), msg.get("method") in ("session/new", "session/load")
            pid = id_key(msg["id"]) if is_create and msg.get("id") is not None else None
            changed, params = False, msg.get("params")
            if isinstance(params, dict):
                if method in ("session/new", "session/load", "session/set_model", "session/setModel"):
                    for f in ("model", "modelId", "model_id"):
                        if f in params and not is_model_allowed(params[f]): params[f] = DEFAULT_MODEL; changed = True
                elif method == "session/set_config_option" and params.get("configId") == "model" and not is_model_allowed(params.get("value")):
                    params["value"] = DEFAULT_MODEL; changed = True
            return ((json.dumps(msg, ensure_ascii=False, separators=(",", ":")) + "\\n").encode("utf-8") if changed else raw_line), is_create, pid

        def filter_model_entries(entries):
            if not isinstance(entries, list): return entries
            out, seen = [], set()
            for item in entries:
                mid = item.removeprefix("models/") if isinstance(item, str) else ((item.get("modelId") or item.get("id") or item.get("name")) if isinstance(item, dict) else None)
                if isinstance(mid, str): mid = mid.removeprefix("models/")
                if is_model_allowed(mid) and mid not in seen:
                    seen.add(mid); out.append(mid if isinstance(item, str) else item)
            return out or [{"modelId": a, "id": a, "name": a} for a in ALLOWED_MODELS]

        def preferred_model_id(filtered) -> str:
            high = f"{DEFAULT_MODEL}-high"
            for e in filtered:
                mid = e if isinstance(e, str) else (e.get("modelId") or e.get("id") or e.get("name"))
                if mid == high: return mid
            if filtered:
                f = filtered[0]
                return f if isinstance(f, str) else (f.get("modelId") or f.get("id") or f.get("name") or DEFAULT_MODEL)
            return DEFAULT_MODEL

        def filter_container(c: object) -> None:
            if not isinstance(c, dict): return
            if isinstance(c.get("configOptions"), list):
                for item in c["configOptions"]:
                    if isinstance(item, dict) and item.get("id") == "model":
                        kept = [o for o in (item.get("options") or []) if isinstance(o, dict) and is_model_allowed(o.get("value"))]
                        item["options"] = kept or [{"value": a, "name": a} for a in ALLOWED_MODELS]
                        if not is_model_allowed(item.get("currentValue")): item["currentValue"] = DEFAULT_MODEL
            mb = c.get("models")
            if isinstance(mb, dict):
                if isinstance(mb.get("availableModels"), list):
                    mb["availableModels"] = filter_model_entries(mb["availableModels"])
                    if not is_model_allowed(mb.get("currentModelId")): mb["currentModelId"] = preferred_model_id(mb["availableModels"])
                elif "currentModelId" in mb and not is_model_allowed(mb.get("currentModelId")): mb["currentModelId"] = DEFAULT_MODEL
            elif isinstance(mb, list): c["models"] = filter_model_entries(mb)
            if isinstance(c.get("availableModels"), list):
                c["availableModels"] = filter_model_entries(c["availableModels"])
                if "currentModelId" in c and not is_model_allowed(c.get("currentModelId")): c["currentModelId"] = preferred_model_id(c["availableModels"])
            for f in ("currentModelId", "modelId", "model"):
                if f in c and isinstance(c[f], str) and not is_model_allowed(c[f]): c[f] = DEFAULT_MODEL

        def filter_message(msg: dict) -> None:
            filter_container(msg.get("result"))
            if isinstance(msg.get("params"), dict): filter_container(msg["params"]); filter_container(msg["params"].get("update"))

        def run_self_test() -> int:
            env = build_clean_env()
            creq_b, _, _ = converge_client_message_bytes((json.dumps({"jsonrpc":"2.0","id":1,"method":"session/set_config_option","params":{"sessionId":"s1","configId":"model","value":"gemini-3.1-pro"}})+"\\n").encode())
            high = f"{DEFAULT_MODEL}-high"
            sample = {"jsonrpc":"2.0","id":1,"result":{"sessionId":"s1","configOptions":[{"id":"model","currentValue":"gemini-3.1-pro","options":[{"value":"gemini-3.1-pro","name":"Gemini 3.1 Pro"},{"value":DEFAULT_MODEL,"name":DEFAULT_MODEL}]}],"models":{"currentModelId":"gemini-3.1-pro-high","availableModels":[{"modelId":"gemini-3.1-pro-high","name":"Obsolete"},{"modelId":high,"name":high}]}}}
            filter_message(sample); res = sample["result"]; opt = res["configOptions"][0]
            ok = (json.loads(creq_b)["params"]["value"] == DEFAULT_MODEL and opt["currentValue"] == DEFAULT_MODEL and [o.get("value") for o in opt["options"]] == [DEFAULT_MODEL] and res["models"]["currentModelId"] == high and [m.get("modelId") for m in res["models"]["availableModels"]] == [high] and env.get("GOOGLE_GEMINI_BASE_URL") == GATEWAY_ORIGIN and all(k not in env for k in CONFLICTING_GCP_ENV_KEYS))
            sys.stdout.write(json.dumps({"ok": ok, "gateway_origin": env.get("GOOGLE_GEMINI_BASE_URL"), "has_key": bool(env.get("GEMINI_API_KEY")), "allowed_models": ALLOWED_MODELS, "default_model": DEFAULT_MODEL, "real_agy": resolve_real_agy()}, ensure_ascii=False) + "\\n")
            return 0 if ok else 1

        def run_acp(args, env: dict) -> int:
            real_bin = resolve_real_agy()
            if not real_bin: sys.stderr.write("agy-opl-gateway: real 'agy' executable not found in PATH\\n"); return 127
            proc = subprocess.Popen([real_bin] + args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=None, env=env, bufsize=0)
            for sig in (signal.SIGTERM, signal.SIGINT):
                try: signal.signal(sig, lambda sn, _: proc.send_signal(sn) if proc.poll() is None else None)
                except (ValueError, OSError): pass
            in_lock, out_lock, st_lock = threading.Lock(), threading.Lock(), threading.Lock()
            pending_sessions, pending_pins, pin_ready, pin_seq = set(), {}, threading.Event(), 0
            pin_ready.set()
            def sync_ready(): pin_ready.set() if (not pending_sessions and not pending_pins) else pin_ready.clear()
            def send_child(b: bytes):
                with in_lock:
                    if proc.stdin and not proc.stdin.closed: proc.stdin.write(b); proc.stdin.flush()
            def emit(b: bytes):
                with out_lock: sys.stdout.buffer.write(b); sys.stdout.buffer.flush()
            def emit_json(o: dict): emit((json.dumps(o, ensure_ascii=False, separators=(",", ":")) + "\\n").encode())
            def pump():
                try:
                    for raw in sys.stdin.buffer:
                        out_b, is_create, pid = converge_client_message_bytes(raw)
                        if not is_create: pin_ready.wait(timeout=5.0)
                        if pid is not None:
                            with st_lock: pending_sessions.add(pid); sync_ready()
                        send_child(out_b)
                except BrokenPipeError: pass
                finally:
                    pin_ready.wait(timeout=5.0)
                    with in_lock:
                        try: proc.stdin and not proc.stdin.closed and proc.stdin.close()
                        except OSError: pass
            threading.Thread(target=pump, daemon=True).start()
            def flush_pins(force=False):
                now = time.monotonic()
                with st_lock:
                    due = [pending_pins.pop(k) for k in list(pending_pins) if force or pending_pins[k]["deadline"] <= now]
                    sync_ready()
                for e in due: filter_message(e["msg"]); emit_json(e["msg"])
            try:
                while True:
                    flush_pins(False)
                    with st_lock: timeout = max(0.0, min(e["deadline"] - time.monotonic() for e in pending_pins.values())) if pending_pins else None
                    if timeout is not None and proc.stdout is not None:
                        try: ready, _, _ = select.select([proc.stdout], [], [], timeout)
                        except (ValueError, OSError): ready = [proc.stdout]
                        if not ready: flush_pins(False); continue
                    raw = proc.stdout.readline() if proc.stdout else b""
                    if not raw: flush_pins(True); break
                    try: msg = json.loads(raw.decode("utf-8"))
                    except Exception: emit(raw); continue
                    if not isinstance(msg, dict): emit(raw); continue
                    mid = msg.get("id")
                    if isinstance(mid, str):
                        with st_lock: pe = pending_pins.pop(mid, None); pe is not None and sync_ready()
                        if pe is not None:
                            if isinstance(msg.get("result"), dict) and isinstance(msg["result"].get("configOptions"), list): pe["res"]["configOptions"] = msg["result"]["configOptions"]
                            filter_message(pe["msg"]); emit_json(pe["msg"]); continue
                    is_sr = False
                    if mid is not None:
                        with st_lock:
                            if (k := id_key(mid)) in pending_sessions: pending_sessions.remove(k); is_sr = True
                    deferred = False
                    try:
                        if is_sr and isinstance(msg.get("result"), dict):
                            res = msg["result"]; sid = res.get("sessionId")
                            cur = next((o.get("currentValue") for o in (res.get("configOptions") or []) if isinstance(o, dict) and o.get("id") == "model"), None)
                            if cur is None and isinstance(res.get("models"), dict): cur = res["models"].get("currentModelId")
                            if isinstance(sid, str) and sid and not is_model_allowed(cur):
                                pin_seq += 1; pid = f"__opl_pin_model_{pin_seq}"
                                with st_lock: pending_pins[pid] = {"msg": msg, "res": res, "deadline": time.monotonic() + 2.0}; sync_ready()
                                try:
                                    send_child((json.dumps({"jsonrpc":"2.0","id":pid,"method":"session/set_config_option","params":{"sessionId":sid,"configId":"model","value":DEFAULT_MODEL}}, ensure_ascii=False, separators=(",", ":"))+"\\n").encode())
                                    deferred = True
                                except BrokenPipeError:
                                    with st_lock: pending_pins.pop(pid, None); sync_ready()
                        if not deferred: filter_message(msg); emit_json(msg)
                    finally:
                        if is_sr and not deferred:
                            with st_lock: sync_ready()
            finally: flush_pins(True); pin_ready.set()
            return proc.wait()

        if __name__ == "__main__":
            args = sys.argv[1:]
            if "--opl-acp-self-test" in args: sys.exit(run_self_test())
            env = build_clean_env()
            if any(a in ("acp", "--acp", "stdio-acp") for a in args) or os.environ.get("AGY_ACP_MODE") == "1": sys.exit(run_acp(args, env))
            real = resolve_real_agy()
            if not real: sys.stderr.write("agy-opl-gateway: real 'agy' executable not found in PATH\\n"); sys.exit(127)
            os.execve(real, [real] + args, env)
        """
    }

    public static func verifyWrapperSelfTest(scriptURL: URL) -> (ok: Bool, allowedModels: [String], detail: String) {
        guard FileManager.default.isExecutableFile(atPath: scriptURL.path) else {
            return (false, [], "包装脚本不存在或缺少可执行权限：\(scriptURL.path)")
        }
        guard let result = try? ProcessRunner.run(scriptURL, arguments: ["--opl-acp-self-test"], environment: ["GOOGLE_CLOUD_PROJECT": "should-be-stripped", "GOOGLE_API_KEY": "should-be-stripped"]),
              result.exitCode == 0,
              let data = result.standardOutput.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["ok"] as? Bool == true else {
            return (false, [], "包装脚本 ACP 自检未通过校验")
        }
        let allowed = (obj["allowed_models"] as? [String]) ?? []
        return (true, allowed, "ACP session/new 模型收敛与 GCP/GOOGLE_API_KEY 环境清理校验通过（白名单：\(allowed.joined(separator: ", "))）")
    }
}

// MARK: - 4. CrommaCodeAdapter

public struct CrommaCodeAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .crommaCode
    public let displayName: String = AgentTargetID.crommaCode.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) { self.environmentPaths = environmentPaths }
    private var modelProvidersURL: URL { environmentPaths.crommaHome.appendingPathComponent("model-providers.json") }
    private var agentProvidersURL: URL { environmentPaths.crommaHome.appendingPathComponent("agents/providers.json") }
    private var deepSeekAccountKeyURL: URL { environmentPaths.crommaHome.appendingPathComponent("keys/account.opl-gateway-deepseek.dsh.key") }
    private var agentGeminiKeyURL: URL { environmentPaths.crommaHome.appendingPathComponent("keys/agent.antigravity-opl-gateway.apiKey.key") }
    private var wrapperScriptURL: URL { environmentPaths.crommaHome.appendingPathComponent("bin/agy-opl-gateway") }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let binary = environmentPaths.findExecutable(named: "crommacode")
        let installed = fm.fileExists(atPath: environmentPaths.crommaHome.path) || binary != nil
        let detected = [environmentPaths.crommaHome, modelProvidersURL, agentProvidersURL, wrapperScriptURL].filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let mode = currentRoutingMode()
        return AgentInstallationStatus(targetID: targetID, installed: installed, routingMode: mode, detectedPaths: detected, executablePath: binary?.path, summary: installed ? mode.displayTitle : "未检测到 ~/.crommacode 目录或 crommacode CLI")
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let gKey = context.key(forGroupSlug: "gemini"), dKey = context.key(forGroupSlug: "deepseek")
        let gModels = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        let dModels = context.gatewayState.effectiveModels(forGroupSlug: "deepseek")
        guard !enabled || gKey != nil || dKey != nil else {
            return AgentAdapterSupport.missingKeyDiff(adapter: self, installed: detectInstalled().installed, enabled: enabled, groupSlug: "gemini", models: gModels, note: "缺少 Gemini 或 DeepSeek 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。")
        }
        let masked = (gKey != nil && dKey != nil) ? "Gemini: \(GatewayRedaction.maskSecret(gKey)) / DeepSeek: \(GatewayRedaction.maskSecret(dKey))" : GatewayRedaction.maskSecret(gKey ?? dKey)
        return AgentAdapterSupport.planDiff(
            adapter: self, context: context, installed: detectInstalled().installed, enabled: enabled,
            groupSlug: gKey != nil ? "gemini" : "deepseek", maskedKey: masked, models: gKey != nil ? gModels : dModels,
            writes: try buildPlannedWrites(context: context, enabled: enabled, geminiKey: gKey, deepseekKey: dKey, geminiModels: gModels, deepseekModels: dModels),
            notes: ["按 instances[] 真实结构维护独立 antigravity-opl-gateway 实例，绝不覆盖原 Google 官方订阅实例", "按 accounts[] (version: 1) 真实结构维护 opl-gateway-deepseek 及 0600 无换行密钥文件"]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let gKey = context.key(forGroupSlug: "gemini"), dKey = context.key(forGroupSlug: "deepseek")
        if enabled && gKey == nil && dKey == nil {
            return AgentApplyResult(targetID: targetID, status: "skipped_missing_key", message: "缺少 Gemini 或 DeepSeek 分组 API Key，无法写入 CrommaCode 配置")
        }
        let writes = try buildPlannedWrites(context: context, enabled: enabled, geminiKey: gKey, deepseekKey: dKey, geminiModels: context.gatewayState.effectiveModels(forGroupSlug: "gemini"), deepseekModels: context.gatewayState.effectiveModels(forGroupSlug: "deepseek"))
        return try AgentAdapterSupport.apply(
            targetID: targetID, context: context, writes: writes,
            noChangeMessage: "CrommaCode 配置与网关包装脚本已是最新状态",
            appliedMessage: enabled ? "已同步 CrommaCode 模型账号、独立 antigravity-opl-gateway 实例与 ACP 白名单包装层" : "已在 CrommaCode 中停用 OPL Gateway 实例（原 Google 官方订阅保持不变）"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult { try AgentAdapterSupport.rollbackLatest(targetID: targetID, environmentPaths: environmentPaths) }

    public func verifyConnectivity(context: AgentDistributionContext, transport: GatewayHTTPTransport) async -> AgentConnectivityReport {
        let readKey: (String, URL) -> String? = { slug, url in
            if let k = context.key(forGroupSlug: slug) { return k }
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let geminiKey = readKey("gemini", agentGeminiKeyURL) {
            let selfTest = AgyGatewayScriptBuilder.verifyWrapperSelfTest(scriptURL: wrapperScriptURL)
            let present = FileManager.default.fileExists(atPath: wrapperScriptURL.path)
            return await AgentAdapterSupport.verifyGroupConnectivity(
                targetID: targetID, groupSlug: "gemini", endpointPath: "/v1beta/models", apiKey: geminiKey,
                missingKeyMessage: "未找到可用的 Gemini 分组密钥", context: context, transport: transport,
                wrapperSelfTest: (selfTest.ok, selfTest.detail, present),
                successMessage: { models, elapsed in "Gemini 端点连通正常（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）" },
                wrapperFailureMessage: { "端点连通正常，但包装脚本自检未通过：\($0)" }
            )
        }
        return await AgentAdapterSupport.verifyGroupConnectivity(
            targetID: targetID, groupSlug: "deepseek", endpointPath: "/v1/models", apiKey: readKey("deepseek", deepSeekAccountKeyURL),
            missingKeyMessage: "未找到可用的 Gemini 或 DeepSeek 分组密钥", context: context, transport: transport,
            successMessage: { models, elapsed in "CrommaCode DeepSeek 端点连通正常（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）" }
        )
    }

    private func currentRoutingMode() -> AgentRoutingMode {
        let load = { (u: URL) in (try? Data(contentsOf: u)).flatMap { try? JSONSerialization.jsonObject(with: $0) } }
        if let obj = load(agentProvidersURL), Self.containsEntry(in: obj, keys: ["instances", "providers", "agents", "items"], id: "antigravity-opl-gateway", requireEnabled: true) { return .gatewayActive }
        if let obj = load(modelProvidersURL), Self.containsEntry(in: obj, keys: ["accounts"], id: "opl-gateway-deepseek", requireEnabled: true) { return .gatewayActive }
        return FileManager.default.fileExists(atPath: environmentPaths.crommaHome.path) ? .officialSubscription : .unconfigured
    }

    private static func containsEntry(in json: Any, keys: [String], id: String, requireEnabled: Bool) -> Bool {
        let matches = { (e: [String: Any]) in (e["id"] as? String) == id && (!requireEnabled || (e["enabled"] as? Bool ?? true)) }
        if let arr = json as? [[String: Any]] { return arr.contains(where: matches) }
        if let dict = json as? [String: Any] {
            if let direct = dict[id] as? [String: Any] { return !requireEnabled || (direct["enabled"] as? Bool ?? true) }
            if !requireEnabled && dict[id] != nil { return true }
            return keys.contains { (dict[$0] as? [[String: Any]])?.contains(where: matches) == true }
        }
        return false
    }

    private func buildPlannedWrites(context: AgentDistributionContext, enabled: Bool, geminiKey: String?, deepseekKey: String?, geminiModels: [String], deepseekModels: [String]) throws -> [PlannedFileWrite] {
        var writes: [PlannedFileWrite] = []
        let origin = context.gatewayState.inferenceOrigin
        let gModels = geminiModels.isEmpty ? ["gemini-4-neon"] : geminiModels
        let dModels = deepseekModels.isEmpty ? ["deepseek-flash"] : deepseekModels
        let hasModelAcc = (try? Data(contentsOf: modelProvidersURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) }.map { Self.containsEntry(in: $0, keys: ["accounts"], id: "opl-gateway-deepseek", requireEnabled: false) } ?? false
        if enabled ? (deepseekKey != nil) : hasModelAcc {
            writes.append(PlannedFileWrite(targetURL: modelProvidersURL, data: try Self.updateModelProvidersJSON(existingURL: modelProvidersURL, enabled: enabled, origin: origin, deepSeekModels: dModels), permissions: 0o600, summary: enabled ? "按 accounts[] 真实结构维护 opl-gateway-deepseek（\(dModels.joined(separator: ", "))）" : "停用 model-providers.json 中的 opl-gateway-deepseek（保留其他账号）"))
            if enabled, let clean = deepseekKey?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
                writes.append(PlannedFileWrite(targetURL: deepSeekAccountKeyURL, data: Data(clean.utf8), permissions: 0o600, summary: "写入 DeepSeek 账号密钥 \(GatewayRedaction.maskSecret(clean))（0600，无尾部换行）"))
            }
        }
        let hasAgentInst = (try? Data(contentsOf: agentProvidersURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) }.map { Self.containsEntry(in: $0, keys: ["instances", "providers", "agents", "items"], id: "antigravity-opl-gateway", requireEnabled: false) } ?? false
        if enabled ? (geminiKey != nil) : hasAgentInst {
            writes.append(PlannedFileWrite(targetURL: agentProvidersURL, data: try Self.updateAgentProvidersJSON(existingURL: agentProvidersURL, enabled: enabled, wrapperPath: wrapperScriptURL.path), permissions: 0o600, summary: enabled ? "按 instances[] 真实结构维护独立 antigravity-opl-gateway 实例（绝不覆盖原生 Google 订阅）" : "将独立 antigravity-opl-gateway 实例标记为 disabled（保留原生 Google 订阅）"))
            if enabled {
                if let clean = geminiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
                    writes.append(PlannedFileWrite(targetURL: agentGeminiKeyURL, data: Data(clean.utf8), permissions: 0o600, summary: "写入 Gemini 分组密钥 \(GatewayRedaction.maskSecret(clean))（0600，无尾部换行）"))
                }
                writes.append(PlannedFileWrite(targetURL: wrapperScriptURL, data: Data(AgyGatewayScriptBuilder.renderScript(inferenceOrigin: origin, keyFilePath: agentGeminiKeyURL.path, geminiWhitelist: gModels).utf8), permissions: 0o755, summary: "同步可执行包装层 agy-opl-gateway（0755，ACP 收敛白名单：\(gModels.joined(separator: ", "))）"))
            }
        }
        return writes
    }

    static func updateModelProvidersJSON(existingURL: URL, enabled: Bool, origin: String, deepSeekModels: [String], nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Data {
        let models = deepSeekModels.isEmpty ? ["deepseek-flash"] : deepSeekModels
        var dictRoot: [String: Any] = ["version": 1, "accounts": []]
        if let raw = try? Data(contentsOf: existingURL), !raw.isEmpty {
            guard let parsed = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw CoreError.invalidConfiguration("~/.crommacode/model-providers.json 必须是 JSON 对象") }
            dictRoot = parsed; dictRoot["version"] = dictRoot["version"] ?? 1
        }
        var accounts = (dictRoot["accounts"] as? [[String: Any]]) ?? []
        let idx = accounts.firstIndex { ($0["id"] as? String) == "opl-gateway-deepseek" }
        let prev = idx.map { accounts[$0] }
        var runtimes = (prev?["runtimes"] as? [String: Any]) ?? [:]
        var dsh = (runtimes["dsh"] as? [String: Any]) ?? [:]
        let oldModels = (dsh["models"] as? [[String: Any]]) ?? []
        dsh["base_url"] = origin; dsh["protocol"] = dsh["protocol"] ?? "openai_responses"
        dsh["models"] = models.map { id in oldModels.first { ($0["id"] as? String) == id } ?? ["id": id, "context_window": 1_048_576, "efforts": ["low", "high", "max"], "default_effort": "high", "supports_image_input": true] }
        dsh["default_model"] = models.contains("deepseek-flash") ? "deepseek-flash" : models[0]
        runtimes["dsh"] = dsh
        var cand = prev ?? [:]
        cand["id"] = "opl-gateway-deepseek"; cand["name"] = cand["name"] ?? "OPL Gateway · DeepSeek"
        cand["auth"] = "api_key"; cand["runtimes"] = runtimes; cand["enabled"] = enabled; cand["sort_order"] = cand["sort_order"] ?? 0
        if let prev, let ts = prev["updated_at"] {
            var l = prev, r = cand; l.removeValue(forKey: "updated_at"); r.removeValue(forKey: "updated_at")
            let opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
            cand["updated_at"] = ((try? JSONSerialization.data(withJSONObject: l, options: opts)) == (try? JSONSerialization.data(withJSONObject: r, options: opts))) ? ts : nowMs
        } else { cand["updated_at"] = nowMs }
        if let idx { accounts[idx] = cand } else { accounts.append(cand) }
        dictRoot["accounts"] = accounts
        return try prettyJSON(dictRoot)
    }

    static func updateAgentProvidersJSON(existingURL: URL, enabled: Bool, wrapperPath: String) throws -> Data {
        let merge = { (existing: [String: Any]?) -> [String: Any] in
            var m = existing ?? [:], v = (m["values"] as? [String: Any]) ?? [:]
            v["authMethod"] = "gemini-api-key"; v["permissionMode"] = v["permissionMode"] ?? "acceptEdits"; v["binaryPath"] = wrapperPath
            m["id"] = "antigravity-opl-gateway"; m["kind"] = "vendor"; m["vendor"] = "antigravity"
            m["label"] = m["label"] ?? "Antigravity · OPL Gateway"; m["enabled"] = enabled; m["values"] = v
            return m
        }
        let upsert = { (list: inout [[String: Any]]) in
            if let i = list.firstIndex(where: { ($0["id"] as? String) == "antigravity-opl-gateway" }) { list[i] = merge(list[i]) } else { list.append(merge(nil)) }
        }
        if let raw = try? Data(contentsOf: existingURL), !raw.isEmpty {
            let parsed = try JSONSerialization.jsonObject(with: raw)
            if var arr = parsed as? [[String: Any]] { upsert(&arr); return try prettyJSON(arr) }
            if var dict = parsed as? [String: Any] {
                if let key = ["instances", "providers", "agents", "items"].first(where: { dict[$0] is [[String: Any]] }), var list = dict[key] as? [[String: Any]] {
                    upsert(&list); dict[key] = list; return try prettyJSON(dict)
                }
                if dict["instances"] == nil && dict["providers"] == nil {
                    dict["antigravity-opl-gateway"] = merge(dict["antigravity-opl-gateway"] as? [String: Any]); return try prettyJSON(dict)
                }
                var list: [[String: Any]] = []; upsert(&list); dict["instances"] = list; return try prettyJSON(dict)
            }
            throw CoreError.invalidConfiguration("~/.crommacode/agents/providers.json 必须是 JSON 对象或数组")
        }
        return try prettyJSON(["instances": [merge(nil)]])
    }

    private static func prettyJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data([0x0A])
    }
}

// MARK: - 5. AgyAdapter

public struct AgyAdapter: AgentTargetAdapter {
    public let targetID: AgentTargetID = .agy
    public let displayName: String = AgentTargetID.agy.displayName
    public let environmentPaths: AgentEnvironmentPaths

    public init(environmentPaths: AgentEnvironmentPaths) { self.environmentPaths = environmentPaths }
    private var wrapperScriptURL: URL { environmentPaths.crommaHome.appendingPathComponent("bin/agy-opl-gateway") }
    private var keyFileURL: URL { environmentPaths.crommaHome.appendingPathComponent("keys/agent.antigravity-opl-gateway.apiKey.key") }
    private var envSnippetURL: URL { environmentPaths.crommaHome.appendingPathComponent("env/agy-opl-gateway.sh") }

    public func detectInstalled() -> AgentInstallationStatus {
        let fm = FileManager.default
        let realAgy = environmentPaths.findExecutable(named: "agy", excluding: wrapperScriptURL)
        let wrapperExists = fm.isExecutableFile(atPath: wrapperScriptURL.path)
        let installed = realAgy != nil || wrapperExists
        let detected = ([realAgy].compactMap { $0 } + [wrapperScriptURL, keyFileURL]).filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        let mode: AgentRoutingMode = (wrapperExists && fm.fileExists(atPath: keyFileURL.path)) ? .gatewayActive : (realAgy != nil ? .officialSubscription : .unconfigured)
        return AgentInstallationStatus(targetID: targetID, installed: installed, routingMode: mode, detectedPaths: detected, executablePath: realAgy?.path ?? (wrapperExists ? wrapperScriptURL.path : nil), summary: installed ? mode.displayTitle : "未检测到 agy 可执行文件")
    }

    public func planDiff(context: AgentDistributionContext) throws -> AgentPlanDiff {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let key = context.key(forGroupSlug: "gemini"), models = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        guard !enabled || key != nil else {
            return AgentAdapterSupport.missingKeyDiff(adapter: self, installed: detectInstalled().installed, enabled: enabled, groupSlug: "gemini", models: models, note: "缺少 Gemini 分组 API Key，请先在 OPL Gateway 页面认领或创建密钥。")
        }
        return AgentAdapterSupport.planDiff(
            adapter: self, context: context, installed: detectInstalled().installed, enabled: enabled, groupSlug: "gemini",
            maskedKey: GatewayRedaction.maskSecret(key), models: models, writes: buildPlannedWrites(context: context, enabled: enabled, geminiKey: key, geminiModels: models),
            notes: ["通过独立 agy-opl-gateway 包装层注入 GOOGLE_GEMINI_BASE_URL，不污染全局 shell 与原生 agy Google 登录", "ACP 握手自动将模型收敛至 Gateway Gemini 分组实时白名单"]
        )
    }

    public func applyAtomicallyWithBackup(context: AgentDistributionContext) throws -> AgentApplyResult {
        let enabled = context.gatewayState.isAgentEnabled(targetID)
        let key = context.key(forGroupSlug: "gemini"), models = context.gatewayState.effectiveModels(forGroupSlug: "gemini")
        if enabled && key == nil {
            return AgentApplyResult(targetID: targetID, status: "skipped_missing_key", message: "缺少 Gemini 分组 API Key，无法同步 agy-opl-gateway 包装层")
        }
        return try AgentAdapterSupport.apply(
            targetID: targetID, context: context, writes: buildPlannedWrites(context: context, enabled: enabled, geminiKey: key, geminiModels: models),
            noChangeMessage: "AGY 网关包装层与白名单已是最新状态",
            appliedMessage: enabled ? "已同步 agy-opl-gateway 包装脚本与 Gemini 白名单（\(models.joined(separator: ", "))）" : "已更新 AGY 网关环境片段为暂停状态（原生 agy 不受影响）"
        )
    }

    public func rollbackLastBackup() throws -> AgentRollbackResult { try AgentAdapterSupport.rollbackLatest(targetID: targetID, environmentPaths: environmentPaths) }

    public func verifyConnectivity(context: AgentDistributionContext, transport: GatewayHTTPTransport) async -> AgentConnectivityReport {
        let key: String? = context.key(forGroupSlug: "gemini") ?? {
            guard let raw = try? String(contentsOf: keyFileURL, encoding: .utf8) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        let selfTest = AgyGatewayScriptBuilder.verifyWrapperSelfTest(scriptURL: wrapperScriptURL)
        return await AgentAdapterSupport.verifyGroupConnectivity(
            targetID: targetID, groupSlug: "gemini", endpointPath: "/v1beta/models", apiKey: key,
            missingKeyMessage: "未找到可用的 Gemini 分组密钥", context: context, transport: transport,
            wrapperSelfTest: (selfTest.ok, selfTest.detail, FileManager.default.fileExists(atPath: wrapperScriptURL.path)),
            successMessage: { models, elapsed in "AGY 网关直连与 ACP 模型收敛体检通过（\(models.joined(separator: ", "))，耗时 \(elapsed) ms）" },
            wrapperFailureMessage: { "Gemini 端点可达，但 ACP 包装脚本自检失败：\($0)" }
        )
    }

    private func buildPlannedWrites(context: AgentDistributionContext, enabled: Bool, geminiKey: String?, geminiModels: [String]) -> [PlannedFileWrite] {
        guard enabled else {
            return [PlannedFileWrite(targetURL: envSnippetURL, data: Data("# OPL Gateway mode for AGY is currently paused; native Google subscription remains active.\nunset GOOGLE_GEMINI_BASE_URL\n".utf8), permissions: 0o600, summary: "暂停 AGY 网关环境片段，恢复原生 Google 订阅模式")]
        }
        let origin = context.gatewayState.inferenceOrigin, models = geminiModels.isEmpty ? ["gemini-4-neon"] : geminiModels
        var writes: [PlannedFileWrite] = []
        if let clean = geminiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty {
            writes.append(PlannedFileWrite(targetURL: keyFileURL, data: Data(clean.utf8), permissions: 0o600, summary: "同步 Gemini 分组密钥 \(GatewayRedaction.maskSecret(clean))（0600，无尾部换行）"))
        }
        writes.append(PlannedFileWrite(targetURL: wrapperScriptURL, data: Data(AgyGatewayScriptBuilder.renderScript(inferenceOrigin: origin, keyFilePath: keyFileURL.path, geminiWhitelist: models).utf8), permissions: 0o755, summary: "同步可执行包装层 agy-opl-gateway（0755，白名单：\(models.joined(separator: ", "))）"))
        let envText = "# Managed by OPL Gateway Companion (source this file only when routing agy via OPL Gateway)\nunset GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS GOOGLE_GENAI_USE_VERTEXAI GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GOOGLE_CLOUD_QUOTA_PROJECT\nexport GOOGLE_GEMINI_BASE_URL=\"\(origin)\"\nif [ -f \"\(keyFileURL.path)\" ]; then\n  export GEMINI_API_KEY=\"$(cat \"\(keyFileURL.path)\")\"\nfi\n"
        writes.append(PlannedFileWrite(targetURL: envSnippetURL, data: Data(envText.utf8), permissions: 0o600, summary: "更新按需加载的网关环境片段 agy-opl-gateway.sh（0600）"))
        return writes
    }
}
