import Foundation

/// When Limitly keeps the Mac from going to sleep — the same thing
/// `caffeinate -i` does, without a child process.
public enum CaffeinateMode: String, Codable, CaseIterable, Sendable {
    case off
    /// Awake while Claude Code or Codex logs keep changing, plus a grace
    /// period so a model thinking for a few minutes does not lose the Mac.
    case whileWorking
    case always

    public var displayName: String {
        switch self {
        case .off: "Off"
        case .whileWorking: "While agents work"
        case .always: "Always"
        }
    }
}

public enum CaffeinatePolicy {
    public static let defaultGrace: TimeInterval = 10 * 60

    public static func shouldStayAwake(
        mode: CaffeinateMode,
        lastWrites: [AgentID: Date],
        now: Date,
        grace: TimeInterval = defaultGrace
    ) -> Bool {
        switch mode {
        case .off: return false
        case .always: return true
        case .whileWorking:
            guard let latest = lastWrites.values.max() else { return false }
            return now.timeIntervalSince(latest) < grace
        }
    }

    /// When a `.whileWorking` hold should next be re-checked, so it is let go
    /// on time without a fast timer. Nil when nothing would change by waiting.
    public static func nextCheck(
        mode: CaffeinateMode,
        lastWrites: [AgentID: Date],
        now: Date,
        grace: TimeInterval = defaultGrace
    ) -> Date? {
        guard mode == .whileWorking, let latest = lastWrites.values.max() else { return nil }
        let expiry = latest.addingTimeInterval(grace)
        return expiry > now ? expiry : nil
    }
}
