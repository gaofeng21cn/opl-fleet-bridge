@testable import CodexModelCore
import Foundation
import Testing

@Suite("CrommaCode & AGY Adapters + ACP Model Convergence")
struct AgentAdaptersCrommaAgyTests {
    @Test("CrommaCodeAdapter & AgyAdapter align with real instances/accounts schemas, enforce 0600 no-newline keys, strip GOOGLE_API_KEY, and perform bidirectional ACP session/set_config_option pinning")
    func crommaAndAgyContract() async throws {
        let fx = try IsolatedAdapterSandbox()
        defer { fx.cleanup() }

        let agentsDir = fx.envPaths.crommaHome.appendingPathComponent("agents", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        let agentProvidersURL = agentsDir.appendingPathComponent("providers.json")
        let googleSubJSON = """
        {
          "instances": [
            {
              "id": "antigravity",
              "kind": "vendor",
              "vendor": "antigravity",
              "label": "Antigravity (Official Google Subscription)",
              "enabled": true,
              "values": {
                "authMethod": "google-oauth"
              }
            },
            {
              "id": "antigravity-opl-gateway",
              "kind": "vendor",
              "vendor": "antigravity",
              "label": "Custom User Label",
              "enabled": true,
              "values": {
                "permissionMode": "ask",
                "customExtraField": "keep-me"
              }
            }
          ]
        }
        """
        try Data(googleSubJSON.utf8).write(to: agentProvidersURL)

        let modelProvidersURL = fx.envPaths.crommaHome.appendingPathComponent("model-providers.json")
        let existingModelProvidersJSON = """
        {
          "version": 1,
          "accounts": [
            {
              "id": "other-account",
              "name": "Other Provider",
              "auth": "oauth",
              "enabled": true
            }
          ]
        }
        """
        try Data(existingModelProvidersJSON.utf8).write(to: modelProvidersURL)

        let mockAgyURL = fx.envPaths.executableSearchPaths[0].appendingPathComponent("agy")
        let mockAgyStub = """
        #!/usr/bin/env python3
        import json, os, sys

        if len(sys.argv) > 1 and sys.argv[1] == "acp":
            pinned = {}
            while True:
                raw = sys.stdin.readline()
                if not raw:
                    break
                line = raw.strip()
                if not line:
                    continue
                req = json.loads(line)
                method = req.get("method")
                if method == "session/set_config_option":
                    sid = req.get("params", {}).get("sessionId")
                    val = req.get("params", {}).get("value")
                    pinned[sid] = val
                    sys.stdout.write(json.dumps({
                        "jsonrpc": "2.0",
                        "id": req.get("id"),
                        "result": {
                            "configOptions": [
                                {
                                    "id": "model",
                                    "currentValue": val,
                                    "options": [
                                        {"value": "gemini-3.1-pro", "name": "Gemini 3.1 Pro"},
                                        {"value": val, "name": val}
                                    ]
                                }
                            ]
                        }
                    }) + "\\n")
                    sys.stdout.flush()
                elif method in ("session/new", "session/load"):
                    sid = req.get("params", {}).get("sessionId") or "s-generated"
                    sys.stdout.write(json.dumps({
                        "jsonrpc": "2.0",
                        "id": req.get("id"),
                        "result": {
                            "sessionId": sid,
                            "configOptions": [
                                {
                                    "id": "model",
                                    "currentValue": "gemini-3.1-pro",
                                    "options": [
                                        {"value": "gemini-3.1-pro", "name": "Gemini 3.1 Pro"},
                                        {"value": "gemini-4-neon", "name": "Gemini 4 Neon"}
                                    ]
                                }
                            ],
                            "models": {
                                "currentModelId": "gemini-3.1-pro-high",
                                "availableModels": [
                                    {"modelId": "gemini-3.1-pro-high"},
                                    {"modelId": "gemini-4-neon-high"}
                                ]
                            }
                        }
                    }) + "\\n")
                    sys.stdout.flush()
                elif method == "session/set_model":
                    sid = req.get("params", {}).get("sessionId") or "s1"
                    sys.stdout.write(json.dumps({
                        "jsonrpc": "2.0",
                        "id": req.get("id"),
                        "result": {
                            "pinnedFromNew": pinned.get(sid),
                            "receivedSetModel": req.get("params", {}).get("model")
                        }
                    }) + "\\n")
                    sys.stdout.flush()
            sys.exit(0)

        sys.stdout.write(json.dumps({
            "base": os.environ.get("GOOGLE_GEMINI_BASE_URL", ""),
            "gcp": os.environ.get("GOOGLE_CLOUD_PROJECT", ""),
            "google_api_key_present": "GOOGLE_API_KEY" in os.environ,
            "gemini_api_key": os.environ.get("GEMINI_API_KEY", "")
        }) + "\\n")
        """
        try Data(mockAgyStub.utf8).write(to: mockAgyURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockAgyURL.path)

        let orchestrator = fx.makeOrchestrator()
        let crommaAdapter = CrommaCodeAdapter(environmentPaths: fx.envPaths)
        let agyAdapter = AgyAdapter(environmentPaths: fx.envPaths)

        #expect(crommaAdapter.detectInstalled().installed == true)
        #expect(agyAdapter.detectInstalled().installed == true)

        let applied = try crommaAdapter.applyAtomicallyWithBackup(context: orchestrator.makeContext())
        #expect(applied.status == "applied")

        // Verify idempotency (updated_at must NOT churn on unchanged model-providers.json!)
        let modelProvidersDataFirst = try Data(contentsOf: modelProvidersURL)
        let firstModelRoot = try #require(JSONSerialization.jsonObject(with: modelProvidersDataFirst) as? [String: Any])
        let firstAccounts = try #require(firstModelRoot["accounts"] as? [[String: Any]])
        let firstDSAccount = try #require(firstAccounts.first { ($0["id"] as? String) == "opl-gateway-deepseek" })
        let firstTimestamp = (firstDSAccount["updated_at"] as? NSNumber)?.int64Value
        #expect(firstTimestamp != nil)

        #expect(try crommaAdapter.applyAtomicallyWithBackup(context: orchestrator.makeContext()).status == "no_change")
        let secondModelRoot = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: modelProvidersURL)) as? [String: Any])
        let secondDSAccount = try #require((secondModelRoot["accounts"] as? [[String: Any]])?.first { ($0["id"] as? String) == "opl-gateway-deepseek" })
        #expect((secondDSAccount["updated_at"] as? NSNumber)?.int64Value == firstTimestamp)

        // Verify exact model-providers.json schema & preserved sibling account
        #expect(secondModelRoot["version"] as? Int == 1)
        #expect(firstAccounts.contains { ($0["id"] as? String) == "other-account" && ($0["auth"] as? String) == "oauth" })
        #expect(secondDSAccount["auth"] as? String == "api_key")
        let dshRuntime = try #require((secondDSAccount["runtimes"] as? [String: Any])?["dsh"] as? [String: Any])
        #expect(dshRuntime["base_url"] as? String == "https://gateway.medopl.com")
        #expect(dshRuntime["protocol"] as? String == "openai_responses")
        #expect(dshRuntime["default_model"] as? String == "deepseek-flash")
        let dsModels = try #require(dshRuntime["models"] as? [[String: Any]])
        #expect(dsModels.first?["id"] as? String == "deepseek-flash")
        #expect(dsModels.first?["context_window"] as? Int == 1_048_576)

        // Verify key files: canonical filenames, 0600, zero trailing newline
        let geminiKeyFile = fx.envPaths.crommaHome.appendingPathComponent("keys/agent.antigravity-opl-gateway.apiKey.key")
        let deepseekKeyFile = fx.envPaths.crommaHome.appendingPathComponent("keys/account.opl-gateway-deepseek.dsh.key")
        let wrapperScript = fx.envPaths.crommaHome.appendingPathComponent("bin/agy-opl-gateway")

        #expect(try fx.posixMode(of: geminiKeyFile) == 0o600)
        #expect(try fx.posixMode(of: deepseekKeyFile) == 0o600)
        #expect(try fx.posixMode(of: wrapperScript) == 0o755)
        #expect(String(data: try Data(contentsOf: geminiKeyFile), encoding: .utf8) == fx.geminiVal)
        #expect(String(data: try Data(contentsOf: deepseekKeyFile), encoding: .utf8) == fx.deepseekVal)

        // Verify real `instances[]` schema and non-clobbering of Google subscription & user `values`
        let providersRoot = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: agentProvidersURL)) as? [String: Any])
        let list = try #require(providersRoot["instances"] as? [[String: Any]])
        #expect(list.count == 2)
        let googleInst = try #require(list.first { ($0["id"] as? String) == "antigravity" })
        #expect((googleInst["values"] as? [String: Any])?["authMethod"] as? String == "google-oauth")
        let gwInst = try #require(list.first { ($0["id"] as? String) == "antigravity-opl-gateway" })
        #expect(gwInst["kind"] as? String == "vendor")
        #expect(gwInst["vendor"] as? String == "antigravity")
        #expect(gwInst["label"] as? String == "Custom User Label")
        #expect(gwInst["enabled"] as? Bool == true)
        #expect(gwInst["authMode"] == nil)
        #expect(gwInst["command"] == nil)
        let gwValues = try #require(gwInst["values"] as? [String: Any])
        #expect(gwValues["authMethod"] as? String == "gemini-api-key")
        #expect(gwValues["permissionMode"] as? String == "ask")
        #expect(gwValues["customExtraField"] as? String == "keep-me")
        #expect(gwValues["binaryPath"] as? String == wrapperScript.path)

        // Self-test + GCP/GOOGLE_API_KEY stripping check
        let selfTest = AgyGatewayScriptBuilder.verifyWrapperSelfTest(scriptURL: wrapperScript)
        #expect(selfTest.ok == true)
        #expect(selfTest.allowedModels == ["gemini-4-neon"])

        let directExec = try ProcessRunner.run(
            wrapperScript,
            arguments: ["--version"],
            environment: [
                "AGY_REAL_BIN": mockAgyURL.path,
                "GOOGLE_CLOUD_PROJECT": "must-be-cleared",
                "GOOGLE_API_KEY": "must-be-stripped"
            ]
        )
        #expect(directExec.exitCode == 0)
        let directObj = try #require(JSONSerialization.jsonObject(with: Data(directExec.standardOutput.utf8)) as? [String: Any])
        #expect(directObj["base"] as? String == "https://gateway.medopl.com")
        #expect(directObj["gcp"] as? String == "")
        #expect(directObj["google_api_key_present"] as? Bool == false)
        #expect(directObj["gemini_api_key"] as? String == fx.geminiVal)

        // Bidirectional ACP stdio test: session/new triggers internal session/set_config_option + filters configOptions & availableModels!
        let acpRun = try ProcessRunner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                """
                printf '%s\\n%s\\n' \
                  '{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/tmp"}}' \
                  '{"jsonrpc":"2.0","id":2,"method":"session/set_model","params":{"sessionId":"s-generated","model":"gemini-3.1-pro"}}' \
                | AGY_REAL_BIN="\(mockAgyURL.path)" GOOGLE_API_KEY="must-be-stripped" "\(wrapperScript.path)" acp
                """
            ]
        )
        #expect(acpRun.exitCode == 0)
        let outLines = acpRun.standardOutput.split(separator: "\n")
        #expect(outLines.count == 2)

        let sessionResp = try #require(JSONSerialization.jsonObject(with: Data(outLines[0].utf8)) as? [String: Any])
        let sessionResult = try #require(sessionResp["result"] as? [String: Any])
        let configOptions = try #require(sessionResult["configOptions"] as? [[String: Any]])
        let modelOpt = try #require(configOptions.first { ($0["id"] as? String) == "model" })
        #expect(modelOpt["currentValue"] as? String == "gemini-4-neon")
        let keptOptValues = ((modelOpt["options"] as? [[String: Any]]) ?? []).compactMap { $0["value"] as? String }
        #expect(keptOptValues == ["gemini-4-neon"])

        let modelsObj = try #require(sessionResult["models"] as? [String: Any])
        #expect(modelsObj["currentModelId"] as? String == "gemini-4-neon-high")
        let avail = try #require(modelsObj["availableModels"] as? [[String: Any]])
        #expect(avail.map { $0["modelId"] as? String } == ["gemini-4-neon-high"])

        let setModelResp = try #require(JSONSerialization.jsonObject(with: Data(outLines[1].utf8)) as? [String: Any])
        let setModelResult = try #require(setModelResp["result"] as? [String: Any])
        // Confirms wrapper actually sent `session/set_config_option(value="gemini-4-neon")` BEFORE client got response
        #expect(setModelResult["pinnedFromNew"] as? String == "gemini-4-neon")
        #expect(setModelResult["receivedSetModel"] as? String == "gemini-4-neon")

        let doctor = await agyAdapter.verifyConnectivity(
            context: orchestrator.makeContext(),
            transport: orchestrator.transport
        )
        #expect(doctor.ok == true)
        #expect(doctor.acpConvergenceVerified == true)
    }
}
