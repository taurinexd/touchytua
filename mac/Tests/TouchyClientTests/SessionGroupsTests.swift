import Foundation
import Testing
@testable import TouchyClient
import TouchyProtocol

@Suite struct SessionGroupsTests {
    private let then = Date(timeIntervalSince1970: 1000)

    private func session(_ id: String, _ folder: String, state: SessionState = .done) -> Session {
        Session(id: id, title: id, cwd: "/Users/me/Code/\(folder)", state: state, lastEventAt: then)
    }

    private func items(_ groups: SessionGroups, _ sessions: [Session], waiting: Set<String> = []) -> [String] {
        groups.listing(sessions, waitingOnYou: { waiting.contains($0.id) }).map {
            switch $0 {
            case .session(let s): s.id
            case .group(let g): "\(g.name)(\(g.sessions.map(\.id).joined(separator: ",")))"
            }
        }
    }

    @Test func theFolderNameIsItsLastComponent() {
        #expect(SessionGroups.automaticName(for: "/Users/me/Code/uptonica") == "uptonica")
        #expect(SessionGroups.automaticName(for: "/Users/me/Code/uptonica/") == "uptonica")
        #expect(SessionGroups.automaticName(for: "/") == "/")
    }

    @Test func sessionsFromTheSameFolderMakeAGroup() {
        let list = [session("a", "uptonica"), session("b", "uptonica"), session("v", "vedetta")]
        #expect(items(SessionGroups(), list) == ["uptonica(a,b)", "v"])
    }

    @Test func aLoneSessionStaysACard() {
        #expect(items(SessionGroups(), [session("v", "vedetta")]) == ["v"])
    }

    @Test func theGroupTakesThePlaceOfItsFirstSession() {
        let list = [session("a", "uptonica"), session("v", "vedetta"), session("b", "uptonica")]
        #expect(items(SessionGroups(), list) == ["uptonica(a,b)", "v"])
    }

    @Test func aWaitingSessionShowsOnItsGroup() {
        let list = [session("a", "uptonica", state: .waiting), session("b", "uptonica")]
        let first = SessionGroups().listing(list, waitingOnYou: { $0.id == "a" }).first
        guard case .group(let group) = first else { Issue.record("no group"); return }
        #expect(group.state == .waiting)
        #expect(group.waiting == 1)
    }

    @Test func anOwnGroupBeatsTheFolder() {
        var groups = SessionGroups()
        groups.join("a", to: "Clima", at: then)
        groups.join("c", to: "Clima", at: then)
        let list = [session("a", "uptonica"), session("b", "uptonica"), session("z", "uptonica"),
                    session("c", "climaconvenienza")]
        #expect(items(groups, list) == ["Clima(a,c)", "uptonica(b,z)"])
        #expect(groups.isOwn(list[0]))
        #expect(!groups.isOwn(list[1]))
    }

    @Test func droppingOnAFolderGroupJoinsIt() {
        var groups = SessionGroups()
        groups.join("v", to: "uptonica", at: then)
        let list = [session("a", "uptonica"), session("b", "uptonica"), session("v", "vedetta")]
        #expect(items(groups, list) == ["uptonica(a,b,v)"])
    }

    @Test func removingTheSecondToLastDissolvesTheGroup() {
        var groups = SessionGroups()
        groups.join("a", to: "Clima", at: then)
        groups.join("c", to: "Clima", at: then)
        let list = [session("a", "uptonica"), session("c", "climaconvenienza")]
        groups.remove("a", among: list)
        #expect(!groups.isOwn(list[0]))
        #expect(!groups.isOwn(list[1]))
        #expect(!groups.isEdited)
    }

    @Test func removingFromABiggerGroupKeepsTheOthers() {
        var groups = SessionGroups()
        for id in ["a", "b", "c"] { groups.join(id, to: "Clima", at: then) }
        let list = [session("a", "x"), session("b", "y"), session("c", "z")]
        groups.remove("a", among: list)
        #expect(items(groups, list) == ["a", "Clima(b,c)"])
    }

    @Test func renameAssignsEveryMember() {
        var groups = SessionGroups()
        let list = [session("a", "uptonica"), session("b", "uptonica")]
        guard case .group(let group) = groups.listing(list, waitingOnYou: { _ in false }).first else {
            Issue.record("no group"); return
        }
        groups.rename(group, to: "Upt", at: then)
        #expect(items(groups, list) == ["Upt(a,b)"])
    }

    @Test func resetForgetsEverything() {
        var groups = SessionGroups()
        groups.join("a", to: "Clima", at: then)
        #expect(groups.isEdited)
        groups.reset()
        #expect(!groups.isEdited)
    }

    @Test func blankNameIsIgnored() {
        var groups = SessionGroups()
        groups.join("a", to: "   ", at: then)
        #expect(!groups.isEdited)
    }

    @Test func namesAreTrimmed() {
        var groups = SessionGroups()
        groups.join("a", to: " Clima ", at: then)
        groups.join("b", to: "Clima", at: then)
        #expect(items(groups, [session("a", "x"), session("b", "y")]) == ["Clima(a,b)"])
    }

    @Test func keepsAtMost300() {
        var groups = SessionGroups()
        for i in 0..<301 { groups.join("s\(i)", to: "G", at: Date(timeIntervalSince1970: Double(i))) }
        #expect(!groups.isOwn(session("s0", "x")))
        #expect(groups.isOwn(session("s300", "x")))
    }

    @Test func survivesARoundTrip() {
        var groups = SessionGroups()
        groups.join("a", to: "Clima", at: then)
        #expect(SessionGroups(data: groups.data) == groups)
        #expect(SessionGroups(data: Data("junk".utf8)) == SessionGroups())
    }
}
