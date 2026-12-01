import SwiftUI
import TouchyClient
import TouchyProtocol

/// What the lists show of the sessions: all but those put away, gathered
/// into groups as kept on this phone.
@MainActor
struct ShownSessions {
    let connection: ConnectionManager
    let archive: SessionArchive
    let groups: SessionGroups

    func waitingOnYou(_ session: Session) -> Bool {
        !connection.state.requests(for: session.id).isEmpty
    }

    var sessions: [Session] {
        connection.state.sessions.filter { !archive.hides($0, waitingOnYou: waitingOnYou($0)) }
    }

    var archived: Int {
        archive.hidden(among: connection.state.sessions, waitingOnYou: waitingOnYou)
    }

    var items: [SessionListItem] { groups.listing(sessions, waitingOnYou: waitingOnYou) }

    func group(named name: String) -> SessionGroup? {
        for case .group(let group) in items where group.name == name { return group }
        return nil
    }
}

/// A session's card in a list, with its swipes: approve or deny when it
/// waits on one permission, archive otherwise.
struct SessionCardRow: View {
    @Environment(ConnectionManager.self) private var connection
    @AppStorage("sessionArchive") private var archiveData = Data()
    let session: Session
    @Binding var path: [String]

    var body: some View {
        Button {
            path.append(session.id)
        } label: {
            SessionRow(session: session)
        }
        .buttonStyle(RowPressStyle())
        .listCard()
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if let request = quickRequest {
                Button {
                    Task { await connection.decide(request.id, allow: true) }
                } label: {
                    Label("Approve", systemImage: "checkmark")
                }
                .labelStyle(.iconOnly)
                .tint(Theme.greenDeep)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if let request = quickRequest {
                Button {
                    Task { await connection.decide(request.id, allow: false) }
                } label: {
                    Label("Deny", systemImage: "xmark")
                }
                .labelStyle(.iconOnly)
                .tint(Theme.redDeep)
            } else if connection.state.requests(for: session.id).isEmpty {
                // Away from the list until it is asked something new.
                Button {
                    var archive = SessionArchive(data: archiveData)
                    archive.put(away: session, at: Date())
                    archiveData = archive.data
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
                .labelStyle(.iconOnly)
                .tint(Theme.archive)
            }
        }
    }

    /// The request a swipe settles: only when the session waits on exactly
    /// one permission, so a swipe can never answer something unseen.
    private var quickRequest: PendingRequest? {
        let requests = connection.state.requests(for: session.id)
        guard session.state == .waiting, requests.count == 1, requests[0].kind == .permission else { return nil }
        return requests[0]
    }
}

/// A group's card: the state of its most pressing session, so nothing that
/// waits on you hides behind it.
struct GroupRow: View {
    let group: SessionGroup

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(color: group.state.color)
            Text(group.state.label)
                .font(Theme.display(12, .bold))
                .tracking(0.8)
                .foregroundStyle(group.state.color)
                .frame(width: 74, alignment: .leading)
            Image(systemName: "folder.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            Text(group.name)
                .font(Theme.display(16, .medium))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer(minLength: 8)
            if group.waiting > 0 {
                Text("\(group.waiting) waiting")
                    .font(Theme.display(13, .medium))
                    .foregroundStyle(SessionState.waiting.color)
            }
            Text("\(group.sessions.count)")
                .font(Theme.display(14, .medium))
                .monospacedDigit()
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
        .card(glow: group.waiting > 0 ? SessionState.waiting.color : nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Group \(group.name), \(group.sessions.count) sessions"
            + (group.waiting > 0 ? ", \(group.waiting) waiting" : ""))
    }
}

extension View {
    /// A card as a row of the session lists. No vertical inset: a swipe
    /// action is as tall as its row, and has to line up with the card.
    func listCard() -> some View {
        listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
