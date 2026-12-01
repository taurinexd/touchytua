import Foundation
import TouchyProtocol

/// How the list gathers sessions, kept on the phone: by the folder each one
/// started in, unless it was put in a group of its own by hand. A group is
/// its name, so a session dropped on the folder's group joins that very one.
public struct SessionGroups: Codable, Equatable, Sendable {
    /// Sessions end and their ids are never seen again: beyond this many,
    /// the oldest choices are forgotten.
    static let most = 300

    private struct Entry: Codable, Equatable, Sendable {
        var name: String
        var at: Date
    }

    private var entries: [String: Entry] = [:]

    public init() {}

    /// As kept between launches; anything unreadable is no choice at all.
    public init(data: Data) {
        self = (try? JSONDecoder().decode(SessionGroups.self, from: data)) ?? SessionGroups()
    }

    public var data: Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// The group a folder makes: the last part of its path.
    public static func automaticName(for cwd: String) -> String {
        let last = URL(fileURLWithPath: cwd).lastPathComponent
        return last.isEmpty ? cwd : last
    }

    public func name(of session: Session) -> String {
        entries[session.id]?.name ?? Self.automaticName(for: session.cwd)
    }

    public func isOwn(_ session: Session) -> Bool { entries[session.id] != nil }

    /// True once anything was moved by hand.
    public var isEdited: Bool { !entries.isEmpty }

    public mutating func join(_ sessionId: String, to name: String, at now: Date) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        entries[sessionId] = Entry(name: name, at: now)
        if entries.count > Self.most {
            for id in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(entries.count - Self.most).map(\.key) {
                entries[id] = nil
            }
        }
    }

    /// Back to the folder's group. A group made by hand that is left with
    /// one session is no group any more: that one goes back too.
    public mutating func remove(_ sessionId: String, among sessions: [Session]) {
        guard let name = entries.removeValue(forKey: sessionId)?.name else { return }
        let left = sessions.filter { entries[$0.id]?.name == name }
        if left.count == 1 { entries[left[0].id] = nil }
    }

    public mutating func rename(_ group: SessionGroup, to name: String, at now: Date) {
        for session in group.sessions { join(session.id, to: name, at: now) }
    }

    public mutating func reset() { entries = [:] }

    /// The list as shown: sessions in the order given, a group of two or more
    /// in the place of its first one.
    public func listing(_ sessions: [Session], waitingOnYou: (Session) -> Bool) -> [SessionListItem] {
        var members: [String: [Session]] = [:]
        for session in sessions { members[name(of: session), default: []].append(session) }
        var placed = Set<String>()
        var items: [SessionListItem] = []
        for session in sessions {
            let name = name(of: session)
            guard let group = members[name], group.count > 1 else {
                items.append(.session(session))
                continue
            }
            guard placed.insert(name).inserted else { continue }
            items.append(.group(SessionGroup(name: name, sessions: group, waiting: group.filter(waitingOnYou).count)))
        }
        return items
    }
}

public struct SessionGroup: Equatable, Identifiable, Sendable {
    public static let idPrefix = "group:"
    public var id: String { Self.idPrefix + name }
    public let name: String
    /// In the order of the list, so the first is the most pressing.
    public let sessions: [Session]
    /// How many wait on you.
    public let waiting: Int
    public var state: SessionState { sessions[0].state }
}

public enum SessionListItem: Equatable, Identifiable, Sendable {
    case session(Session)
    case group(SessionGroup)

    public var id: String {
        switch self {
        case .session(let session): session.id
        case .group(let group): group.id
        }
    }
}
