import Foundation
import NetworkExtension

@main struct JoinTests {
    @MainActor static func main() async throws {
        var switchGate = HandoffGate()
        precondition(!switchGate.ready(.connecting, at: 0))
        precondition(!switchGate.ready(.connected, at: 0.1))
        precondition(!switchGate.ready(.disconnecting, at: 0.2))
        precondition(!switchGate.ready(.disconnected, at: 0.3))
        precondition(!switchGate.ready(.connected, at: 1))
        precondition(switchGate.ready(.connected, at: 1.6))
        precondition(!switchGate.ready(.reasserting, at: 2))
        precondition(!switchGate.ready(.connected, at: 2.1))
        precondition(!switchGate.ready(.invalid, at: 3))
        var slow = HandoffGate()
        precondition(!slow.failed(.disconnected, at: 0))
        precondition(!slow.failed(.disconnected, at: 6))
        precondition(!slow.failed(.connecting, at: 7))
        precondition(!slow.failed(.disconnected, at: 8))
        precondition(slow.failed(.disconnected, at: 11))
        precondition(!slow.failed(.connected, at: 12))
        var queued = HandoffGate()
        precondition(queued.failed(.invalid, at: 0))
        precondition(!queued.failed(.connecting, at: 1))
        precondition(!queued.failed(.disconnected, at: 2))
        queued = HandoffGate()
        precondition(!queued.failed(.disconnected, at: 3))
        precondition(!queued.failed(.disconnected, at: 9))
        let timed = try await ProviderReply.request(milliseconds: 10) { finish in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { finish(Data([2])) }
        }
        precondition(timed == nil)
        let first = try await ProviderReply.request(milliseconds: 100) { finish in
            finish(Data([1])); finish(Data([2]))
        }
        precondition(first == Data([1]))
        try await Task.sleep(nanoseconds: 50_000_000)
        var sends = 0
        let recovered = try await JoinPolicy.reply(join: true, active: { true }) {
            sends += 1
            if sends == 1 { throw NSError(domain: "test", code: 1) }
            return Data([3])
        }
        precondition(sends == 2 && recovered == Data([3]))
        let launch = try LaunchSession()
        precondition(launch.token.count == 32)
        let other = try LaunchSession()
        precondition(other.token != launch.token)
        precondition(LaunchSession.received(launch.startOptions) == launch.token)
        precondition(LaunchSession.received(nil) == nil)
        precondition(LaunchSession.received([LaunchSession.key: "bad" as NSString]) == nil)
        let stamp = Date(timeIntervalSince1970: 12345)
        let entry = ResumeTicket(date: stamp, inode: 41, token: launch.token)
        let data = try JSONEncoder().encode(entry)
        let restored = try JSONDecoder().decode(ResumeTicket.self, from: data)
        for _ in 0..<5 {
            precondition(restored.matches(stamp, 41))
        }
        precondition(!restored.matches(nil, 41))
        precondition(!restored.matches(stamp, 42))
        precondition(!restored.matches(stamp.addingTimeInterval(1), 41))
        precondition(!ResumeTicket(date: stamp, inode: 41, token: "bad").matches(stamp, 41))
        let groups = ["group.z", "group.a", "group.a", "*", "group.bad/name"]
        precondition(JoinPolicy.groups("group.old", groups) == ["group.a", "group.z"])
        precondition(JoinPolicy.groups("group.z", groups) == ["group.z", "group.a"])
        precondition(JoinPolicy.groups("group.store", nil) == ["group.store"])
        precondition(JoinPolicy.groups("group.old", []).isEmpty)
        for (join, active, successAt, expected) in [(true,true,2,2), (true,true,9,4), (false,true,2,1), (true,false,2,1), (true,true,1,1)] {
            var attempts = 0
            let result = try await JoinPolicy.reply(join: join, active: { active }) {
                attempts += 1
                return attempts == successAt ? Data([1]) : nil
            }
            precondition(attempts == expected && (result != nil) == (successAt == expected))
        }
        print("App group and session handshake tests passed")
    }
}
