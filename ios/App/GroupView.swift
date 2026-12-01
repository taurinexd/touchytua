import SwiftUI
import TouchyClient
import TouchyProtocol

/// The sessions of one group, with the same cards and swipes as the list.
struct GroupView: View {
    @Environment(ConnectionManager.self) private var connection
    @Environment(\.dismiss) private var dismiss
    @AppStorage("sessionArchive") private var archiveData = Data()
    @AppStorage("sessionGroups") private var groupsData = Data()
    let name: String
    @Binding var path: [String]
    @State private var naming: GroupNaming?

    private var shownSessions: ShownSessions {
        ShownSessions(connection: connection, archive: SessionArchive(data: archiveData), groups: SessionGroups(data: groupsData))
    }

    private var group: SessionGroup? { shownSessions.group(named: name) }

    var body: some View {
        List {
            ForEach(group?.sessions ?? []) { session in
                SessionCardRow(session: session, path: $path)
                    .contextMenu { menu(for: session) }
            }
        }
        .listStyle(.plain)
        .listRowSpacing(10)
        .contentMargins(.top, 6, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .animation(.default, value: group?.sessions)
        .background(Theme.background)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .groupNaming($naming)
        // A group of one is no group: back to the list, where that one is.
        .onChange(of: group == nil) { _, gone in if gone { dismiss() } }
    }

    /// The other cards are no target from here, so the way out is a menu.
    @ViewBuilder private func menu(for session: Session) -> some View {
        let others = shownSessions.items.compactMap { item -> String? in
            if case .group(let group) = item, group.name != name { return group.name }
            return nil
        }
        Menu("Move to…", systemImage: "folder") {
            ForEach(others, id: \.self) { other in
                Button(other) { edit { $0.join(session.id, to: other, at: Date()) } }
            }
            Button("New group…", systemImage: "folder.badge.plus") {
                naming = GroupNaming(title: "New group", confirm: "Create", suggested: "") { new in
                    edit { $0.join(session.id, to: new, at: Date()) }
                }
            }
        }
        if SessionGroups(data: groupsData).isOwn(session) {
            Button("Remove from group", systemImage: "folder.badge.minus") {
                edit { $0.remove(session.id, among: connection.state.sessions) }
            }
        }
    }

    private func edit(_ change: (inout SessionGroups) -> Void) {
        var groups = SessionGroups(data: groupsData)
        change(&groups)
        groupsData = groups.data
    }
}
