import Foundation
import Observation

/// The invitation state machine: which household invitation is showing,
/// which wait behind it, the staged first-launch invite, whether a join is
/// running, and which shares CloudKit already accepted for a join that has
/// not committed yet. It owns no workspace data; `DataStore` runs the join
/// itself and reports back here. Generic over the invitation types only so
/// tests can drive it with plain values; DataStore's carry file-private
/// CloudKit handles.
@MainActor
@Observable
final class HouseholdInvitationCoordinator<Invitation: Identifiable, OnboardingShare: Identifiable>
where Invitation.ID == String, OnboardingShare.ID == String {
    /// The invitation on screen.
    private(set) var pending: Invitation?
    private var queued: [Invitation] = []
    /// A share staged during first launch, before the user picks a path.
    private(set) var onboardingShare: OnboardingShare?
    private(set) var isJoining = false
    /// Why the last invite link couldn't be opened.
    var linkError: HouseholdShareDiagnostic?
    /// Shares CloudKit accepted for a join that hasn't committed, so a retry
    /// doesn't accept twice.
    private var acceptedInfo: [String: HouseholdShareInfo] = [:]

    /// Shows `invitation`, or queues it behind the one showing. An
    /// invitation already showing or queued is ignored.
    func stage(_ invitation: Invitation) {
        guard pending?.id != invitation.id, !queued.contains(where: { $0.id == invitation.id }) else { return }
        if pending == nil {
            pending = invitation
        } else {
            queued.append(invitation)
        }
    }

    /// Drops the invitation showing, unless a join is running.
    func decline() {
        guard !isJoining else { return }
        if let id = pending?.id { acceptedInfo.removeValue(forKey: id) }
        advance()
    }

    /// Moves on from invitation `id` once it was handled, if it still shows.
    func finish(_ id: String) {
        if pending?.id == id { advance() }
    }

    private func advance() {
        pending = queued.isEmpty ? nil : queued.removeFirst()
    }

    /// Runs one join at a time; a second throws `invitationBusy`.
    func join(_ operation: @MainActor () async throws -> Void) async throws {
        guard !isJoining else { throw IncomingHouseholdShareError.invitationBusy }
        isJoining = true
        defer { isJoining = false }
        try await operation()
    }

    /// The share info CloudKit returned for invitation `id`, accepting it
    /// only the first time.
    func accepted(
        _ id: String, accept: @MainActor () async throws -> HouseholdShareInfo
    ) async throws -> HouseholdShareInfo {
        if let info = acceptedInfo[id] { return info }
        let info = try await accept()
        acceptedInfo[id] = info
        return info
    }

    /// Forgets an acceptance once its join committed.
    func committed(_ id: String) {
        acceptedInfo.removeValue(forKey: id)
    }

    func stageOnboarding(_ share: OnboardingShare) {
        onboardingShare = share
    }

    /// Clears the first-launch invite, or only `id` when given.
    func clearOnboarding(_ id: String? = nil) {
        if id == nil || onboardingShare?.id == id { onboardingShare = nil }
    }

    /// Clears all pending, queued, onboarding, and accepted invitation state.
    func resetAll() {
        pending = nil
        queued.removeAll()
        onboardingShare = nil
        acceptedInfo.removeAll()
        linkError = nil
    }
}
