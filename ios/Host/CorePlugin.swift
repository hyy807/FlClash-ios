import Flutter
import Network
import NetworkExtension
import WidgetKit

/// What lib/core/ios/tunnel.dart calls: the Core in this process and the packet tunnel's lifecycle.
@MainActor
final class CorePlugin {
    private static let startTimeout: TimeInterval = 60
    private static let stopTimeout: TimeInterval = 15
    private let channel: FlutterMethodChannel
    private let monitor = NWPathMonitor()
    private let installer = CertificateInstaller()
    private var manager: NETunnelProviderManager?
    private var starting = false
    private var pendingLaunch: LaunchSession?
    private var resumeTicket: ResumeTicket?

    private func clearSession() {
        pendingLaunch = nil
        resumeTicket = nil
        TicketStore.clear()
    }

    private func listener() -> (path: String, inode: UInt64)? {
        guard let path = try? Shared.socket().path,
              let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeSocket,
              let inode = attrs[.systemFileNumber] as? NSNumber else { return nil }
        return (path, inode.uint64Value)
    }

    private func remember(_ token: String, for connection: NEVPNConnection) {
        guard manager?.connection === connection, connection.status == .connected,
              let date = connection.connectedDate, let socket = listener() else { return }
        if let saved = resumeTicket, saved.matches(date, socket.inode), saved.token == token { return }
        let ticket = ResumeTicket(date: date, inode: socket.inode, token: token)
        guard ticket.matches(date, socket.inode) else { return }
        resumeTicket = ticket
        TicketStore.save(ticket)
    }
    private var observer: NSObjectProtocol?

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "com.follow.clash/ios_core", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            Task { @MainActor in
                do { result(try await self?.handle(call.method, call.arguments)) } catch {
                    result(FlutterError(code: "ios_core", message: error.localizedDescription, details: nil))
                }
            }
        }
    }

    private func handle(_ method: String, _ arguments: Any?) async throws -> Any? {
        switch method {
        case "homePath": return try Shared.home().path
        case "startCore": try startCore()
        case "systemDns": return Shared.systemDNS()
        case "watch": watch()
        case "certificateTrust": return try await certificateTrust(arguments)
        case "installCertificate":
            guard let certificate = arguments as? FlutterStandardTypedData else { throw CoreError("no certificate") }
            try await installer.open(certificate.data)
        case "status": return Self.name(try await loaded()?.connection.status ?? .invalid)
        case "start": try await start(options: arguments as? String)
        case "stop": try await stop()
        case "alwaysOn": return OnDemand.isWanted
        case "setAlwaysOn":
            manager = nil
            try await OnDemand.want(arguments as? Bool ?? false, loaded())
        case "setStyle": WindowStyle.set(arguments as? String)
        case "askNotifications": try await ScriptNoticeCenter.shared.ask()
        case "keepAwake": BackgroundTime.take()
        case "unpackData": try await RuleData.unpack(arguments)
        case Shared.messageSession, Shared.messageMemory: return try await ask(method)
        default: return FlutterMethodNotImplemented
        }
        return nil
    }

    /// The name of a Dart `MitmTrust`. An installed root passes the basic policy at once, and the SSL one only
    /// after the user turns on full trust.
    private func certificateTrust(_ arguments: Any?) async throws -> String {
        guard let map = arguments as? [String: Any], let host = map["host"] as? String,
              let leaf = map["leaf"] as? FlutterStandardTypedData, let ca = map["ca"] as? FlutterStandardTypedData
        else { throw CoreError("certificateTrust: bad arguments") }
        let chain = [leaf.data, ca.data]
        return try await Task.detached {
            let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            guard certificates.count == chain.count else { throw CoreError("the certificate cannot be read") }
            func passes(_ policy: SecPolicy) throws -> Bool {
                var trust: SecTrust?
                guard SecTrustCreateWithCertificates(certificates as CFArray, policy, &trust) == errSecSuccess,
                      let trust
                else { throw CoreError("the certificate cannot be checked") }
                return SecTrustEvaluateWithError(trust, nil)
            }
            if try passes(SecPolicyCreateSSL(true, host as CFString)) { return "ready" }
            return try passes(SecPolicyCreateBasicX509()) ? "untrusted" : "notInstalled"
        }.value
    }

    private func startCore() throws {
        // The app has no 50 MiB limit, unlike the extension the Core's defaults are for.
        var options = ConcordIosOptions(worker_threads: 4, memory_limit: 1 << 30, memory_safety_margin: 128 << 20)
        ScriptHost.install()
        guard concord_start(&options) == 0 else { throw CoreError("the Core did not start") }
    }

    private func watch() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let connection = note.object as? NEVPNConnection else { return }
            Task { @MainActor in await self?.report(connection) }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let state: [String: Any] = [
                "wifi": path.usesInterfaceType(.wifi) || path.availableInterfaces.contains { $0.type == .wifi },
                "vpn": path.usesInterfaceType(.other),
            ]
            Task { @MainActor in self?.channel.invokeMethod("network", arguments: state) }
        }
        monitor.start(queue: .main)
    }

    private func report(_ connection: NEVPNConnection) async {
        guard manager?.connection === connection else { return }
        let status = connection.status
        if starting { return } // start() owns transient status changes during handoff.
        if status == .disconnected || status == .invalid { clearSession() }
        let error = status == .disconnected ? await Self.lastError(connection) : nil
        guard !starting, manager?.connection === connection, connection.status == status else { return }
        channel.invokeMethod("status", arguments: [
            "status": Self.name(status), "error": error?.localizedDescription ?? NSNull(),
        ])
        if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
    }

    private func loaded() async throws -> NETunnelProviderManager? {
        // The simulator has no VPN service to ask.
        #if !targetEnvironment(simulator)
        if manager == nil, let host = Bundle.main.bundleIdentifier {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            let ours = all.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == host + ".tunnel"
            }
            manager = ours.first { $0.connection.status == .connected } ?? ours.first
        }
        #endif
        return manager
    }

    private func start(options: String?) async throws {
        guard !starting else { throw CoreError("VPN start already in progress") }
        starting = true
        defer { starting = false }
        for attempt in 0...1 {
            do {
                try await startOnce(options: options)
                if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
                return
            } catch let error as NEVPNError where error.code == .configurationStale && attempt == 0 {
                // Preferences changed while switching providers. Re-read, never stop another VPN.
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func startOnce(options: String?) async throws {
        pendingLaunch = nil
        manager = nil
        let manager = try await loaded() ?? NETunnelProviderManager()
        var gate = HandoffGate()
        let settleBy = ProcessInfo.processInfo.systemUptime + Self.stopTimeout
        while manager.connection.status != .disconnected && manager.connection.status != .invalid {
            let now = ProcessInfo.processInfo.systemUptime
            if gate.ready(manager.connection.status, at: now) { return await OnDemand.resume(manager) }
            guard now < settleBy else { throw CoreError("VPN transition still in progress (handoff-v4)") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        clearSession()
        let settings = NETunnelProviderProtocol()
        settings.providerBundleIdentifier = Bundle.main.bundleIdentifier! + ".tunnel"
        settings.serverAddress = "SwiftFlClash"
        settings.providerConfiguration = options.map { [TunnelOptions.key: $0] }
        manager.protocolConfiguration = settings
        manager.localizedDescription = "SwiftFlClash"
        manager.isEnabled = true
        manager.onDemandRules = OnDemand.rules
        manager.isOnDemandEnabled = false
        try await manager.saveToPreferences()
        // A manager saved for the first time starts only after it is loaded again.
        try await manager.loadFromPreferences()
        self.manager = manager
        let launch = try LaunchSession(options: options)
        try manager.connection.startVPNTunnel(options: launch.startOptions)
        var disconnectedSince: TimeInterval?
        gate = HandoffGate()
        let deadline = ProcessInfo.processInfo.systemUptime + Self.startTimeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            let status = manager.connection.status
            let now = ProcessInfo.processInfo.systemUptime
            if gate.ready(status, at: now) {
                pendingLaunch = launch
                remember(launch.token, for: manager.connection)
                return await OnDemand.resume(manager)
            }
            if status == .disconnected || status == .invalid {
                if let since = disconnectedSince, now - since >= 3 {
                    let cause = await Self.lastError(manager.connection)
                    guard manager.connection.status == status else { disconnectedSince = nil; continue }
                    throw cause ?? CoreError("VPN handoff failed (handoff-v4). Disconnect the other VPN and retry.")
                }
                if disconnectedSince == nil { disconnectedSince = now }
            } else {
                disconnectedSince = nil
            }
        }
        manager.connection.stopVPNTunnel()
        throw CoreError("the tunnel did not start in \(Int(Self.startTimeout))s")
    }

    private func stop() async throws {
        pendingLaunch = nil
        manager = nil
        guard let manager = try await loaded() else { return }
        try await OnDemand.pause(manager)
        let connection = manager.connection
        clearSession()
        connection.stopVPNTunnel()
        let deadline = Date().addingTimeInterval(Self.stopTimeout)
        while connection.status != .disconnected && connection.status != .invalid {
            guard Date() < deadline else { throw CoreError("the tunnel did not stop in \(Int(Self.stopTimeout))s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func ask(_ message: String) async throws -> Any? {
        guard let session = try await loaded()?.connection as? NETunnelProviderSession else {
            throw CoreError("no tunnel is configured")
        }
        let launch = message == Shared.messageSession ? pendingLaunch : nil
        if message == Shared.messageSession { pendingLaunch = nil }
        let reply = try await JoinPolicy.reply(join: message == Shared.messageSession, active: {
            session.status == .connected || session.status == .reasserting
        }) {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    try session.sendProviderMessage(Data(message.utf8)) { continuation.resume(returning: $0) }
                } catch { continuation.resume(throwing: error) }
            }
        }
        guard let reply else {
            if let launch, manager?.connection === session, session.status == .connected,
               let fallback = launch.reply(path: try Shared.socket().path, connected: session.status == .connected) {
                remember(launch.token, for: session)
                return fallback
            }
            if message == Shared.messageSession, manager?.connection === session, session.status == .connected {
                guard let socket = listener() else { throw CoreError("VPN connected but shared listener missing (resume-v3)") }
                guard let date = session.connectedDate, let ticket = resumeTicket ?? TicketStore.load(),
                      ticket.matches(date, socket.inode) else {
                    throw CoreError("VPN session unavailable (resume-v3): stop VPN in Settings and start it in SwiftFlClash")
                }
                let settings = manager?.protocolConfiguration as? NETunnelProviderProtocol
                var info: [String: Any] = ["token": ticket.token, "path": socket.path,
                                           "startedAt": Int(date.timeIntervalSince1970 * 1000)]
                info["options"] = settings?.providerConfiguration?[TunnelOptions.key] as? String
                return info
            }
            if session.status == .disconnected, let error = await Self.lastError(session) { throw error }
            throw CoreError("the tunnel did not answer (\(message), \(Self.name(session.status)))")
        }
        let decoded = try JSONSerialization.jsonObject(with: reply)
        if message == Shared.messageSession, let token = (decoded as? [String: Any])?["token"] as? String {
            remember(token, for: session)
        }
        return decoded
    }

    private static func lastError(_ connection: NEVPNConnection) async -> Error? {
        await withCheckedContinuation { continuation in
            connection.fetchLastDisconnectError { continuation.resume(returning: $0) }
        }
    }

    private static func name(_ status: NEVPNStatus) -> String {
        switch status {
        case .connected, .reasserting: return "connected"
        case .connecting: return "connecting"
        case .disconnecting: return "disconnecting"
        default: return "disconnected"
        }
    }
}
