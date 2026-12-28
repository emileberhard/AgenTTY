import Foundation

extension TerminalBridge {
    static func parseTmuxWindowStates(from output: String) -> [TmuxWindowState] {
        output
            .split(whereSeparator: \.isNewline)
            .compactMap { line in
                let columns = line.split(separator: "\t", maxSplits: 10, omittingEmptySubsequences: false)
                guard columns.count == 11,
                      let windowID = TmuxWindowIDParsing.parse(columns[0]),
                      let windowIndex = Int(columns[1]) else { return nil }
                return TmuxWindowState(
                    id: windowID,
                    index: windowIndex,
                    activePaneID: Int(columns[2].dropFirst()),
                    lineCount: max(0, Int(columns[3]) ?? 0),
                    workingDirectoryPath: columns[10].trimmingCharacters(in: .whitespacesAndNewlines),
                    alternateScreenActive: columns[4] == "1",
                    sessionCreated: Int64(columns[5]),
                    agentTitleProvider: nonEmptyString(columns[6]),
                    agentTitleSessionID: nonEmptyString(columns[7]),
                    agentCompletedTurnCount: Int(columns[8]),
                    agentTitleRevision: Int(columns[9])
                )
            }
            // Keep indicator/swipe order as oldest -> newest creation order, independent of tmux index gaps/reuse.
            .sorted { ($0.id, $0.index) < ($1.id, $1.index) }
    }

    private static func nonEmptyString(_ rawValue: Substring) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func gitBranchCommand(forWorkingDirectoryPath path: String) -> String {
        let git = "git -C \(SSHClientSession.shellSingleQuoted(path))"
        return "\(git) symbolic-ref --quiet --short HEAD 2>/dev/null || \(git) rev-parse --short HEAD 2>/dev/null || true"
    }

    static func shellTitleLineMilestone(for lineCount: Int) -> Int {
        switch lineCount {
        case ..<25: 0
        case ..<50: 25
        case ..<100: 50
        case ...500: lineCount / 100 * 100
        case ..<1_000: 500 + (lineCount - 500) / 200 * 200
        default: 900 + (lineCount - 1_000) / 400 * 400
        }
    }

    static func shellTitleTurnMilestone(for completedTurnCount: Int) -> Int {
        switch max(completedTurnCount, 0) {
        case 0:
            0
        case 1...5:
            completedTurnCount
        case 6..<10:
            5
        case let count:
            (count / 10) * 10
        }
    }

    static func shouldScheduleShellTitleGeneration(
        currentMilestone: Int,
        lastGeneratedMilestone: Int,
        retryAfter: Date?,
        now: Date
    ) -> Bool {
        currentMilestone > lastGeneratedMilestone
            && retryAfter.map { $0 <= now } != false
    }

    static func shellTitleRetryDelay(consecutiveFailureCount: Int) -> TimeInterval {
        let exponent = min(max(consecutiveFailureCount - 1, 0), 4)
        return min(30 * pow(2, Double(exponent)), 5 * 60)
    }

    static func isShellTitleGenerationResultCurrent(
        requestIdentity: ShellTitleIdentity,
        requestRevision: Int,
        requestConnectionGeneration: Int,
        currentIdentity: ShellTitleIdentity?,
        currentRevision: Int?,
        currentConnectionGeneration: Int
    ) -> Bool {
        requestIdentity == currentIdentity
            && requestRevision == currentRevision
            && requestConnectionGeneration == currentConnectionGeneration
    }

    static func tmuxSelectWindowCommand(windowID: Int) -> String {
        "\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) select-window -t @\(windowID)"
    }

    static func tmuxCreateWindowAndSelectCommand(reuseRightmostWorkingDirectory: Bool) -> String {
        """
set -e
SESSION_NAME='\(AgenTTYConnection.tmuxSessionName)'
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) has-session -t "$SESSION_NAME" >/dev/null 2>&1
\(tmuxCreateWindowCommandScript(reuseRightmostWorkingDirectory: reuseRightmostWorkingDirectory))
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) select-window -t "$new_window_id"
\(tmuxListWindowsCommand)
"""
    }

    static func tmuxCreateWindowAndRunCommand(
        _ command: String,
        reuseRightmostWorkingDirectory: Bool
    ) -> String {
        let encodedCommand = Data(command.utf8).base64EncodedString()
        return """
set -e
SESSION_NAME='\(AgenTTYConnection.tmuxSessionName)'
MAX_SHELL_COUNT=\(maxTmuxShellCount)
COMMAND_BASE64=\(SSHClientSession.shellSingleQuoted(encodedCommand))

\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) has-session -t "$SESSION_NAME" >/dev/null 2>&1
window_count="$(\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) list-windows -t "$SESSION_NAME" -F '#{window_id}' | awk 'NF { count += 1 } END { print count + 0 }')"
if [ "$window_count" -ge "$MAX_SHELL_COUNT" ]; then
  printf 'AgenTTY already has the maximum number of shells (%s).\n' "$MAX_SHELL_COUNT" >&2
  exit 1
fi

\(tmuxCreateWindowCommandScript(reuseRightmostWorkingDirectory: reuseRightmostWorkingDirectory))
printf %s "$COMMAND_BASE64" | { base64 --decode 2>/dev/null || base64 -d 2>/dev/null || base64 -D; } | \(AgenTTYHostRuntime.tmuxWrapperShellLiteral) load-buffer -
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) paste-buffer -p -d -t "$new_window_id"
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) send-keys -t "$new_window_id" Enter
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) select-window -t "$new_window_id"
\(tmuxListWindowsCommand)
"""
    }

    private static func tmuxCreateWindowCommandScript(reuseRightmostWorkingDirectory: Bool) -> String {
        let defaultCreateCommand = """
new_window_id="$(\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) new-window -d -P -F '#{window_id}' -t "$SESSION_NAME")"
"""
        guard reuseRightmostWorkingDirectory else {
            return defaultCreateCommand
        }

        return """
rightmost_working_directory="$(\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) list-windows -t "$SESSION_NAME" -F '#{window_id}	#{window_index}	#{pane_current_path}' | sort -t '	' -k1.2n | awk -F '	' 'NF { path = $3 } END { print path }')"
new_window_id=""
if [ -n "$rightmost_working_directory" ]; then
  new_window_id="$(\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) new-window -d -P -F '#{window_id}' -t "$SESSION_NAME" -c "$rightmost_working_directory" 2>/dev/null || true)"
fi
if [ -z "$new_window_id" ]; then
\(defaultCreateCommand)
fi
"""
    }

    static func tmuxShellSwipeCommand(
        direction: TerminalShellSwipeDirection,
        reuseRightmostWorkingDirectory: Bool
    ) -> String {
        let directionValue = direction == .forward ? "forward" : "backward"
        return """
set -e
SESSION_NAME='\(AgenTTYConnection.tmuxSessionName)'
DIRECTION='\(directionValue)'
MAX_SHELL_COUNT=\(maxTmuxShellCount)

\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) has-session -t "$SESSION_NAME" >/dev/null 2>&1
window_list="$(\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) list-windows -t "$SESSION_NAME" -F '#{window_id}:#{window_index}:#{window_active}' | sort -t ':' -k1.2n)"

resolve_target_window_id() {
  printf '%s\\n' "$window_list" | awk -F: -v direction="$DIRECTION" '
    {
      ids[NR] = $1
      total = NR
      if ($3 == 1) {
        active = NR
      }
    }
    END {
      if (total == 0) exit
      if (active == 0) active = total
      if (direction == "forward") {
        if (active < total) print ids[active + 1]
      } else {
        if (active > 1) print ids[active - 1]
      }
    }'
}

window_count="$(printf '%s\\n' "$window_list" | awk 'NF { count += 1 } END { print count + 0 }')"
target_window_id="$(resolve_target_window_id)"

if [ -n "$target_window_id" ]; then
  \(AgenTTYHostRuntime.tmuxWrapperShellLiteral) select-window -t "$target_window_id"
elif [ "$DIRECTION" = "forward" ] && [ "$window_count" -lt "$MAX_SHELL_COUNT" ]; then
\(tmuxCreateWindowCommandScript(reuseRightmostWorkingDirectory: reuseRightmostWorkingDirectory))
  \(AgenTTYHostRuntime.tmuxWrapperShellLiteral) select-window -t "$new_window_id"
fi

\(tmuxListWindowsCommand)
"""
    }

    static let tmuxListWindowsCommand = """
\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) list-windows -t \(AgenTTYConnection.tmuxSessionName) -F '#{window_id}\t#{window_index}\t#{?window_active,#{pane_id},}\t#{history_size}\t#{alternate_on}\t#{session_created}\t#{@agentty_title_provider}\t#{@agentty_title_session}\t#{@agentty_title_turn_count}\t#{@agentty_title_revision}\t#{pane_current_path}'
"""

    static func tmuxCapturePaneTailCommand(windowID: Int) -> String {
        "\(AgenTTYHostRuntime.tmuxWrapperShellLiteral) capture-pane -p -J -t @\(windowID) -S -5000"
    }

    static func shellTitleHostStateCommand(sessionCreated: Int64, windowID: Int) -> String {
        "cat \"$HOME/.agentty/state/shell-title/\(sessionCreated)/window-\(windowID).json\""
    }

    @concurrent nonisolated static func shellTitleContext(
        fromHostStateJSON output: String
    ) async -> String? {
        guard let data = output.data(using: .utf8),
              let hostState = try? JSONDecoder().decode(ShellTitleHostState.self, from: data),
              hostState.schemaVersion == 1,
              !hostState.recentTurns.isEmpty else {
            return nil
        }

        let turns = hostState.recentTurns.suffix(5).enumerated().map { index, turn in
            """
            Turn \(index + 1)
            User: \(turn.prompt)
            Assistant: \(turn.assistantMessage)
            """
        }
        return """
        Agent: \(hostState.provider)
        Completed turns: \(hostState.completedTurnCount)

        \(turns.joined(separator: "\n\n"))
        """
    }

    static func sanitizeShellTitle(_ title: String, maxCharacters: Int) -> String {
        let singleSpaced = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(singleSpaced.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`")).prefix(maxCharacters))
    }

    static func logErrorSummary(_ error: any Error, maxCharacters: Int = 220) -> String {
        let singleLine = String(describing: error).replacingOccurrences(of: "\n", with: " ")
        if singleLine.count <= maxCharacters {
            return singleLine
        }
        return String(singleLine.prefix(maxCharacters)) + "…"
    }

    struct ShellStateSignature: Equatable {
        let windowIds: [Int]
        let activePosition: Int
        let activePaneID: Int?
    }

    struct ActiveShellContextSignature: Equatable {
        let windowID: Int
        let workingDirectoryPath: String
        let branchName: String?
    }

    struct TmuxWindowState {
        let id: Int
        let index: Int
        let activePaneID: Int?
        var isActive: Bool { activePaneID != nil }
        let lineCount: Int
        let workingDirectoryPath: String
        let alternateScreenActive: Bool
        let sessionCreated: Int64?
        let agentTitleProvider: String?
        let agentTitleSessionID: String?
        let agentCompletedTurnCount: Int?
        let agentTitleRevision: Int?

        var hasAnyAgentTitleMetadata: Bool {
            agentTitleProvider != nil
                || agentTitleSessionID != nil
                || agentCompletedTurnCount != nil
                || agentTitleRevision != nil
        }
    }

    struct ShellTitleIdentity: Codable, Hashable, Sendable {
        static let plainShellProvider = "shell"

        let hostID: UUID
        let sessionCreated: Int64
        let windowID: Int
        let provider: String
        let providerSessionID: String
    }

    struct ShellTitleObservation: Sendable {
        let identity: ShellTitleIdentity
        let sourceRevision: Int
    }

    struct ShellTitleState: Codable, Sendable {
        var latestProgress: Int
        var lastGeneratedMilestone: Int
        var title: String
        var consecutiveFailureCount: Int
        var retryAfter: Date?
        var updatedAt: Date
    }

    struct ShellTitleGenerationRequest: Sendable {
        let identity: ShellTitleIdentity
        let milestone: Int
        let sourceRevision: Int
        let connectionGeneration: Int
        let currentTitle: String
    }

    struct PersistedShellTitleState: Codable, Sendable {
        let identity: ShellTitleIdentity
        let state: ShellTitleState
    }

    nonisolated struct ShellTitleHostState: Decodable, Sendable {
        let schemaVersion: Int
        let provider: String
        let completedTurnCount: Int
        let recentTurns: [ShellTitleHostTurn]

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case provider
            case completedTurnCount = "completed_turn_count"
            case recentTurns = "recent_turns"
        }
    }

    nonisolated struct ShellTitleHostTurn: Decodable, Sendable {
        let prompt: String
        let assistantMessage: String

        enum CodingKeys: String, CodingKey {
            case prompt
            case assistantMessage = "assistant_message"
        }
    }

    enum ShellTitlePersistence {
        static let storageKey = "agentty.shell_title_state.v2"
        static let obsoleteStorageKey = "agentty.shell_title_state.v1"
        static let maximumPersistedStateCount = 100

        static func loadStates() -> [ShellTitleIdentity: ShellTitleState] {
            UserDefaults.standard.removeObject(forKey: obsoleteStorageKey)
            guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [:] }
            do {
                let persistedStates = try JSONDecoder().decode([PersistedShellTitleState].self, from: data)
                return persistedStates.reduce(into: [:]) { partialResult, entry in
                    partialResult[entry.identity] = entry.state
                }
            } catch {
                EsmaLog.terminal.error(
                    "failed to decode persisted shell title state error=\(String(describing: error), privacy: .public)"
                )
                return [:]
            }
        }

        static func saveStates(_ states: [ShellTitleIdentity: ShellTitleState]) {
            let persistedStates = states
                .map { PersistedShellTitleState(identity: $0.key, state: $0.value) }
                .sorted(by: { $0.state.updatedAt > $1.state.updatedAt })
                .prefix(maximumPersistedStateCount)
            do {
                let data = try JSONEncoder().encode(Array(persistedStates))
                UserDefaults.standard.set(data, forKey: storageKey)
            } catch {
                EsmaLog.terminal.error(
                    "failed to persist shell title state error=\(String(describing: error), privacy: .public)"
                )
            }
        }
    }
}
