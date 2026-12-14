import Foundation

/// The daemon's brain: folds hook events into session state, holds
/// permission/question requests open, and applies the phone's decisions.
/// Transport-free so it can be tested directly.
public actor Hub {
    public enum Change: Sendable {
        case session(Session)
        case sessionRemoved(id: String)
        case pending(PendingRequests.Event)
        case usage(Usage)
    }

    public private(set) var sessions: [String: Session] = [:]
    /// Inbox credentials by session id. Kept apart from `sessions` so that
    /// nothing sent to the phone can contain them.
    public private(set) var inbox: [String: InboxCredentials] = [:]
    public private(set) var usage: Usage?
    /// Latest cumulative cost per session, summed into `usage.totalCostUSD`.
    private var costBySession: [String: Double] = [:]
    /// Where each session's transcript is. Like the inbox credentials, it
    /// never goes to the phone.
    private var transcripts: [String: String] = [:]
    /// Claude's task list per session, as far as its calls were seen.
    private var boards: [String: TaskBoard] = [:]
    /// When each session's running token count was last read, by the
    /// clock of its hook events.
    private var countedAt: [String: Double] = [:]
    /// How long a running token count stays as it is: the transcript is
    /// not read at every tool call.
    static let countEvery: Double = 5
    /// Each session's running count, read on from where it stopped.
    private var counters: [String: RoundTokenCounter] = [:]
    /// Whether a phone is connected. Without one nobody sees the counts, so
    /// the transcripts are not read at all.
    private var phoneWatching = true
    /// A mode chosen on the phone, on its way into a session.
    private struct ModeChange {
        let mode: String
        /// When a tool call was last made to ask for permission.
        var askedAt: Double?
        /// When the mode went out with an approval.
        var sentAt: Double?
    }

    private var modeChanges: [String: ModeChange] = [:]
    /// The modes of the Shift+Tab cycle, in the terminal's order. Bypass
    /// is among them for every session: Claude Code takes it only where
    /// the session was started with it within reach, and a mode it does
    /// not take is given up.
    public static let modes = ["default", "acceptEdits", "plan", "bypassPermissions", "auto"]
    /// The modes in which a session never asks for permission, not even
    /// when a hook tells it to: no request, so nothing for a new mode to
    /// travel with. There the mode changes only at the Mac.
    public static let modesThatNeverAsk: Set<String> = ["bypassPermissions", "dontAsk"]
    /// How long after an approval the old mode may still be reported.
    static let modeGrace: Double = 3
    private let clock: @Sendable () -> Date
    public let pending: PendingRequests
    private let onChange: @Sendable (Change) -> Void
    private let persist: (@Sendable ([StoredSession]) -> Void)?
    /// When to read the transcript again after a round ends: its last
    /// message can be written after the Stop hook has run.
    private let secondLooks: [Duration]
    private let pause: @Sendable (Duration) async -> Void
    /// Reads a session's task list from where Claude Code keeps it.
    private let tasks: (@Sendable (String) -> [SessionTask])?
    /// Sessions on the older todo list: theirs arrives whole in the tool
    /// call, and no file holds it.
    private var onTodos: Set<String> = []
    /// The events after which the task files may have changed without a
    /// task tool saying so here: a resumed session, a list cleared by hand.
    static let taskListReadAt: Set<String> = ["SessionStart", "UserPromptSubmit", "Stop", "StopFailure"]

    /// `persist` receives the whole registry, credentials included, each
    /// time something worth keeping across a restart changes.
    public init(
        onChange: @escaping @Sendable (Change) -> Void = { _ in },
        persist: (@Sendable ([StoredSession]) -> Void)? = nil,
        secondLooks: [Duration] = [.seconds(1), .seconds(4)],
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        clock: @escaping @Sendable () -> Date = { Date() },
        tasks: (@Sendable (String) -> [SessionTask])? = nil
    ) {
        self.tasks = tasks
        self.clock = clock
        self.onChange = onChange
        self.persist = persist
        self.secondLooks = secondLooks
        self.pause = pause
        pending = PendingRequests { onChange(.pending($0)) }
    }

    /// Sessions saved by a previous run. Live ones win: an event received
    /// since startup is newer than anything on disk. That event also saved
    /// a registry with nothing but its own session in it: the whole one is
    /// written back.
    public func restore(_ saved: [StoredSession]) {
        for entry in saved {
            let id = entry.session.id
            guard var live = sessions[id] else {
                sessions[id] = entry.session
                // A mode on its way did not survive the restart.
                sessions[id]?.nextMode = nil
                inbox[id] = entry.inbox
                transcripts[id] = entry.transcript
                // The files are newer than what was saved.
                if let tasks { sessions[id]?.tasks = Self.shown(tasks(id)) }
                continue
            }
            // An event beat the restore and made the session from scratch:
            // it still goes by the name, and shows the round, it had.
            if live.title == (live.cwd as NSString).lastPathComponent { live.title = entry.session.title }
            if live.round == nil { live.round = entry.session.round }
            if live != sessions[id] {
                sessions[id] = live
                onChange(.session(live))
            }
        }
        if !saved.isEmpty { save() }
    }

    /// The transcript file of a session, when a hook event has named it.
    public func transcript(of sessionId: String) -> String? {
        transcripts[sessionId]
    }

    private func save() {
        persist?(sessions.values.map {
            StoredSession(session: $0, inbox: inbox[$0.id], transcript: transcripts[$0.id])
        })
    }

    /// Handles one hook envelope and returns the line the hook prints.
    public func handle(_ envelope: HookEnvelope) async -> Data {
        guard let name = envelope.eventName, let sessionId = envelope.sessionId else {
            return PendingRequests.emptyReply
        }
        if name == "touchytua_usage" {
            applyUsage(sessionId, envelope.event["statusline"])
            return PendingRequests.emptyReply
        }
        let settled = PendingPolicy.requestsToClose(after: envelope, open: await pending.openRequests)
        await pending.close(ids: settled, by: .terminal)

        let before = sessions[sessionId]
        let existed = before != nil
        SessionReducer.apply(envelope, to: &sessions)
        if name == "Stop" || name == "StopFailure" { enrichRound(sessionId, envelope) }
        if name == "UserPromptSubmit" || name == "PermissionRequest" { nameSession(sessionId, envelope) }
        follow(sessionId, name, envelope)
        followTasks(sessionId, name, envelope, firstSight: before == nil)
        let forced = await followModeChange(sessionId, name, envelope)
        if let session = sessions[sessionId] {
            // Every event carries the inbox credentials: a daemon restarted
            // mid-session never sees that session's SessionStart again.
            let known = inbox[sessionId], knownTranscript = transcripts[sessionId]
            if let seen = envelope.inbox { inbox[sessionId] = seen }
            if let path = envelope.event["transcript_path"]?.stringValue { transcripts[sessionId] = path }
            // Many events change nothing the phone shows.
            let visible = before.map { !session.looksTheSame(as: $0) } ?? true
            if visible { onChange(.session(session)) }
            let worthKeeping = before.map { !session.isWorthKeepingTheSame(as: $0) } ?? true
            if worthKeeping || inbox[sessionId] != known || transcripts[sessionId] != knownTranscript { save() }
        } else if existed {
            inbox[sessionId] = nil
            transcripts[sessionId] = nil
            boards[sessionId] = nil
            onTodos.remove(sessionId)
            countedAt[sessionId] = nil
            modeChanges[sessionId] = nil
            onChange(.sessionRemoved(id: sessionId))
            save()
        }

        if let forced { return forced }
        guard name == "PermissionRequest" else { return PendingRequests.emptyReply }
        let tool = envelope.event["tool_name"]?.stringValue ?? "unknown"
        let request = PendingRequest(
            id: PendingRequest.makeId(), sessionId: sessionId,
            kind: tool == "AskUserQuestion" ? .question : .permission,
            toolName: tool, toolInput: envelope.event["tool_input"]?.objectValue ?? [:],
            createdAt: Date(timeIntervalSince1970: envelope.capturedAt)
        )
        return await pending.open(request)
    }

    /// Keeps the running round's line about what the session is doing,
    /// and its token count, up to date with a tool call.
    private func follow(_ id: String, _ name: String, _ envelope: HookEnvelope) {
        guard var round = sessions[id]?.round, round.endedAt == nil,
              let tool = envelope.event["tool_name"]?.stringValue else { return }
        let input = envelope.event["tool_input"]?.objectValue ?? [:]
        switch name {
        case "PreToolUse":
            // The task in progress says more than the tool in use.
            if let line = boards[id]?.current ?? Activity.line(tool: tool, input: input) { round.activity = line }
        case "PostToolUse":
            let task = boards[id]?.current
            boards[id, default: TaskBoard()].note(tool: tool, input: input, response: envelope.event["tool_response"])
            if let now = boards[id]?.current {
                round.activity = now
            } else if task != nil, round.activity == task {
                round.activity = nil
            }
            if let path = envelope.event["transcript_path"]?.stringValue,
               envelope.capturedAt - (countedAt[id] ?? -.infinity) >= Self.countEvery {
                countedAt[id] = envelope.capturedAt
                round.tokens = outputTokens(id, path: path, since: round.startedAt) ?? round.tokens
            }
        default:
            return
        }
        sessions[id]?.round = round
    }

    /// Keeps the session's task list as Claude Code has it. The list is
    /// in files, so it is read again when a task tool has just run, and at
    /// the few moments it may have changed otherwise; never at every event.
    private func followTasks(_ id: String, _ name: String, _ envelope: HookEnvelope, firstSight: Bool) {
        guard sessions[id] != nil else { return }
        let tool = name == "PostToolUse" ? envelope.event["tool_name"]?.stringValue : nil
        if tool == "TodoWrite" {
            onTodos.insert(id)
            sessions[id]?.tasks = Self.shown(TaskList.fromTodos(envelope.event["tool_input"]?.objectValue?["todos"]))
            return
        }
        let changed = tool == "TaskCreate" || tool == "TaskUpdate"
        if changed { onTodos.remove(id) }
        guard let tasks, !onTodos.contains(id), changed || firstSight || Self.taskListReadAt.contains(name) else { return }
        sessions[id]?.tasks = Self.shown(tasks(id))
    }

    /// No list at all rather than an empty one: nothing is shown for it.
    private static func shown(_ tasks: [SessionTask]) -> [SessionTask]? {
        tasks.isEmpty ? nil : tasks
    }

    /// The phone chose a permission mode. Claude Code takes one from a
    /// hook only in the answer to a permission request, so the change
    /// waits for the session's next one. False when it cannot be chosen.
    public enum ModeRefusal: String, Error, Sendable {
        case unknown = "mode_refused"
        /// The session never asks: its mode changes only at the Mac.
        case needsMac = "mode_needs_mac"
    }

    public func setMode(sessionId: String, mode: String) -> Bool {
        chooseMode(sessionId: sessionId, mode: mode) == nil
    }

    /// The same, saying why not.
    public func chooseMode(sessionId: String, mode: String) -> ModeRefusal? {
        // The mode it is in can always be chosen: that takes a choice back.
        guard var session = sessions[sessionId],
              Self.modes.contains(mode) || session.mode == mode else { return .unknown }
        if let current = session.mode, current != mode, Self.modesThatNeverAsk.contains(current) { return .needsMac }
        if session.mode == mode {
            modeChanges[sessionId] = nil
            session.nextMode = nil
        } else {
            modeChanges[sessionId] = ModeChange(mode: mode)
            session.nextMode = mode
        }
        if session != sessions[sessionId] {
            sessions[sessionId] = session
            onChange(.session(session))
        }
        return nil
    }

    /// Carries a mode change forward with one hook event. Returns what the
    /// hook must print when this tool call is the one made to ask for
    /// permission.
    private func followModeChange(_ id: String, _ name: String, _ envelope: HookEnvelope) async -> Data? {
        guard var change = modeChanges[id], let session = sessions[id] else { return nil }
        let at = envelope.capturedAt
        let reported = envelope.event["permission_mode"]?.stringValue
        // Done, or not taken: a mode this Mac does not have is asked for
        // once, and must not make every later tool call ask.
        let refused = change.sentAt.map { reported != nil && at - $0 > Self.modeGrace } ?? false
        // Or the session stopped asking altogether: nothing will carry it.
        let stoppedAsking = session.mode.map(Self.modesThatNeverAsk.contains) ?? false
        if session.mode == change.mode || refused || stoppedAsking {
            modeChanges[id] = nil
            sessions[id]?.nextMode = nil
            return nil
        }
        guard name == "PreToolUse", change.sentAt == nil else { return nil }
        // One request is enough: the calls beside this one are left alone,
        // unless the request it made is gone and the mode still is not in.
        let open = await pending.openRequests.contains { $0.sessionId == id }
        if let asked = change.askedAt, open || at - asked < 1.5 { return nil }
        change.askedAt = at
        modeChanges[id] = change
        return HookReply.askForPermission(reason: "touchytua: the phone asked for \(change.mode) mode")
    }

    /// The mode to send along with an approval, noting that it went.
    private func modeToSend(_ sessionId: String, allow: Bool) -> String? {
        guard var change = modeChanges[sessionId] else { return nil }
        if allow {
            change.sentAt = clock().timeIntervalSince1970
        } else {
            // Denied: the next tool call asks again.
            change.askedAt = nil
        }
        modeChanges[sessionId] = change
        return allow ? change.mode : nil
    }

    /// Drops the sessions whose inbox `isAlive` rejects: those that ended without a
    /// SessionEnd (crash, kill, closed terminal). Their requests close too.
    /// A session without an inbox cannot be probed and is kept.
    public func reap(isAlive: @Sendable (InboxCredentials) -> Bool) async {
        for (id, credentials) in inbox where !isAlive(credentials) {
            sessions[id] = nil
            inbox[id] = nil
            transcripts[id] = nil
            boards[id] = nil
            countedAt[id] = nil
            counters[id] = nil
            await pending.cancelAll(sessionId: id, by: .terminal)
            onChange(.sessionRemoved(id: id))
            save()
        }
    }

    /// The phone approved or denied. False when the request is no longer open.
    public func decide(requestId: String, allow: Bool, message: String?) async -> Bool {
        guard let request = await pending.openRequests.first(where: { $0.id == requestId }) else { return false }
        let reply = HookReply.permission(
            allow: allow, message: message, toolName: request.toolName, toolInput: request.toolInput,
            mode: modeToSend(request.sessionId, allow: allow))
        guard await pending.resolve(id: requestId, reply: reply) else { return false }
        await resume(request.sessionId)
        return true
    }

    /// Once its last request is answered a session is at work again. No
    /// hook says so until the tool it was waiting for has finished, which
    /// for a long command is a long time.
    private func resume(_ id: String) async {
        guard sessions[id]?.state == .waiting,
              await !pending.openRequests.contains(where: { $0.sessionId == id }),
              var session = sessions[id], session.state == .waiting else { return }
        session.state = .working
        sessions[id] = session
        onChange(.session(session))
        save()
    }

    /// The phone answered an AskUserQuestion.
    public func answer(requestId: String, answers: [String: String]) async -> Bool {
        guard let request = await pending.openRequests.first(where: { $0.id == requestId }),
              request.kind == .question else { return false }
        let reply = HookReply.question(
            toolInput: request.toolInput, answers: answers, mode: modeToSend(request.sessionId, allow: true))
        guard await pending.resolve(id: requestId, reply: reply) else { return false }
        await resume(request.sessionId)
        return true
    }

    /// Statusline input forwarded by `touchytua-statusline`: per-session cost
    /// is cumulative, so keep the latest per session and sum; rate limits are
    /// account-wide, so the newest reading wins, window by window.
    private func applyUsage(_ sessionId: String, _ statusline: JSONValue?) {
        guard let statusline, let data = try? JSONEncoder().encode(statusline),
              let reading = StatusLineChain.usage(fromStatusLineInput: data) else { return }
        if let cost = reading.totalCostUSD { costBySession[sessionId] = cost }
        var next = usage ?? Usage()
        next.totalCostUSD = costBySession.isEmpty ? nil : costBySession.values.reduce(0, +)
        if let five = reading.fiveHourPct { next.fiveHourPct = five }
        if let seven = reading.sevenDayPct { next.sevenDayPct = seven }
        usage = next
        onChange(.usage(next))
    }

    private func enrichRound(_ id: String, _ envelope: HookEnvelope) {
        guard var session = sessions[id],
              let path = envelope.event["transcript_path"]?.stringValue else { return }
        if let start = session.round?.startedAt {
            if phoneWatching {
                session.round?.tokens = outputTokens(id, path: path, since: start)
                lookAgain(id, path: path, roundStartedAt: start)
            }
        }
        if phoneWatching {
            let peek = TranscriptPeek.read(path: path)
            if let title = peek.sessionName ?? peek.aiTitle ?? peek.firstUserPrompt, !title.isEmpty {
                session.title = title
            }
        }
        sessions[id] = session
    }

    /// Calls a session by the name it was given, or by Claude's title for
    /// it, as soon as the transcript has one: before the first round ends
    /// the only other name is the prompt, and sessions waiting for an
    /// approval must be told apart.
    private func nameSession(_ id: String, _ envelope: HookEnvelope) {
        guard phoneWatching, let path = envelope.event["transcript_path"]?.stringValue else { return }
        let peek = TranscriptPeek.read(path: path)
        if let title = peek.sessionName ?? peek.aiTitle, !title.isEmpty { sessions[id]?.title = title }
    }

    public func setPhoneWatching(_ watching: Bool) {
        phoneWatching = watching
        // Counts start over when a phone comes back: nothing was read meanwhile.
        if !watching { counters = [:] }
    }

    /// Nil without a phone: nobody to show it to.
    private func outputTokens(_ id: String, path: String, since: Date) -> Int? {
        guard phoneWatching else { return nil }
        return counters[id, default: RoundTokenCounter()].count(transcriptPath: path, since: since)
    }

    private func lookAgain(_ id: String, path: String, roundStartedAt start: Date) {
        let (delays, pause) = (secondLooks, pause)
        Task { [weak self] in
            for delay in delays {
                await pause(delay)
                guard await self?.recount(id, path: path, roundStartedAt: start) == true else { return }
            }
        }
    }

    /// False once the round is no longer the session's latest finished one.
    private func recount(_ id: String, path: String, roundStartedAt start: Date) -> Bool {
        guard var session = sessions[id], session.round?.startedAt == start, session.round?.endedAt != nil else {
            return false
        }
        if let tokens = outputTokens(id, path: path, since: start), tokens != session.round?.tokens {
            session.round?.tokens = tokens
            sessions[id] = session
            onChange(.session(session))
            save()
        }
        return true
    }
}
