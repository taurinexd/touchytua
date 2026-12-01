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

    private var shownSessions: ShownSessions {
        ShownSessions(connection: connection, archive: SessionArchive(data: archiveData), groups: SessionGroups(data: groupsData))
    }

    private var group: SessionGroup? { shownSessions.group(named: name) }

    var body: some View {
        List {
            ForEach(group?.sessions ?? []) { session in
                SessionCardRow(session: session, path: $path)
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
        // A group of one is no group: back to the list, where that one is.
        .onChange(of: group == nil) { _, gone in if gone { dismiss() } }
    }
}
