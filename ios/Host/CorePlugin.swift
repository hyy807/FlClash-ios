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
    private var startTask: Task<String?, Error>?
    private var owned: (id: String, date: Date, inode: UInt64)?
    private var starting: Bool { startTask != nil }
    private var stopping = false
    private var resumeTicket: ResumeTicket?

    private func clearSession() {
        owned = nil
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
        case "start": return try await start(options: arguments as? String)
        case "rollback":
            guard let id = arguments as? String else { throw CoreError("missing launch ID") }
            try await stop(rollback: id)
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
        flc_mark_app_host()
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
            manager = HandoffGate.select(all, host: host)
        }
        #endif
        return manager
    }

    private func start(options: String?) async throws -> String? {
        guard !starting else { throw CoreError("VPN start already in progress") }
        guard !stopping else { throw CoreError("VPN stop in progress") }
        let task = Task { try await self.begin(options: options) }
        startTask = task
        defer { startTask = nil }
        return try await task.value
    }

    private func begin(options: String?) async throws -> String? {
        for attempt in 0...1 {
            do {
                let id = try await startOnce(options: options)
                if #available(iOS 18.0, *) { ControlCenter.shared.reloadAllControls() }
                return id
            } catch let error as NEVPNError where error.code == .configurationStale && attempt == 0 {
                // Preferences changed while switching providers. Re-read, never stop another VPN.
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        throw CoreError("VPN preferences still stale")
    }

    private func startOnce(options: String?) async throws -> String? {
        manager = nil
        let manager = try await loaded() ?? NETunnelProviderManager()
        var gate = HandoffGate()
        try Task.checkCancellation()
        let settleBy = ProcessInfo.processInfo.systemUptime + Self.stopTimeout
        while manager.connection.status != .disconnected && manager.connection.status != .invalid {
            let now = ProcessInfo.processInfo.systemUptime
            if gate.ready(manager.connection.status, at: now) {
                try Task.checkCancellation()
                await OnDemand.resume(manager)
                return nil
            }
            guard now < settleBy else { throw CoreError("VPN transition still in progress (handoff-v5)") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try Task.checkCancellation()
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
        try Task.checkCancellation()
        let launch = try LaunchSession()
        let issued = manager.connection.status == .disconnected
        if issued { try manager.connection.startVPNTunnel(options: launch.startOptions) }
        gate = HandoffGate()
        let deadline = ProcessInfo.processInfo.systemUptime + Self.startTimeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            let status = manager.connection.status
            let now = ProcessInfo.processInfo.systemUptime
            if gate.ready(status, at: now) {
                try Task.checkCancellation()
                let date = manager.connection.connectedDate
                let socket = listener()
                if issued { remember(launch.token, for: manager.connection) }
                await OnDemand.resume(manager)
                try Task.checkCancellation()
                guard issued, let date, let socket, self.manager === manager,
                      manager.connection.connectedDate == date, listener()?.inode == socket.inode else { return nil }
                let id = UUID().uuidString
                owned = (id, date, socket.inode)
                return id
            }
            if gate.failed(status, at: now) {
                let cause = await Self.lastError(manager.connection)
                try Task.checkCancellation()
                guard manager.connection.status == status else { continue }
                throw cause ?? CoreError("VPN handoff failed (v5). Disconnect the other VPN and retry.")
            }
        }
        let cause = await Self.lastError(manager.connection)
        try Task.checkCancellation()
        if issued && manager.connection.status == .connecting { manager.connection.stopVPNTunnel() }
        if let cause { throw cause }
        throw CoreError("the tunnel did not start in \(Int(Self.startTimeout))s")
    }

    private func stop(rollback id: String? = nil) async throws {
        if let id {
            guard !starting, !stopping, let owned, owned.id == id, let manager,
                  manager.connection.status == .connected, manager.connection.connectedDate == owned.date,
                  listener()?.inode == owned.inode else { return }
            stopping = true
            defer { stopping = false }
            try await OnDemand.pause(manager)
            guard self.manager === manager, self.owned?.id == id,
                  manager.connection.status == .connected, manager.connection.connectedDate == owned.date,
                  listener()?.inode == owned.inode else { return }
            try await disconnect(manager.connection)
            return
        }
        guard !stopping else { throw CoreError("VPN stop already in progress") }
        stopping = true
        defer { stopping = false }
        startTask?.cancel()
        if let task = startTask { _ = await task.result }
        manager = nil
        guard let manager = try await loaded() else { return }
        try await OnDemand.pause(manager)
        try await disconnect(manager.connection)
    }

    private func disconnect(_ connection: NEVPNConnection) async throws {
        clearSession()
        connection.stopVPNTunnel()
        let deadline = ProcessInfo.processInfo.systemUptime + Self.stopTimeout
        while connection.status != .disconnected && connection.status != .invalid {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CoreError("the tunnel did not stop in \(Int(Self.stopTimeout))s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func ask(_ message: String) async throws -> Any? {
        guard let session = try await loaded()?.connection as? NETunnelProviderSession else {
            throw CoreError("no tunnel is configured")
        }
        let dateAtSend = session.connectedDate
        let inodeAtSend = message == Shared.messageSession ? listener()?.inode : nil
        let deadline = ProcessInfo.processInfo.systemUptime + 7
        let reply = try await JoinPolicy.reply(join: message == Shared.messageSession, active: {
            self.manager?.connection === session && session.connectedDate == dateAtSend &&
                (session.status == .connected || session.status == .reasserting) &&
                ProcessInfo.processInfo.systemUptime < deadline
        }) {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, self.manager?.connection === session,
                  session.connectedDate == dateAtSend else { return nil }
            return try await ProviderReply.request(milliseconds: UInt64(min(remaining, 6) * 1000)) { finish in
                try session.sendProviderMessage(Data(message.utf8), responseHandler: finish)
            }
        }
        guard manager?.connection === session, dateAtSend == session.connectedDate else {
            throw CoreError("VPN session changed during request (v5)")
        }
        if let inodeAtSend, listener()?.inode != inodeAtSend {
            throw CoreError("VPN listener changed during request (v5)")
        }
        guard let reply else {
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
