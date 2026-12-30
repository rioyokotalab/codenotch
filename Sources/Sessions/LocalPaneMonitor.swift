import Foundation

/// The reader's answer, verbatim. `harness local-agent-status --json --watch` on
/// the Local host emits exactly this, one per line, and nothing else.
struct LocalPaneReading: Decodable, Equatable {
    struct Agent: Decodable, Equatable {
        let state: String
    }

    let schema: Int
    let host: String
    let reason: String
    let agents: [String: Agent]
}

/// One pane on Local, and the ring its rows belong on.
enum LocalPaneRole: String, CaseIterable {
    case codex1
    case codex2
    case claude
    case antigravity

    /// The ring this pane's session joins.
    ///
    /// A pane is a login of one account, and a ring is one account's limits, so
    /// the pairing is by account rather than by machine: Local's `codex1` pane
    /// and this Mac's `codex-1` ring are the same ChatGPT account seen from two
    /// hosts. `codex-1` is discoverable only because `~/.codex-1` links to
    /// `~/.codex1` — see Har-556 — so the mapping is overridable without a
    /// rebuild for the day that naming changes.
    var providerID: String {
        let override = UserDefaults.standard.string(
            forKey: "localPaneProviderFor.\(rawValue)"
        )
        if let override, !override.isEmpty { return override }
        switch self {
        case .codex1: return "codex-1"
        case .codex2: return "codex-2"
        case .claude: return "claude"
        // Antigravity's ring has always been keyed `gemini`; see
        // `AntigravityProfile.defaultID`.
        case .antigravity: return AntigravityProfile.defaultID
        }
    }

    /// Named for the pane, not the tool: the point of the row is that this work
    /// is happening somewhere other than here.
    var label: String {
        switch self {
        case .codex1: return "Codex1 on Local"
        case .codex2: return "Codex2 on Local"
        case .claude: return "Claude on Local"
        case .antigravity: return "Antigravity on Local"
        }
    }
}

/// What Local's four agent panes are doing, shown on the rings of the accounts
/// they belong to.
///
/// Those panes run on the Linux host behind the `local` SSH alias, not on this
/// Mac, so none of the file-watching monitors can see them. The reader on that
/// host answers with one of four words per pane — `active`, `waiting`, `idle`,
/// `disconnected`, `error` — and a `reason`. Pane text, prompts, task names and
/// transcripts never cross, and this adds no traffic beyond that one call.
///
/// Rows arrive as *supplemental* sessions rather than through
/// `AgentActivityMonitor`, because one of those belongs to exactly one provider
/// and these four rows belong to four.
///
/// `disconnected` and `error` are reported as `waiting` carrying their reason.
/// Both describe the transport rather than the conversation, and
/// `AgentSession.State` has no case for "I cannot reach the host"; adding one
/// would reach into every switch in the display code for no gain, because
/// `waiting` already means the one thing that matters here — this needs you.
@MainActor
final class LocalPaneMonitor {
    /// Set false with
    /// `defaults write com.vinz.codenotch localPaneMonitorEnabled -bool false`
    /// on a Mac that has no business reaching Local.
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "localPaneMonitorEnabled") as? Bool ?? true
    }

    /// Local sends a line at least every 30 seconds, so this much silence means
    /// that the link is dead although `ssh` has not noticed yet.
    private static let silenceLimit: TimeInterval = 90
    private static let retryDelay: TimeInterval = 15

    private let onActivity: (String, [AgentSession]) -> Void
    private var watchdog: Timer?
    private var feed: Process?
    /// Counts connections, so that a late callback of an ended one is ignored.
    private var generation = 0
    private var buffer = Data()
    private var connected = Date.distantPast
    private var lastLine = Date.distantPast
    /// When each pane entered the state it is in. Kept so a row's age is the age
    /// of the *state*, not the age of the last line.
    private var entered: [LocalPaneRole: (state: AgentSession.State, since: Date)] = [:]
    /// Last summary written to the log, so a steady state is not repeated at
    /// `notice` level with every line.
    private var lastSummary = ""

    init(onActivity: @escaping (String, [AgentSession]) -> Void) {
        self.onActivity = onActivity
    }

    func start() {
        guard Self.isEnabled, watchdog == nil else {
            Log.sessions.notice("local panes: not started (enabled=\(Self.isEnabled, privacy: .public))")
            return
        }
        Log.sessions.notice("local panes: following Local over one connection")
        // Built rather than scheduled, then added in `.common`: a scheduled
        // timer lands in `.default` only, and this has to keep firing while the
        // tooltip that shows these very rows is holding a tracking run loop.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.endASilentFeed() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
        connect()
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        generation += 1
        feed?.terminate()
        feed = nil
        for role in LocalPaneRole.allCases { onActivity(role.providerID, []) }
        entered.removeAll()
    }

    // MARK: - The feed

    /// One connection that stays open and brings a line for each change. It
    /// replaces a login every five seconds.
    private func connect() {
        guard watchdog != nil, feed == nil else { return }
        generation += 1
        let current = generation
        let output = Pipe()
        let process = Self.feedProcess(output: output)
        // An empty read is the end of the file, and the handler would otherwise
        // be called for it forever.
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.received(data, from: current) }
            }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.ended(current) }
            }
        }
        buffer.removeAll()
        connected = Date()
        lastLine = connected
        feed = process
        do { try process.run() } catch { ended(current) }
    }

    private func received(_ data: Data, from connection: Int) {
        guard connection == generation else { return }
        buffer.append(data)
        guard buffer.count <= 64 * 1024 else { feed?.terminate(); return }
        for line in Self.lines(takenFrom: &buffer) {
            lastLine = Date()
            // A line that is not the contract is an error, never a nil reading:
            // nil says that Local could not be reached, and it was.
            apply((try? JSONDecoder().decode(LocalPaneReading.self, from: line))
                ?? LocalPaneReading(schema: 0, host: "", reason: "", agents: [:]))
        }
    }

    /// Local ends the feed after an hour, so that a newer reader takes over.
    /// After a connection that worked, the next one starts at once and the rows
    /// keep their state. Otherwise Local is unreachable: say so and wait.
    private func ended(_ connection: Int) {
        guard connection == generation, feed != nil else { return }
        feed = nil
        if lastLine > connected, Date().timeIntervalSince(connected) > 60 {
            connect()
            return
        }
        apply(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay) { [weak self] in
            MainActor.assumeIsolated { self?.connect() }
        }
    }

    private func endASilentFeed() {
        guard let feed, feed.isRunning,
              Date().timeIntervalSince(lastLine) > Self.silenceLimit else { return }
        feed.terminate()
    }

    /// Takes the complete lines out of the buffer and leaves an unfinished one.
    nonisolated static func lines(takenFrom buffer: inout Data) -> [Data] {
        var lines: [Data] = []
        while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            lines.append(Data(buffer[buffer.startIndex..<end]))
            buffer = Data(buffer[buffer.index(after: end)...])
        }
        return lines
    }

    private func apply(_ reading: LocalPaneReading?) {
        let resolved = Self.states(from: reading)
        let summary = Self.summary(resolved)
        if summary != lastSummary {
            lastSummary = summary
            Log.sessions.notice("local panes: \(summary, privacy: .public)")
        } else {
            Log.sessions.debug("local panes: \(summary, privacy: .public)")
        }
        let now = Date()
        for role in LocalPaneRole.allCases {
            guard let outcome = resolved[role] else { continue }
            let since: Date
            if let previous = entered[role], previous.state == outcome.state {
                since = previous.since
            } else {
                since = now
                entered[role] = (outcome.state, now)
            }
            let session = AgentSession(
                id: "local-pane-\(role.rawValue)",
                name: role.label,
                detail: outcome.detail,
                state: outcome.state,
                waitingFor: outcome.waitingFor,
                since: since
            )
            onActivity(role.providerID, [session])
        }
    }

    // MARK: - Mapping

    /// Isolation note: the mapping below is `nonisolated` on purpose. It reads
    /// no instance state, and forcing a caller onto the main actor to check a
    /// lookup table would only make the tests test the hop.
    struct Outcome: Equatable {
        let state: AgentSession.State
        let detail: String
        let waitingFor: String?
    }

    /// The whole mapping, free of SSH and of the clock, so it can be tested.
    ///
    /// A nil reading is this Mac's own failure to reach Local, which the retired
    /// indicator also reported as `disconnected` for every pane. A reading whose
    /// schema, host or role set is not the one expected is an `error`: answering
    /// from a payload that is not the contract would be worse than saying so.
    nonisolated static func states(from reading: LocalPaneReading?)
        -> [LocalPaneRole: Outcome] {
        guard let reading else {
            return outcomes(word: "disconnected", reason: "local unreachable")
        }
        guard reading.schema == 1, reading.host == "local",
              LocalPaneRole.allCases.allSatisfy({ reading.agents[$0.rawValue] != nil })
        else {
            return outcomes(word: "error", reason: "unexpected reader payload")
        }
        var resolved: [LocalPaneRole: Outcome] = [:]
        for role in LocalPaneRole.allCases {
            resolved[role] = outcome(
                word: reading.agents[role.rawValue]!.state,
                reason: reading.reason
            )
        }
        return resolved
    }

    nonisolated private static func outcomes(word: String, reason: String)
        -> [LocalPaneRole: Outcome] {
        let shared = outcome(word: word, reason: reason)
        return Dictionary(uniqueKeysWithValues: LocalPaneRole.allCases.map { ($0, shared) })
    }

    nonisolated private static func outcome(word: String, reason: String) -> Outcome {
        switch word {
        case "active":
            return Outcome(state: .busy, detail: "Local", waitingFor: nil)
        case "idle":
            return Outcome(state: .idle, detail: "Local", waitingFor: nil)
        case "disconnected":
            return Outcome(state: .waiting, detail: "Local",
                           waitingFor: "Pane missing — \(reason)")
        case "waiting":
            // The Codex client is paused at its own `Action Required` gate. That
            // is the pane's real state, not a fault in reading it.
            return Outcome(state: .waiting, detail: "Local",
                           waitingFor: "Action required")
        default:
            // Every other word, the reader's `error` included: an unknown state
            // is not an idle one, and saying "idle" about a pane nobody has
            // looked at is the one answer that could cost work.
            return Outcome(state: .waiting, detail: "Local",
                           waitingFor: "Pane in error — \(reason)")
        }
    }

    nonisolated private static func summary(_ resolved: [LocalPaneRole: Outcome]) -> String {
        LocalPaneRole.allCases.compactMap { role in
            resolved[role].map { "\(role.rawValue)=\($0.state)" }
        }.joined(separator: " ")
    }

    // MARK: - Transport

    /// One `ssh` call, batch mode, no forwarding, no reused control socket, and
    /// the owner's own Ed25519 identity with its passphrase taken from the login
    /// keychain so this does not need an interactive terminal's forwarded agent.
    /// Lifted from the indicator this replaces, whose configuration was already
    /// accepted. The keepalive ends a link that a sleep or a new network broke.
    nonisolated private static func feedProcess(output: Pipe) -> Process {
        let identity = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh/id_ed25519").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "ConnectTimeout=3",
            "-o", "ConnectionAttempts=1",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "LogLevel=ERROR",
            "-o", "UseKeychain=yes",
            "-o", "IdentitiesOnly=yes",
            "-i", identity,
            "local", "harness", "local-agent-status", "--json", "--watch",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        return process
    }
}
