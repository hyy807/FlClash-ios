import Foundation
import NetworkExtension

struct HandoffGate {
    private var connectedSince: TimeInterval?

    mutating func ready(_ status: NEVPNStatus, at now: TimeInterval) -> Bool {
        guard status == .connected else {
            connectedSince = nil
            return false
        }
        guard let since = connectedSince else {
            connectedSince = now
            return false
        }
        return now - since >= 0.5
    }

    private var began = false
    private var lostSince: TimeInterval?

    // A queued start may remain disconnected while iOS is releasing a different VPN.
    mutating func failed(_ status: NEVPNStatus, at now: TimeInterval) -> Bool {
        if status == .connecting || status == .connected || status == .reasserting { began = true }
        if status == .invalid { return true }
        guard began, status == .disconnected else {
            lostSince = nil
            return false
        }
        guard let since = lostSince else { lostSince = now; return false }
        return now - since >= 3
    }

    static func select(_ managers: [NETunnelProviderManager], host: String) -> NETunnelProviderManager? {
        let matching = managers.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == host + ".tunnel"
        }
        return matching.first { $0.connection.status == .connected }
            ?? matching.first { [.connecting, .reasserting, .disconnecting].contains($0.connection.status) }
            ?? matching.first
    }
}
