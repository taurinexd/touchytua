import SwiftUI
import TouchyClient
import TouchyProtocol

struct SessionListView: View {
    @Environment(ConnectionManager.self) private var connection
    @Binding var path: [String]
    @State private var showingSettings = false
    @State private var showingNew = false
    @State private var naming: GroupNaming?
    @State private var cardFrames: [String: CGRect] = [:]
    /// The card carried by the finger, if any.
    @State private var lift: CardLift?
    /// When the last carried card was let go: the release is no tap.
    @State private var letGoAt = Date.distantPast
    /// Where the list is on the screen, to draw the carried card over it.
    @State private var listFrame = CGRect.zero
    /// The sessions put away from this list, kept on this phone.
    @AppStorage("sessionArchive") private var archiveData = Data()
    /// The groups made by hand, kept on this phone.
    @AppStorage("sessionGroups") private var groupsData = Data()

    private var shownSessions: ShownSessions {
        ShownSessions(connection: connection, archive: SessionArchive(data: archiveData), groups: SessionGroups(data: groupsData))
    }

    private var shown: [Session] { shownSessions.sessions }

    private var archived: Int { shownSessions.archived }

    var body: some View {
        VStack(spacing: 0) {
            if connection.macs.count > 1, let name = connection.macName { whichMac(name) }
            ConnectionBanner()
            if shown.isEmpty {
                empty
            } else {
                list
            }
        }
        .background(Theme.background)
        // In the system's own bar, as the session's screen is: a bar hidden
        // here and shown there makes that screen settle a moment after it
        // has slid in, and held sideways nothing kept this one off the edge.
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.background, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { heading }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingNew = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.green)
                }
                .disabled(!connected)
                .accessibilityLabel("New session")
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityLabel("Settings")
            }
        }
        .sheet(isPresented: $showingSettings) { SettingsView() }
        .sheet(isPresented: $showingNew) { NewSessionView { path.append($0) } }
    }

    /// What the bar says on the left: the usage of the account, or the
    /// app's name until the Mac has said it.
    private var heading: some View {
        HStack(spacing: 14) {
            if let usage = connection.state.usage, usage != Usage() {
                if let cost = usage.totalCostUSD {
                    figure("API", Format.cost(cost), Theme.red)
                }
                if let fiveHour = usage.fiveHourPct {
                    figure("5h", Format.percent(fiveHour), limitColor(fiveHour))
                }
                if let sevenDay = usage.sevenDayPct {
                    figure("7d", Format.percent(sevenDay), limitColor(sevenDay))
                }
            } else {
                Text("touchytua")
                    .font(Theme.display(17, .bold))
                    .foregroundStyle(Theme.text)
            }
        }
        .fixedSize()
    }

    /// With more than one Mac paired, whose sessions these are, and the way
    /// to another: the same menu the settings use for a choice among a few.
    private func whichMac(_ name: String) -> some View {
        HStack {
            Menu {
                Picker("Mac", selection: Binding(
                    get: { connection.macInUse },
                    set: { mac in if let mac { connection.use(mac) } })
                ) {
                    ForEach(connection.macs) { Text($0.name).tag(Optional($0.id)) }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(name.uppercased())
                        .font(Theme.display(12, .bold))
                        .tracking(0.8)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(Theme.textTertiary)
                .padding(.horizontal, 18)
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Mac: \(name)")
            .accessibilityHint("Shows the paired Macs")
            Spacer()
        }
    }

    private var connected: Bool {
        if case .connected = connection.status { return true }
        return false
    }

    private func figure(_ name: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Text(name).foregroundStyle(Theme.text)
            Text(value).foregroundStyle(color)
        }
        .font(Theme.display(15, .medium))
        .monospacedDigit()
    }

    /// How close a rate-limit window is to full.
    private func limitColor(_ percent: Double) -> Color {
        percent >= 90 ? Theme.red : percent >= 75 ? Theme.yellow : Theme.green
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("No sessions")
                .font(Theme.display(20, .bold))
                .foregroundStyle(Theme.text)
            Text("Start Claude Code on \(connection.macName ?? "your Mac") and it shows up here.")
                .font(Theme.body(15))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
            if archived > 0 { bringBack }
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }

    /// How many sessions are put away, and the way to have them back.
    private var bringBack: some View {
        Button {
            var archive = SessionArchive(data: archiveData)
            archive.bringAllBack()
            archiveData = archive.data
        } label: {
            Text("\(archived) archived · Show")
                .font(Theme.body(13))
                .foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(DimPressStyle())
        .accessibilityLabel("\(archived) archived sessions")
        .accessibilityHint("Shows them again")
    }

    private var list: some View {
        List {
            ForEach(shownSessions.items) { item in
                switch item {
                case .session(let session):
                    SessionCardRow(session: session, path: $path, opens: opens)
                        .simultaneousGesture(carry(session))
                        .opacity(lift?.id == session.id ? 0.35 : 1)
                        .dropTarget(target == session.id)
                        .cardFrame(session.id, in: $cardFrames)
                        .listCard()
                case .group(let group):
                    Button {
                        if opens() { path.append(group.id) }
                    } label: {
                        GroupRow(group: group)
                    }
                    .buttonStyle(RowPressStyle())
                    .dropTarget(target == group.id)
                    .cardFrame(group.id, in: $cardFrames)
                    .listCard()
                    .contextMenu {
                        Button("Rename", systemImage: "pencil") {
                            naming = GroupNaming(
                                title: "Rename group", confirm: "Rename", suggested: group.name,
                                apply: edit { $0.rename(group, to: $1, at: Date()) })
                        }
                    }
                }
            }
            if archived > 0 {
                bringBack.listCard()
            }
        }
        .listStyle(.plain)
        .listRowSpacing(10)
        .contentMargins(.top, 6, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .animation(.default, value: shownSessions.items)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { listFrame = $0 }
        .scrollDisabled(lift != nil)
        .overlay(alignment: .topLeading) { carried }
        .sensoryFeedback(.impact(weight: .medium), trigger: lift?.id) { _, new in new != nil }
        .sensoryFeedback(.selection, trigger: target) { _, new in new != nil }
        .groupNaming($naming)
    }

    /// The card under the carried one.
    private var target: String? {
        lift.flatMap { CardLift.target(at: $0.location, frames: cardFrames, carrying: $0.id) }
    }

    private func opens() -> Bool { lift == nil && Date().timeIntervalSince(letGoAt) > 0.4 }

    /// The carried card, over the list and under the finger.
    @ViewBuilder private var carried: some View {
        if let lift, let frame = cardFrames[lift.id],
           let session = shown.first(where: { $0.id == lift.id }) {
            SessionRow(session: session)
                .frame(width: frame.width)
                .scaleEffect(1.05)
                .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
                .position(x: lift.location.x - listFrame.minX, y: lift.location.y - listFrame.minY)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    /// Hold a card still to lift it, then carry it onto another.
    private func carry(_ session: Session) -> some Gesture {
        LongPressGesture(minimumDuration: CardLift.hold)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .onChanged { value in
                guard case .second(true, let drag) = value, let frame = cardFrames[session.id] else { return }
                let centre = CGPoint(x: frame.midX, y: frame.midY)
                guard let drag else {
                    if lift == nil { lift = CardLift(id: session.id, location: centre, grip: .zero) }
                    return
                }
                let grip = lift?.grip ?? CGSize(width: centre.x - drag.startLocation.x, height: centre.y - drag.startLocation.y)
                lift = CardLift(id: session.id,
                                location: CGPoint(x: drag.location.x + grip.width, y: drag.location.y + grip.height),
                                grip: grip)
            }
            .onEnded { _ in
                let onto = target
                withAnimation(.easeOut(duration: 0.2)) { lift = nil }
                letGoAt = Date()
                guard let onto else { return }
                for item in shownSessions.items where item.id == onto {
                    switch item {
                    case .session(let other): _ = dropped([session.id], on: other)
                    case .group(let group): _ = dropped([session.id], on: group)
                    }
                }
            }
    }

    private func edit(_ change: @escaping (inout SessionGroups, String) -> Void) -> (String) -> Void {
        { name in
            var groups = SessionGroups(data: groupsData)
            change(&groups, name)
            groupsData = groups.data
        }
    }

    /// A card let go on another: the two make a new group, named first.
    private func dropped(_ ids: [String], on target: Session) -> Bool {
        guard let id = ids.first, id != target.id, shown.contains(where: { $0.id == id }) else { return false }
        let groups = SessionGroups(data: groupsData)
        naming = GroupNaming(title: "New group", confirm: "Create", suggested: groups.name(of: target)) { name in
            var groups = SessionGroups(data: groupsData)
            groups.join(target.id, to: name, at: Date())
            groups.join(id, to: name, at: Date())
            groupsData = groups.data
        }
        return true
    }

    /// A card let go on a group: it joins it.
    private func dropped(_ ids: [String], on group: SessionGroup) -> Bool {
        guard let id = ids.first, shown.contains(where: { $0.id == id }),
              !group.sessions.contains(where: { $0.id == id }) else { return false }
        var groups = SessionGroups(data: groupsData)
        groups.join(id, to: group.name, at: Date())
        groupsData = groups.data
        return true
    }
}

struct SessionRow: View {
    let session: Session

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(color: session.state.color)
            Text(session.state.label)
                .font(Theme.display(12, .bold))
                .tracking(0.8)
                .foregroundStyle(session.state.color)
                .frame(width: 74, alignment: .leading)
            Text(session.headline)
                .font(Theme.display(16, .medium))
                .foregroundStyle(Theme.text)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 54)
        .contentShape(Rectangle())
        .card(glow: session.state == .waiting ? session.state.color : nil)
        .accessibilityElement(children: .combine)
    }
}
