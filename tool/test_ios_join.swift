import Foundation

@main struct JoinTests {
    @MainActor static func main() async throws {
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
