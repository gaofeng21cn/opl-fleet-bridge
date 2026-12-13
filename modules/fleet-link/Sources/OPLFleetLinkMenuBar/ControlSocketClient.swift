#if os(macOS)
import Darwin
import Foundation

public struct ControlSocketError: LocalizedError, Sendable {
    public let code: String
    public let message: String

    public var errorDescription: String? { message }
}

private struct ControlEnvelope: Decodable {
    let ok: Bool
    let code: String?
    let message: String?
}

private struct ValueEnvelope<T: Decodable>: Decodable {
    let ok: Bool
    let value: T?
    let code: String?
    let message: String?
}

private struct AnyCodableValue: Encodable {
    let encodeClosure: (Encoder) throws -> Void

    init<T: Encodable>(_ value: T) {
        encodeClosure = { encoder in try value.encode(to: encoder) }
    }

    func encode(to encoder: Encoder) throws {
        try encodeClosure(encoder)
    }
}

public final class ControlSocketClient: @unchecked Sendable {
    public let dataDirectoryURL: URL
    private let queue = DispatchQueue(label: "com.onepersonlab.link.menubar.control", qos: .userInitiated, attributes: .concurrent)

    public init(dataDirectoryURL: URL = ControlSocketClient.defaultDataDirectory()) {
        self.dataDirectoryURL = dataDirectoryURL
    }

    public static func defaultDataDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["OPL_LINK_HOST_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".opl-link-host", isDirectory: true)
    }

    public var socketURL: URL {
        dataDirectoryURL.resolvingSymlinksInPath().appendingPathComponent("control.sock")
    }

    public func isSocketPresent() -> Bool {
        var st = stat()
        return lstat(socketURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK
    }

    public func status(timeout: TimeInterval = 3.0) async throws -> HostStatusSnapshot {
        try await invoke(command: "status", timeout: timeout)
    }

    public func pair() async throws -> HostPairingPayload {
        try await invoke(command: "pair", timeout: 10.0)
    }

    public func revokeDevice(id: String) async throws {
        _ = try await invokeRaw(command: "revoke", params: ["id": AnyCodableValue(id)], timeout: 10.0)
    }

    public func enableRemote() async throws {
        _ = try await invokeRaw(command: "enableRemote", params: [:], timeout: 8.0)
    }

    public func disableRemote() async throws {
        _ = try await invokeRaw(command: "disableRemote", params: [:], timeout: 8.0)
    }

    public func reconnectRemote() async throws {
        _ = try await invokeRaw(command: "reconnectRemote", params: [:], timeout: 10.0)
    }

    public func setHarnesses(_ ids: [String]) async throws {
        _ = try await invokeRaw(command: "setHarnesses", params: ["harnesses": AnyCodableValue(ids)], timeout: 10.0)
    }

    public func configureDesktop(installIfMissing: Bool = true, elevatePassword: Bool = false) async throws {
        _ = try await invokeRaw(
            command: "configureDesktop",
            params: [
                "installIfMissing": AnyCodableValue(installIfMissing),
                "elevatePassword": AnyCodableValue(elevatePassword),
            ],
            timeout: 190.0
        )
    }

    public func startCrossDesk(asyncInstall: Bool = true, rotatePassword: Bool = false) async throws {
        _ = try await invokeRaw(
            command: "crossdeskStart",
            params: [
                "asyncInstall": AnyCodableValue(asyncInstall),
                "rotatePassword": AnyCodableValue(rotatePassword),
            ],
            timeout: asyncInstall ? 15.0 : 195.0
        )
    }

    public func stopCrossDesk() async throws {
        _ = try await invokeRaw(
            command: "crossdeskStop",
            params: [:],
            timeout: 15.0
        )
    }

    public func setPreferences(singleIconCooperation: Bool? = nil, approvalMode: String? = nil) async throws {
        var params: [String: AnyCodableValue] = [:]
        if let singleIconCooperation {
            params["singleIconCooperation"] = AnyCodableValue(singleIconCooperation)
        }
        if let approvalMode {
            params["approvalMode"] = AnyCodableValue(approvalMode)
        }
        guard !params.isEmpty else { return }
        _ = try await invokeRaw(
            command: "setPreferences",
            params: params,
            timeout: 6.0
        )
    }

    public func reuseOplAccount(accessToken: String? = nil) async throws {
        var params: [String: AnyCodableValue] = ["mode": AnyCodableValue("reuse_opl")]
        if let token = accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            params["accessToken"] = AnyCodableValue(token)
        }
        _ = try await invokeRaw(
            command: "authorizeAccount",
            params: params,
            timeout: 45.0
        )
    }

    public func loginGateway(email: String, password: String) async throws -> HostAccountAuthResult {
        try await invoke(
            command: "authorizeAccount",
            params: [
                "mode": AnyCodableValue("gateway_login"),
                "email": AnyCodableValue(email),
                "password": AnyCodableValue(password),
            ],
            timeout: 20.0
        )
    }

    public func verifyGateway2FA(tempToken: String, code: String) async throws -> HostAccountAuthResult {
        try await invoke(
            command: "authorizeAccount",
            params: [
                "mode": AnyCodableValue("gateway_2fa"),
                "tempToken": AnyCodableValue(tempToken),
                "totpCode": AnyCodableValue(code),
            ],
            timeout: 20.0
        )
    }

    public func signOutAccount() async throws {
        _ = try await invokeRaw(
            command: "authorizeAccount",
            params: ["mode": AnyCodableValue("sign_out")],
            timeout: 12.0
        )
    }

    public func serviceAction(_ action: String) async throws {
        _ = try await invokeRaw(
            command: "serviceAction",
            params: ["action": AnyCodableValue(action)],
            timeout: 15.0
        )
    }

    public func sendMenuBarHeartbeat(singleIconCooperation: Bool, hidden: Bool) async throws {
        _ = try await invokeRaw(
            command: "menubarHeartbeat",
            params: [
                "pid": AnyCodableValue(Int(ProcessInfo.processInfo.processIdentifier)),
                "singleIconCooperation": AnyCodableValue(singleIconCooperation),
                "hidden": AnyCodableValue(hidden),
            ],
            timeout: 2.0
        )
    }

    public func sendOplAppAction(_ action: String, threadId: String? = nil) async throws {
        var params: [String: AnyCodableValue] = ["action": AnyCodableValue(action)]
        if let threadId {
            params["threadId"] = AnyCodableValue(threadId)
        }
        _ = try await invokeRaw(command: "oplAppAction", params: params, timeout: 6.0)
    }

    public func shutdownHost() async throws {
        _ = try await invokeRaw(command: "shutdown", params: [:], timeout: 5.0)
    }

    private func invoke<T: Decodable>(
        command: String,
        params: [String: AnyCodableValue] = [:],
        timeout: TimeInterval
    ) async throws -> T {
        let data = try await invokeRaw(command: command, params: params, timeout: timeout)
        let decoded = try JSONDecoder().decode(ValueEnvelope<T>.self, from: data)
        if !decoded.ok {
            throw ControlSocketError(
                code: decoded.code ?? "link_control_failed",
                message: Self.humanizedError(code: decoded.code, fallback: decoded.message)
            )
        }
        guard let value = decoded.value else {
            throw ControlSocketError(code: "link_control_invalid", message: "后台返回数据格式不完整。")
        }
        return value
    }

    private func invokeRaw(
        command: String,
        params: [String: AnyCodableValue],
        timeout: TimeInterval
    ) async throws -> Data {
        var body = params
        body["command"] = AnyCodableValue(command)
        let encoded = try JSONEncoder().encode(body) + Data([0x0A])
        let path = socketURL.path

        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let responseData = try Self.performSocketCall(path: path, requestData: encoded, timeout: timeout)
                    let envelope = try JSONDecoder().decode(ControlEnvelope.self, from: responseData)
                    if !envelope.ok {
                        throw ControlSocketError(
                            code: envelope.code ?? "link_control_failed",
                            message: Self.humanizedError(code: envelope.code, fallback: envelope.message)
                        )
                    }
                    continuation.resume(returning: responseData)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func performSocketCall(path: String, requestData: Data, timeout: TimeInterval) throws -> Data {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            throw ControlSocketError(code: "link_daemon_not_running", message: "远程后台服务尚未启动。")
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o600 else {
            throw ControlSocketError(code: "link_control_socket_invalid", message: "控制通道权限校验失败，无法连接后台。")
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ControlSocketError(code: "link_socket_failed", message: "无法创建本机通信连接。")
        }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }

        var tv = timeval(
            tv_sec: Int(timeout),
            tv_usec: __darwin_suseconds_t((timeout - floor(timeout)) * 1_000_000)
        )
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            throw ControlSocketError(code: "link_socket_path_too_long", message: "控制通道路径过长。")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in utf8.enumerated() {
                rawBuffer[idx] = byte
            }
        }

        let addrLen = socklen_t(MemoryLayout.offset(of: \sockaddr_un.sun_path)! + utf8.count + 1)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            throw ControlSocketError(code: "link_daemon_not_running", message: "无法连接到远程后台服务。")
        }

        var sent = 0
        try requestData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < requestData.count {
                let written = Darwin.write(fd, base.advanced(by: sent), requestData.count - sent)
                if written <= 0 {
                    throw ControlSocketError(code: "link_socket_write_failed", message: "发送控制请求失败。")
                }
                sent += written
            }
        }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let maxBytes = 1024 * 1024
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                result.append(contentsOf: buffer.prefix(count))
                if result.count > maxBytes {
                    throw ControlSocketError(code: "link_control_too_large", message: "后台响应超出限制。")
                }
            } else if count == 0 {
                break
            } else {
                if errno == EINTR { continue }
                throw ControlSocketError(code: "link_control_timeout", message: "等待后台响应超时，请稍后重试。")
            }
        }
        guard !result.isEmpty else {
            throw ControlSocketError(code: "link_control_unavailable", message: "后台服务意外关闭了连接。")
        }
        return result
    }

    private static func humanizedError(code: String?, fallback: String?) -> String {
        switch code {
        case "link_daemon_not_running":
            return "远程后台尚未运行。"
        case "link_account_required", "link_auth_invalid":
            return "请先登录有效的 OPL 账号，或核对邮箱、密码和验证码。"
        case "link_service_not_entitled":
            return "当前 OPL 账号尚未开通 OPL Link 远程服务权限。"
        case "link_host_connecting", "link_pairing_unavailable":
            return "正在连接远程服务，请稍等一两秒再生成二维码。"
        case "link_opl_app_offline":
            return "One Person Lab 当前未运行。"
        case "link_service_config_conflict":
            return "本机已存在不同配置的开机启动服务，可先关闭开机自启后再重新开启。"
        default:
            return fallback ?? "操作未完成，请稍后重试。"
        }
    }
}
#endif
