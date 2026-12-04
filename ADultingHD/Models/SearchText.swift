import Foundation

extension String {
    /// Case- and accent-insensitive search that doesn't depend on the
    /// device locale. With a Turkish locale, `localizedCaseInsensitiveContains`
    /// folds "I" to "ı", so "DISH" would miss "Wash dishes".
    func matchesSearch(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: nil) != nil
    }

    /// Locale-independent key for comparing names ("Wash Dishes" and
    /// "wash dishes" match on every device).
    var nameKey: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
