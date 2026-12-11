import Foundation
import PetCore

/// Completion notices remain until acknowledged, independently of the state
/// store's aggregate activity and error acknowledgement identities.
struct CompletionPresentation {
    struct Notice {
        struct ID: Hashable {
            let sessionID: String
            let stateSince: Date
        }

        let session: SessionInfo
        let detectedAt: Date

        var id: ID { ID(sessionID: session.id, stateSince: session.stateSince) }
    }

    static let queueLimit = 128
    private static let historyLimit = 256

    private(set) var current: Notice?
    private(set) var pending: [Notice] = []
    private var seen: [String: Date] = [:]
    private var lastRevealedNoticeID: Notice.ID?

    mutating func observe(_ snapshot: PetSnapshot, now: Date) {
        for session in snapshot.sessions where session.state == .done {
            guard seen[session.id] != session.stateSince else { continue }
            let id = Notice.ID(sessionID: session.id, stateSince: session.stateSince)
            guard current?.id != id, !pending.contains(where: { $0.id == id }) else { continue }
            // Preserve all accepted unread notices at capacity. An excessive
            // incoming burst cannot evict the current or an older queued notice.
            guard pending.count + (current == nil ? 0 : 1) < Self.queueLimit else { continue }
            seen[session.id] = session.stateSince
            pending.append(Notice(session: session, detectedAt: now))
        }
        if seen.count > Self.historyLimit {
            for entry in seen.sorted(by: { $0.value < $1.value }).prefix(seen.count - Self.historyLimit) {
                seen[entry.key] = nil
            }
        }
        showNextIfPossible(in: snapshot)
    }

    func visibleNotice(in snapshot: PetSnapshot) -> Notice? {
        snapshot.sessions.contains(where: \.hasPendingError) ? nil : current
    }

    /// Only a click for the displayed completion can advance the queue. Errors
    /// temporarily cover the current notice without removing or acknowledging it.
    @discardableResult
    mutating func acknowledge(_ id: Notice.ID, in snapshot: PetSnapshot) -> Bool {
        guard visibleNotice(in: snapshot)?.id == id else { return false }
        current = nil
        showNextIfPossible(in: snapshot)
        return true
    }

    /// Reveal an ordered-out window only when a new notice starts. Repeated
    /// snapshots and an error pause must respect hiding during the same notice.
    mutating func takeWindowRevealRequest(in snapshot: PetSnapshot) -> Bool {
        guard let current = visibleNotice(in: snapshot), current.id != lastRevealedNoticeID else { return false }
        lastRevealedNoticeID = current.id
        return true
    }

    func renderingSnapshot(from snapshot: PetSnapshot) -> PetSnapshot {
        guard let current = visibleNotice(in: snapshot) else {
            return snapshotWithoutAcknowledgedCompletion(snapshot)
        }
        var displayed = snapshot
        var completed = current.session
        completed.waitingText = "\(completed.shortIdentity) 已完成"
        displayed.state = .done
        displayed.stateSince = current.detectedAt
        displayed.primary = completed
        return displayed
    }

    private mutating func showNextIfPossible(in snapshot: PetSnapshot) {
        guard current == nil, !snapshot.sessions.contains(where: \.hasPendingError), !pending.isEmpty else { return }
        current = pending.removeFirst()
    }

    private func snapshotWithoutAcknowledgedCompletion(_ snapshot: PetSnapshot) -> PetSnapshot {
        guard !snapshot.sessions.contains(where: \.hasPendingError), snapshot.state == .done else { return snapshot }
        // Core may still be in its short .done hold after a click. Keep the
        // real session list, but do not bring its ordinary completion bubble back.
        var displayed = snapshot
        let primary = snapshot.sessions.filter { $0.state != .done }.max { lhs, rhs in
            lhs.state == rhs.state ? lhs.stateSince < rhs.stateSince : lhs.state < rhs.state
        }
        displayed.state = primary?.state ?? .idle
        displayed.stateSince = primary?.stateSince ?? snapshot.stateSince
        displayed.primary = primary
        return displayed
    }
}

extension SessionInfo {
    /// Shared with the session list so the notice identifies the same session.
    var shortIdentity: String {
        let isMagpie = id.hasPrefix("magpie:")
        let prefix = isMagpie ? "magpie:" : "codex:"
        let rawID = id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
        return "\(isMagpie ? "Magpie" : "Codex") · \(rawID.prefix(8))"
    }
}
