import Foundation

extension String {
    /// The catalog's wording of a fixed English label, or the text itself when
    /// the catalog has none.
    ///
    /// For words that are also stored or compared (a shelf's title, a sort
    /// order's raw value, a mood's name): they stay English underneath and are
    /// translated only where they are drawn.
    var localizedLabel: String {
        isEmpty ? self : Bundle.main.localizedString(forKey: self, value: self, table: nil)
    }
}

/// Counts with a noun, worded by the catalog's plural rules.
enum Counted {
    static func songs(_ count: Int) -> String { String(localized: "\(count) songs") }
    static func albums(_ count: Int) -> String { String(localized: "\(count) albums") }
    static func artists(_ count: Int) -> String { String(localized: "\(count) artists") }
    static func plays(_ count: Int) -> String { String(localized: "\(count) plays") }
}
