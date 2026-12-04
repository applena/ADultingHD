import SwiftUI

struct ConfettiPiece: Identifiable {
    let id = UUID()
    var x: CGFloat
    var y: CGFloat
    let color: Color
    let size: CGFloat
    let rotation: Double
}

enum CelebrationType: Equatable {
    case levelUp(Int)
    case achievement(String)
    case streakMilestone(Int)
    /// An ordinary completion: a brief XP toast, not a full-screen moment.
    case taskComplete(xp: Int)

    static let streakMilestones: Set<Int> = [3, 7, 14, 30, 100]

    /// What one completion celebrates, in the order it is shown: the XP
    /// toast first, then each bigger moment it caused.
    static func sequence(
        xpGained: Int,
        previousLevel: Int,
        newLevel: Int,
        newAchievementName: String?,
        previousStreak: Int,
        streak: Int
    ) -> [CelebrationType] {
        var types: [CelebrationType] = [.taskComplete(xp: xpGained)]
        if newLevel > previousLevel { types.append(.levelUp(newLevel)) }
        if let newAchievementName { types.append(.achievement(newAchievementName)) }
        // Only the completion that reached the milestone, not every later
        // one that day.
        if streak != previousStreak, streakMilestones.contains(streak) { types.append(.streakMilestone(streak)) }
        return types
    }

    var title: String {
        switch self {
        case .levelUp(let level): "Level \(level)!"
        case .achievement(let name): name
        case .streakMilestone(let days): "\(days)-Day Streak!"
        case .taskComplete(let xp): "+\(xp) XP"
        }
    }

    /// Spoken by VoiceOver when the celebration appears.
    var announcement: String {
        switch self {
        case .levelUp(let level): "Level \(level) reached"
        case .achievement(let name): "Achievement unlocked: \(name)"
        case .streakMilestone(let days): "\(days)-day streak"
        case .taskComplete(let xp): "Task complete, plus \(xp) XP"
        }
    }

    var icon: String {
        switch self {
        case .levelUp: "arrow.up.circle.fill"
        case .achievement: "medal.fill"
        case .streakMilestone: "flame.fill"
        case .taskComplete: "checkmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .levelUp: Theme.levelPurple
        case .achievement: Theme.xpGold
        case .streakMilestone: Theme.streakOrange
        case .taskComplete: Theme.successGreen
        }
    }

    var isToast: Bool {
        if case .taskComplete = self { return true }
        return false
    }
}

struct Celebration: Identifiable, Equatable {
    let id = UUID()
    let type: CelebrationType
}

struct CelebrationOverlay: View {
    let type: CelebrationType
    var announces = true
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var particles: [ConfettiPiece] = []
    @State private var opacity: Double = 0
    @State private var scale: CGFloat = 0.5

    var body: some View {
        GeometryReader { geo in
            Group {
                if type.isToast {
                    toast
                } else {
                    fullScreen
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .opacity(opacity)
            .allowsHitTesting(false)
            .onAppear { start(width: geo.size.width) }
        }
    }

    /// A small capsule near the bottom that leaves the list visible.
    private var toast: some View {
        VStack {
            Spacer()
            Label(type.title, systemImage: type.icon)
                .font(.headline)
                .foregroundStyle(type.color)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 96)
        }
    }

    private var fullScreen: some View {
        ZStack {
            ForEach(particles) { particle in
                RoundedRectangle(cornerRadius: 1)
                    .fill(particle.color)
                    .frame(width: particle.size, height: particle.size * 0.6)
                    .rotationEffect(.degrees(particle.rotation))
                    .position(x: particle.x, y: particle.y)
            }

            VStack(spacing: 12) {
                Image(systemName: type.icon)
                    .font(.system(size: 50))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(type.color)
                    .scaleEffect(reduceMotion ? 1 : scale)

                Text(type.title)
                    .font(.title.bold())
                    .foregroundStyle(type.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func start(width: CGFloat) {
        if announces { AccessibilityNotification.Announcement(type.announcement).post() }
        withAnimation(.easeIn(duration: 0.25)) { opacity = 1 }
        if !reduceMotion && !type.isToast {
            withAnimation(.spring(response: 0.4, dampingFraction: 0.5)) { scale = 1.2 }
            generateConfetti(width: width)
        }
        let visible: TimeInterval = type.isToast ? 1.2 : 1.8
        DispatchQueue.main.asyncAfter(deadline: .now() + visible) {
            withAnimation(.easeOut(duration: 0.3)) { opacity = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: onDismiss)
        }
    }

    private func generateConfetti(width: CGFloat) {
        let colors: [Color] = [Theme.xpGold, Theme.levelPurple, Theme.streakOrange, Theme.successGreen, Theme.coral, Theme.sky, Theme.mint]
        particles = (0..<40).map { _ in
            ConfettiPiece(
                x: CGFloat.random(in: 0...width),
                y: CGFloat.random(in: -50...0),
                color: colors.randomElement()!,
                size: CGFloat.random(in: 4...8),
                rotation: Double.random(in: 0...360)
            )
        }
        withAnimation(.easeIn(duration: 2)) {
            for i in particles.indices {
                particles[i].y += CGFloat.random(in: 400...800)
                particles[i].x += CGFloat.random(in: -50...50)
            }
        }
    }
}

extension View {
    /// Plays the store's celebrations one at a time. Attach it to the root
    /// and to any sheet where a completion can happen (Power Hour) so it is
    /// never hidden behind one; both copies share the event's id, so
    /// dismissal happens once. Only the root copy (`announces`) speaks to
    /// VoiceOver, which stays mounted under a sheet.
    func celebrationOverlay(announces: Bool = false) -> some View {
        modifier(CelebrationHost(announces: announces))
    }
}

private struct CelebrationHost: ViewModifier {
    @Environment(DataStore.self) private var dataStore
    let announces: Bool

    func body(content: Content) -> some View {
        content.overlay {
            if let celebration = dataStore.currentCelebration {
                CelebrationOverlay(
                    type: celebration.type,
                    announces: announces
                ) {
                    dataStore.dismissCelebration(celebration.id)
                }
                // A new id restarts the animation and timer for each event.
                .id(celebration.id)
            }
        }
    }
}
