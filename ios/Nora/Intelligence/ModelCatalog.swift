import Foundation

// Model discovery for the ChatGPT plan route: GET https://api.openai.com/v1/models
// with the user's token returns `{ "models": [ {slug, display_name, visibility, …} ] }`
// in the server's preferred order. Nora keeps `visibility == "list"`, shows only
// the newest few, picks the reasoning effort per use (never user-facing), and
// offers speed tiers only where the model actually supports them.

nonisolated struct ModelInfo: Codable, Hashable, Identifiable, Sendable {
    struct Tier: Codable, Hashable, Sendable {
        var id: String
        var name: String?
    }

    var slug: String
    var displayName: String
    var visibility: String?
    /// `supported_reasoning_levels[].effort`, when the server says.
    var efforts: [String]
    var defaultEffort: String?
    /// `service_tiers[]`, when the server says.
    var serviceTiers: [Tier]
    /// `additional_speed_tiers` (e.g. ["fast"]), when the server says.
    var speedTiers: [String]

    var id: String { slug }
    /// Whether the server described tiers at all (vs. needing a probe).
    var listsTiers: Bool { !serviceTiers.isEmpty || !speedTiers.isEmpty }
}

nonisolated enum ModelCatalog {
    static let modelsURL = URL(string: "https://api.openai.com/v1/models")!
    /// How many of the server's newest models the picker shows.
    static let visibleCount = 4

    /// Reads the plan route's `models[]`; falls back to the standard `data[]` list
    /// (`id` only) so a schema change degrades rather than empties the picker.
    static func parse(_ data: Data) throws -> [ModelInfo] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        if let models = root["models"] as? [[String: Any]] {
            return models.compactMap(model)
        }
        if let list = root["data"] as? [[String: Any]] {
            return list.compactMap { item in
                guard let id = item["id"] as? String else { return nil }
                return ModelInfo(slug: id, displayName: item["display_name"] as? String ?? id,
                                 visibility: item["visibility"] as? String ?? "list",
                                 efforts: [], defaultEffort: nil, serviceTiers: [], speedTiers: [])
            }
        }
        throw CocoaError(.coderValueNotFound)
    }

    private static func model(_ m: [String: Any]) -> ModelInfo? {
        guard let slug = m["slug"] as? String ?? m["id"] as? String, !slug.isEmpty else { return nil }
        let levels = (m["supported_reasoning_levels"] as? [Any] ?? []).compactMap { level -> String? in
            if let s = level as? String { return s }
            return (level as? [String: Any])?["effort"] as? String
        }
        let tiers = (m["service_tiers"] as? [Any] ?? []).compactMap { tier -> ModelInfo.Tier? in
            if let s = tier as? String { return .init(id: s, name: nil) }
            guard let t = tier as? [String: Any], let id = t["id"] as? String else { return nil }
            return .init(id: id, name: t["name"] as? String)
        }
        return ModelInfo(slug: slug,
                         displayName: (m["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? slug,
                         visibility: m["visibility"] as? String,
                         efforts: levels,
                         defaultEffort: m["default_reasoning_level"] as? String,
                         serviceTiers: tiers,
                         speedTiers: m["additional_speed_tiers"] as? [String] ?? [])
    }

    /// The picker: listed models in server order, the newest few.
    static func recent(_ models: [ModelInfo], limit: Int = visibleCount) -> [ModelInfo] {
        Array(models.filter { $0.visibility == "list" }.prefix(limit))
    }

    // MARK: Reasoning effort

    /// Wire values, least to most reasoning.
    static let effortOrder = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    /// The supported effort nearest to `desired` (ties go to the lighter one).
    /// With no list from the server, `desired` is sent as is.
    static func effort(_ desired: String, supported: [String]) -> String {
        guard !supported.isEmpty, !supported.contains(desired) else { return desired }
        guard let target = effortOrder.firstIndex(of: desired) else { return supported[0] }
        let ranked = supported.compactMap { s in effortOrder.firstIndex(of: s).map { (s, abs($0 - target), $0) } }
        return ranked.min { ($0.1, $0.2) < ($1.1, $1.2) }?.0 ?? supported[0]
    }
}

// MARK: - Speed

/// What the user picks. Maps to the model's `service_tier` values.
nonisolated enum SpeedChoice: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard, fast, ultraFast

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: "Standard"
        case .fast: "Fast"
        case .ultraFast: "Ultra fast"
        }
    }

    var detail: String {
        switch self {
        case .standard: "Normal speed and usage."
        case .fast: "Quicker replies. Uses your ChatGPT allowance faster."
        case .ultraFast: "The fastest tier this model offers. Uses the most allowance."
        }
    }
}

nonisolated enum SpeedTiers {
    /// `service_tier` "priority" is ChatGPT's "Fast".
    static let fastTier = "priority"
    /// Tiers that are not about going faster.
    private static let notFaster: Set<String> = ["default", "auto", "standard", "flex", "scale", "batch"]

    /// The `service_tier` for each offered choice (standard = nil). Uses the
    /// server's per-model tiers when it lists them; otherwise offers Fast as a
    /// candidate to probe. Tiers the server rejected for this model are dropped.
    static func options(for model: ModelInfo, rejected: Set<String>) -> [(SpeedChoice, String?)] {
        var out: [(SpeedChoice, String?)] = [(.standard, nil)]
        let ids = model.serviceTiers.map(\.id)
        let offersFast = ids.contains(fastTier) || model.speedTiers.contains("fast") || !model.listsTiers
        if offersFast, !rejected.contains(key(model.slug, fastTier)) { out.append((.fast, fastTier)) }
        // Anything faster than priority, named by the server. Prefer one called "ultra".
        let faster = model.serviceTiers.filter { !notFaster.contains($0.id) && $0.id != fastTier }
        let ultra = faster.first { ($0.name ?? $0.id).lowercased().contains("ultra") } ?? faster.last
        if let ultra, !rejected.contains(key(model.slug, ultra.id)) { out.append((.ultraFast, ultra.id)) }
        return out
    }

    /// The tier to send for `choice`, falling back to standard when unavailable.
    static func tier(for choice: SpeedChoice, model: ModelInfo, rejected: Set<String>) -> String? {
        options(for: model, rejected: rejected).first { $0.0 == choice }?.1 ?? nil
    }

    /// Whether `choice` on `model` is only a guess that still needs one real request.
    static func needsProbe(_ choice: SpeedChoice, model: ModelInfo) -> Bool {
        choice != .standard && !model.listsTiers
    }

    static func key(_ slug: String, _ tier: String) -> String { "\(slug)|\(tier)" }
}
