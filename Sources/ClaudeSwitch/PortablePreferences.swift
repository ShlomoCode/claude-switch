import Foundation

extension History {
    static func portablePreferences(from source: URL, to target: URL) throws -> Change? {
        let sourceFile = source.appendingPathComponent("settings.json")
        guard files.fileExists(atPath: sourceFile.path) else { return nil }
        let preferenceKeys = ["theme", "editorMode", "effortLevel", "showTurnDuration", "spinnerTipsEnabled"]
        let incoming = try json(data(sourceFile))
        let targetFile = target.appendingPathComponent("settings.json")
        let before = try files.fileExists(atPath: targetFile.path) ? data(targetFile) : nil
        var result = try before.map(json) ?? [:]
        var changed = false
        for key in preferenceKeys {
            guard let value = incoming[key], value is String || value is Bool,
                  !(result[key] as? NSObject == value as? NSObject) else { continue }
            result[key] = value
            changed = true
        }
        let incomingRules = incoming["permissions"] as? [String: Any] ?? [:]
        var targetRules = result["permissions"] as? [String: Any] ?? [:]
        for key in ["ask", "deny"] {
            guard let rules = incomingRules[key] as? [String], !rules.isEmpty else { continue }
            let current = targetRules[key] as? [String] ?? []
            let currentSet = Set(current)
            let merged = current + rules.filter { !currentSet.contains($0) }
            if merged != current {
                targetRules[key] = merged
                changed = true
            }
        }
        if !targetRules.isEmpty { result["permissions"] = targetRules }
        guard changed else { return nil }
        let metadata = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        return Change(record: targetFile, metadata: metadata)
    }
}
