import SwiftUI

extension Binding where Value == Bool {
    /// True while `item` holds a value; dismissing clears it. Drives an alert
    /// or dialog from an optional.
    init<Wrapped: Sendable>(isPresent item: Binding<Wrapped?>) {
        self.init(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}
