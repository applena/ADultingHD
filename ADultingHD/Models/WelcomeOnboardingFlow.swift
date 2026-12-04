import Foundation

/// Onboarding's steps and back history. Creating a home is Name → Pick
/// chores; joining is Name → Join. Both end on the real dashboard, which
/// coaches the first completion (see `FirstChoreCoach`).
struct WelcomeOnboardingFlow {
    enum Route: Equatable {
        case creating
        case pendingInvite(id: String, householdName: String, inviterName: String?)
        case joined(householdID: UUID, householdName: String, inviterName: String?)

        var isJoining: Bool {
            if case .creating = self { return false }
            return true
        }

        var householdName: String? {
            switch self {
            case .creating: nil
            case .pendingInvite(_, let householdName, _), .joined(_, let householdName, _): householdName
            }
        }

        var inviterName: String? {
            switch self {
            case .creating: nil
            case .pendingInvite(_, _, let inviterName), .joined(_, _, let inviterName): inviterName
            }
        }

        var pendingInviteID: String? {
            guard case .pendingInvite(let id, _, _) = self else { return nil }
            return id
        }
    }

    enum Step: String, Equatable {
        case playerName
        case chores
        case joinHousehold

        var accessibilityID: String {
            switch self {
            case .playerName: "player-name"
            case .chores: "suggestions"
            case .joinHousehold: "join-household"
            }
        }
    }

    private(set) var route: Route = .creating
    private(set) var current: Step = .playerName
    private(set) var history: [Step] = []
    var canGoBack: Bool { !history.isEmpty }
    var isLastStep: Bool { current == progressSteps.last }

    var progressSteps: [Step] {
        route.isJoining ? [.playerName, .joinHousehold] : [.playerName, .chores]
    }

    var progressPosition: Int {
        (progressSteps.firstIndex(of: current) ?? 0) + 1
    }

    /// Starts `route`, resuming at `step` (saved before a relaunch) when the
    /// route has it.
    mutating func start(_ route: Route, resumingAt step: Step? = nil) {
        self.route = route
        current = .playerName
        history = []
        if let step, step != .playerName, progressSteps.contains(step) {
            history = [.playerName]
            current = step
        }
    }

    mutating func markInviteAccepted(_ household: Household) {
        route = .joined(
            householdID: household.id,
            householdName: household.name,
            inviterName: household.inviterName
        )
    }

    mutating func advance() {
        let steps = progressSteps
        guard let index = steps.firstIndex(of: current), index + 1 < steps.count else { return }
        history.append(current)
        current = steps[index + 1]
    }

    mutating func back() {
        guard let previous = history.popLast() else { return }
        current = previous
    }
}
