import AutoColorCore
import Foundation

/// PLAN D.4 `VNClassifyImageRequest` label → `SceneSemanticPriors` mapping.
///
/// | prior                | identifiers (exact, case-sensitive)                                        | weight |
/// |----------------------|----------------------------------------------------------------------------|--------|
/// | `darknessIntent`     | night, nightclub, fireworks, astronomy, candle, silhouette, dark           | 1.0    |
/// | `coloredLightIntent` | stage, concert, neon, sunset, sunrise, disco, theater                      | 1.0    |
/// | `highKeyIntent`      | snow, beach, sky, clouds, studio                                           | 0.8    |
///
/// Prior value = `weight * max(confidence)` over matching observations, clamped to `[0,1]`. Labels absent from
/// the host taxonomy are dropped (one `unknownVisionLabel` per analysis); no synonyms or substrings.
package struct SceneLabelTable: Sendable, Hashable {
    package enum Intent: String, Sendable, Hashable, CaseIterable {
        case darkness, coloredLight, highKey
    }

    package struct Entry: Sendable, Hashable {
        package var intent: Intent
        package var weight: Double
        package var identifiers: [String]
    }

    package var entries: [Entry]

    /// The PLAN D.4 table.
    package static let planD4 = SceneLabelTable(entries: [
        Entry(intent: .darkness, weight: 1.0,
              identifiers: ["night", "nightclub", "fireworks", "astronomy", "candle", "silhouette", "dark"]),
        Entry(intent: .coloredLight, weight: 1.0,
              identifiers: ["stage", "concert", "neon", "sunset", "sunrise", "disco", "theater"]),
        Entry(intent: .highKey, weight: 0.8, identifiers: ["snow", "beach", "sky", "clouds", "studio"]),
    ])

    /// All table identifiers in table order.
    package var allIdentifiers: [String] { entries.flatMap(\.identifiers) }

    /// Result of intersecting the table with a host taxonomy.
    package struct Resolution: Sendable, Hashable {
        package var table: SceneLabelTable
        package var droppedIdentifiers: [String]
        /// At most one `unknownVisionLabel` diagnostic (emit once per analysis).
        package var diagnostics: [Diagnostic]
    }

    /// Intersects the table with `supported` (exact string equality). `supported == nil` means the host taxonomy
    /// could not be queried: every label is dropped.
    package func resolve(supported: Set<String>?) -> Resolution {
        let kept = entries.map { e in
            Entry(intent: e.intent, weight: e.weight, identifiers: e.identifiers.filter { supported?.contains($0) ?? false })
        }
        let dropped = allIdentifiers.filter { !(supported?.contains($0) ?? false) }
        let diags: [Diagnostic] = dropped.isEmpty ? [] : [
            .make("unknownVisionLabel",
                  "Vision taxonomy lacks D.4 labels (dropped, no evidence): \(dropped.joined(separator: ", "))"),
        ]
        return Resolution(table: SceneLabelTable(entries: kept), droppedIdentifiers: dropped, diagnostics: diags)
    }

    /// Maps `(identifier, confidence)` observations to the three intent priors; evidence fields stay zero
    /// (Vision labels only raise intent probabilities, G.5 Evidence).
    package func priors(from observations: [(identifier: String, confidence: Float)]) -> SceneSemanticPriors {
        func value(_ intent: Intent) -> Float {
            let vals = entries.filter { $0.intent == intent }.compactMap { e -> Double? in
                let ids = Set(e.identifiers)
                let best = observations.filter { ids.contains($0.identifier) }.map { Double($0.confidence) }.max()
                return best.map { e.weight * $0 }
            }
            let v = vals.max() ?? 0
            return Float(v.isFinite ? min(max(v, 0), 1) : 0)
        }
        return SceneSemanticPriors(darknessIntent: value(.darkness), coloredLightIntent: value(.coloredLight),
                                   highKeyIntent: value(.highKey))
    }
}
