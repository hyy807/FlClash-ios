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
        let launch = try LaunchSession(options: "{}")
        precondition(launch.token.count == 32)
        let other = try LaunchSession(options: nil)
        precondition(other.token != launch.token)
        precondition(LaunchSession.received(launch.startOptions) == launch.token)
        precondition(LaunchSession.received(nil) == nil)
        precondition(LaunchSession.received([LaunchSession.key: "bad" as NSString]) == nil)
        let fallback = launch.reply(path: "/test.sock", connected: true)
        precondition(fallback?["token"] as? String == launch.token)
        precondition(fallback?["path"] as? String == "/test.sock")
        precondition(fallback?["options"] as? String == "{}")
        precondition(fallback?["digest"] == nil)
        precondition(launch.reply(path: "/test.sock", connected: false) == nil)
        precondition(launch.reply(path: "/test.sock", connected: true, now: launch.created + 100) == nil)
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
