import SwiftUI

// MARK: - Complete Task Sheet

struct CompleteTaskSheet: View {
    @Environment(DataStore.self) private var dataStore
    @Environment(\.dismiss) private var dismiss
    let task: HouseholdTask
    @State private var showDescription = false
    @State private var notes = ""
    @State private var checkedStepIds: Set<UUID> = []
    @State private var expandedStepId: UUID?

    var body: some View {
        // Already done this cycle: completing again earns only a little.
        let isRepeat = RewardEngine.timing(of: task, at: Date(), calendar: .current) == .repeated
        return NavigationStack {
            Form {
                Section {
                    HStack {
                        Image(systemName: Theme.roomIcon(task.room))
                            .foregroundStyle(Theme.roomColor(task.room))
                        Text(task.name)
                            .font(.headline)
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.caption)
                            Text("+\(isRepeat ? RewardEngine.repeatCompletionXP : task.xpReward) XP")
                                .font(.subheadline.bold())
                        }
                        .foregroundStyle(Theme.hearthGold)
                    }
                    if isRepeat {
                        Text("Already done this cycle, so this counts for \(RewardEngine.repeatCompletionXP) XP. Full XP returns when it's due again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !task.description.isEmpty {
                        Button {
                            withAnimation { showDescription.toggle() }
                        } label: {
                            HStack {
                                Text("What's involved")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: showDescription ? "chevron.up" : "chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if showDescription {
                            Text(task.description)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !task.checklist.isEmpty {
                    Section {
                        ForEach(task.checklist) { step in
                            checklistRow(step)
                        }
                    } header: {
                        HStack {
                            Text("Checklist")
                            Spacer()
                            Text("\(checkedStepIds.count)/\(task.checklist.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !task.supplies.isEmpty {
                    Section("Supplies needed") {
                        ForEach(task.supplies, id: \.self) { supply in
                            Label(supply, systemImage: "circle.fill")
                                .font(.subheadline)
                                .labelStyle(SupplyLabelStyle())
                        }
                    }
                }

                Section {
                    TextField("How did it go?", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                } header: {
                    Text("Notes (optional)")
                } footer: {
                    if Self.notesAreVisibleToHousemates(task, in: dataStore.activeHousehold) {
                        Text("Everyone in this household can read this.")
                    }
                }
            }
            .navigationTitle("Complete Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    CompleteTaskButton(task: task, notes: notes.isEmpty ? nil : notes, onCompleted: { dismiss() }) {
                        Text("Done")
                    }
                }
            }
        }
    }

    /// Notes on a shared household's chore are readable by housemates; personal chores are never shared with them.
    static func notesAreVisibleToHousemates(_ task: HouseholdTask, in household: Household) -> Bool {
        household.isCloudBacked && !task.isPersonal
    }

    private func checklistRow(_ step: ChecklistItem) -> some View {
        let checked = checkedStepIds.contains(step.id)
        let expanded = expandedStepId == step.id
        let hasInstructions = !step.instructions.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button {
                    toggleChecked(step.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(checked ? Theme.onTwilightSuccess : .secondary)
                        Text(step.text)
                            .font(.subheadline)
                            .strikethrough(checked, color: .secondary)
                            .foregroundStyle(checked ? .secondary : .primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(step.text)
                .accessibilityValue(checked ? "Checked" : "Not checked")
                .accessibilityHint("Double tap to \(checked ? "uncheck" : "check") this step")
                .accessibilityIdentifier("checklist-step-\(step.id)")

                if hasInstructions {
                    Button {
                        expandedStepId = expanded ? nil : step.id
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "info.circle")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(expanded ? "Hide" : "Show") instructions for \(step.text)")
                    .accessibilityIdentifier("checklist-instructions-\(step.id)")
                }
            }
            if expanded && hasInstructions {
                Text(step.instructions)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 32)
            }
        }
    }

    private func toggleChecked(_ id: UUID) {
        if checkedStepIds.contains(id) { checkedStepIds.remove(id) }
        else { checkedStepIds.insert(id) }
    }
}

struct SupplyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .font(.system(size: 5))
                .foregroundStyle(.secondary)
            configuration.title
        }
    }
}
