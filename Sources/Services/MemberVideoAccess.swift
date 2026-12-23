import Foundation
import Observation

/// A members-only badge can be present even for the viewer who paid for access.
/// Check only marked listings. Membership tiers can differ between videos of one channel.
@MainActor @Observable
final class MemberVideoAccess {
    private struct Decision {
        let allowed: Bool
        let expires: ContinuousClock.Instant
    }

    private var decisions: [String: Decision] = [:]
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var nextCheck = ContinuousClock.now
    @ObservationIgnored private var viewer: String?
    private let interval: Duration

    init(interval: Duration = .seconds(1)) {
        self.interval = interval
    }

    func reset(viewer: String?) {
        pending?.cancel()
        pending = nil
        self.viewer = viewer
        decisions.removeAll()
    }

    func record(_ allowed: Bool, videoID: String, accountID: String) {
        guard viewer == accountID else { return }
        decisions[videoID] = Decision(allowed: allowed, expires: .now + .seconds(300))
    }

    /// Checking one card invalidates the observed list. Only a still-displayed list will
    /// request the next check, so scrolling away cannot leave a backlog of work.
    func allows(_ id: String, accountID: String,
                check: @escaping @Sendable (String, String) async throws -> Bool) -> Bool {
        guard viewer == accountID else { return false }
        if let decision = decisions[id], decision.expires > .now { return decision.allowed }
        guard pending == nil else { return false }
        pending = Task { [weak self, nextCheck] in
            try? await Task.sleep(until: nextCheck, clock: .continuous)
            guard !Task.isCancelled, self != nil else { return }
            let needsCheck = self?.decisions[id].map { $0.expires <= .now } ?? true
            let allowed = needsCheck ? try? await check(id, accountID) : nil
            guard !Task.isCancelled, let self, viewer == accountID else { return }
            pending = nil
            if needsCheck { self.nextCheck = .now + interval }
            // A signed listing may already have settled this card while the request ran.
            var updated = decisions.filter { $0.value.expires > .now }
            if updated[id] == nil {
                let ttl: Duration = allowed == nil ? .seconds(30) : .seconds(300)
                updated[id] = Decision(allowed: allowed == true, expires: .now + ttl)
            }
            decisions = updated
        }
        return false
    }
}
