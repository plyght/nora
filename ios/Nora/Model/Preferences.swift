import Foundation

/// The wearer's goals and units, kept in UserDefaults. Values are stored in one
/// canonical unit (kcal, °C, metres) and converted only for display.
nonisolated enum Preferences {
    static let energyKey = "prefs.energyUnit"
    static let temperatureKey = "prefs.temperatureUnit"
    static let distanceKey = "prefs.distanceUnit"
    static let calorieGoalKey = "prefs.activeCalorieGoal"
    static let stepGoalKey = "prefs.stepGoal"
    /// The ring's finish as the iPhone shares it (desktops only; the iPhone keeps
    /// its own under "finish").
    static let finishKey = "prefs.finish"
    static var sharedFinish: String { defaults.string(forKey: finishKey) ?? "silver" }

    static let defaultCalorieGoal: Double = 500
    static let defaultStepGoal = 8000

    private static var defaults: UserDefaults { .standard }

    static var energy: EnergyUnit {
        defaults.string(forKey: energyKey).flatMap(EnergyUnit.init) ?? .localDefault
    }

    static var temperature: TemperatureUnit {
        defaults.string(forKey: temperatureKey).flatMap(TemperatureUnit.init) ?? .localDefault
    }

    static var distance: DistanceUnit {
        defaults.string(forKey: distanceKey).flatMap(DistanceUnit.init) ?? .localDefault
    }

    /// Active calories a day, in kcal.
    static var activeCalorieGoal: Double {
        let v = defaults.double(forKey: calorieGoalKey)
        return v > 0 ? v : defaultCalorieGoal
    }

    static var stepGoal: Int {
        let v = defaults.integer(forKey: stepGoalKey)
        return v > 0 ? v : defaultStepGoal
    }

    /// Goals and units the iPhone shared with its history (`nora_preferences` in the
    /// summary). Desktops apply them so every device shows the same figures.
    /// Returns whether anything changed.
    @discardableResult
    static func apply(shared summary: [String: Any]) -> Bool {
        guard let shared = summary["nora_preferences"] as? [String: Any] else { return false }
        var changed = false
        // Compared by type (a stored 650 reads back as an NSNumber, so comparing
        // text would call it changed on Apple platforms).
        func set(_ value: String?, _ key: String) {
            guard let value, defaults.string(forKey: key) != value else { return }
            defaults.set(value, forKey: key)
            changed = true
        }
        func set(_ value: Double?, _ key: String) {
            guard let value, defaults.object(forKey: key) == nil || defaults.double(forKey: key) != value else { return }
            defaults.set(value, forKey: key)
            changed = true
        }
        func set(_ value: Int?, _ key: String) {
            guard let value, defaults.object(forKey: key) == nil || defaults.integer(forKey: key) != value else { return }
            defaults.set(value, forKey: key)
            changed = true
        }
        set((shared["energy"] as? String).flatMap(EnergyUnit.init)?.rawValue, energyKey)
        set((shared["temperature"] as? String).flatMap(TemperatureUnit.init)?.rawValue, temperatureKey)
        set((shared["distance"] as? String).flatMap(DistanceUnit.init)?.rawValue, distanceKey)
        set((shared["activeCalorieGoal"] as? NSNumber).map(\.doubleValue).flatMap { $0 > 0 ? $0 : nil }, calorieGoalKey)
        set((shared["stepGoal"] as? NSNumber).map(\.intValue).flatMap { $0 > 0 ? $0 : nil }, stepGoalKey)
        // Letters only: it names a bundled image on the desktop.
        set((shared["finish"] as? String).flatMap { $0.allSatisfy(\.isLetter) && $0.count < 24 ? $0 : nil }, finishKey)
        if changed { defaults.set(true, forKey: syncedKey) }
        return changed
    }

    /// Set once goals and units have arrived from an iPhone (desktops show them read-only).
    static let syncedKey = "prefs.syncedFromPhone"
    static var syncedFromPhone: Bool { defaults.bool(forKey: syncedKey) }

    /// The US uses °F, miles and "Calories"; most other places °C, km and kcal.
    static var usesUSUnits: Bool { Locale.current.region?.identifier == "US" }
}

nonisolated enum EnergyUnit: String, CaseIterable, Identifiable, Sendable {
    /// Food-label Calories (the same amount as a kilocalorie).
    case calories
    case kilocalories
    case kilojoules

    var id: String { rawValue }
    static var localDefault: EnergyUnit { Preferences.usesUSUnits ? .calories : .kilocalories }

    var name: String {
        switch self {
        case .calories: "Calories"
        case .kilocalories: "Kilocalories"
        case .kilojoules: "Kilojoules"
        }
    }

    var symbol: String {
        switch self {
        case .calories: "Cal"
        case .kilocalories: "kcal"
        case .kilojoules: "kJ"
        }
    }

    /// Words for a running sentence: "365 active calories".
    var phrase: String {
        switch self {
        case .calories: "calories"
        case .kilocalories: "kcal"
        case .kilojoules: "kJ"
        }
    }

    func value(fromKcal kcal: Double) -> Double { self == .kilojoules ? kcal * 4.184 : kcal }
    func kcal(from value: Double) -> Double { self == .kilojoules ? value / 4.184 : value }
}

nonisolated enum TemperatureUnit: String, CaseIterable, Identifiable, Sendable {
    case celsius
    case fahrenheit

    var id: String { rawValue }
    static var localDefault: TemperatureUnit { Preferences.usesUSUnits ? .fahrenheit : .celsius }
    var name: String { self == .celsius ? "Celsius" : "Fahrenheit" }
    var symbol: String { self == .celsius ? "°C" : "°F" }
    /// A difference in temperature (never an absolute reading: no +32).
    func delta(fromCelsius c: Double) -> Double { self == .celsius ? c : c * 1.8 }
}

nonisolated enum DistanceUnit: String, CaseIterable, Identifiable, Sendable {
    case kilometers
    case miles

    var id: String { rawValue }
    static var localDefault: DistanceUnit { Preferences.usesUSUnits ? .miles : .kilometers }
    var name: String { self == .kilometers ? "Kilometres" : "Miles" }
    var symbol: String { self == .kilometers ? "km" : "mi" }
    func value(fromMeters m: Double) -> Double { self == .kilometers ? m / 1000 : m / 1609.344 }
}

nonisolated extension Format {
    /// "365 Cal", "365 kcal" or "1,527 kJ".
    static func energy(_ kcal: Double?, unit: EnergyUnit = Preferences.energy) -> String {
        guard let kcal, kcal.isFinite else { return "–" }
        return "\(Int(unit.value(fromKcal: kcal).rounded()).formatted()) \(unit.symbol)"
    }

    /// A temperature difference in the wearer's unit, signed: "+0.4".
    static func temperatureDelta(_ celsius: Double?, unit: TemperatureUnit = Preferences.temperature,
                                 digits: Int = 1) -> String {
        signed(celsius.map(unit.delta(fromCelsius:)), digits: digits)
    }

    /// "4.2 km" or "2.6 mi".
    static func distance(_ meters: Double, unit: DistanceUnit = Preferences.distance) -> String {
        "\(number(unit.value(fromMeters: meters), digits: 1)) \(unit.symbol)"
    }
}
