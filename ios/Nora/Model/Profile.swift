import Foundation

/// The wearer's body: what calories, VO2 max and walking distance are worked out
/// from. Kept in UserDefaults and mirrored to `profile.json` beside the ring
/// database, where the core reads it. Until it is set the core assumes an average
/// adult, and the app says so.
enum Profile {
    static let birthYearKey = "profile.birthYear"
    static let sexKey = "profile.sex"
    static let heightKey = "profile.heightCm"
    static let weightKey = "profile.weightKg"

    private static var defaults: UserDefaults { .standard }

    /// Whether the wearer has entered anything (otherwise the core's average is used).
    static var isSet: Bool {
        defaults.object(forKey: birthYearKey) != nil || defaults.object(forKey: sexKey) != nil
            || defaults.object(forKey: heightKey) != nil || defaults.object(forKey: weightKey) != nil
    }

    static var birthYear: Int? { defaults.object(forKey: birthYearKey) as? Int }
    static var sex: Sex? { defaults.string(forKey: sexKey).flatMap(Sex.init) }
    static var heightCm: Double? { defaults.object(forKey: heightKey) as? Double }
    static var weightKg: Double? { defaults.object(forKey: weightKey) as? Double }

    static var age: Int? {
        birthYear.map { Calendar.current.component(.year, from: .now) - $0 }
    }

    /// Where the core looks for it: next to the ring database.
    static var fileURL: URL {
        RingService.databaseURL.deletingLastPathComponent().appendingPathComponent("profile.json")
    }

    /// Writes `profile.json` for the core (only what is set; it fills the rest).
    static func save() {
        guard isSet else {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        var json: [String: Any] = [:]
        if let age { json["age"] = Double(age) }
        if let sex { json["sex"] = sex.coreCode }
        if let heightCm { json["height_m"] = heightCm / 100 }
        if let weightKg { json["weight_kg"] = weightKg }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    enum Sex: String, CaseIterable, Identifiable, Sendable {
        case male, female, unspecified
        var id: String { rawValue }
        var name: String {
            switch self {
            case .male: "Male"
            case .female: "Female"
            case .unspecified: "Prefer not to say"
            }
        }
        /// The core's code: M, F, or O (an average of the two).
        var coreCode: String {
            switch self {
            case .male: "M"
            case .female: "F"
            case .unspecified: "O"
            }
        }
    }
}
