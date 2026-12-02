import Foundation

public struct ConfigChoice: Equatable, Sendable, Identifiable {
    public var value: String
    public var name: String
    public var id: String { value }

    public init(value: String, name: String) {
        self.value = value
        self.name = name.isEmpty ? value : name
    }
}

public struct ConfigOption: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var currentValue: String
    public var options: [ConfigChoice]

    public init(id: String, name: String, currentValue: String, options: [ConfigChoice]) {
        self.id = id
        self.name = name
        self.currentValue = currentValue
        self.options = options
    }

    public static func parse(_ value: Any?) -> [ConfigOption] {
        JSON.array(value).compactMap { item in
            guard let object = JSON.dictionary(item) else { return nil }
            let id = (object["id"] as? String) ?? (object["configId"] as? String) ?? ""
            guard !id.isEmpty else { return nil }
            let choices = JSON.array(object["options"]).compactMap { choice -> ConfigChoice? in
                guard let entry = JSON.dictionary(choice) else { return nil }
                let value = (entry["value"] as? String) ?? (entry["id"] as? String) ?? ""
                guard !value.isEmpty else { return nil }
                let name = (entry["name"] as? String) ?? (entry["label"] as? String) ?? value
                return ConfigChoice(value: value, name: name)
            }
            let current = (object["currentValue"] as? String)
                ?? (JSON.dictionary(object["currentValue"])?["value"] as? String)
                ?? choices.first?.value
                ?? ""
            return ConfigOption(
                id: id,
                name: (object["name"] as? String) ?? id,
                currentValue: current,
                options: choices
            )
        }
    }
}

public struct SessionStart: Equatable, Sendable {
    public var sessionID: String
    public var options: [ConfigOption]

    public init(sessionID: String, options: [ConfigOption]) {
        self.sessionID = sessionID
        self.options = options
    }
}

public struct EffortChoice: Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct DeskModel: Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var contextWindow: Int
    public var contextWindows: [Int]
    public var effort: String
    public var efforts: [EffortChoice]

    public init(
        id: String,
        name: String,
        contextWindow: Int,
        contextWindows: [Int],
        effort: String,
        efforts: [EffortChoice]
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.contextWindows = contextWindows.isEmpty ? [contextWindow] : contextWindows
        self.effort = effort
        self.efforts = efforts
    }

    public func windowLabel(_ tokens: Int) -> String {
        SessionControls.windowLabel(tokens)
    }
}

public enum SessionControls {
    public static func windowLabel(_ tokens: Int) -> String {
        guard tokens > 0 else { return "Window" }
        if tokens % 1000 == 0 {
            return "\(tokens / 1000)k"
        }
        return "\(tokens)"
    }

    /// The reasoning effort set in Grok's own configuration
    /// (`default_reasoning_effort` under `[models]` in config.toml), if any.
    public static func defaultEffort(in grokHome: URL) -> String? {
        let candidates = [
            grokHome.appendingPathComponent("config.toml"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".grok/config.toml"),
        ]
        for url in candidates {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            if let value = defaultEffort(inConfig: text) { return value }
        }
        return nil
    }

    static func defaultEffort(inConfig text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("default_reasoning_effort") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1]
                .split(separator: "#", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) } ?? ""
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// The model set as the default in Grok's own configuration (`default`
    /// under `[models]` in config.toml), if any.
    public static func defaultModel(in grokHome: URL) -> String? {
        guard let text = try? String(contentsOf: grokHome.appendingPathComponent("config.toml"), encoding: .utf8) else {
            return nil
        }
        return defaultModel(inConfig: text)
    }

    static func defaultModel(inConfig text: String) -> String? {
        var table = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                table = trimmed.split(separator: "#", maxSplits: 1).first
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t[]")) } ?? ""
                continue
            }
            guard table == "models" else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "default" else { continue }
            let value = parts[1]
                .split(separator: "#", maxSplits: 1).first
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) } ?? ""
            if !value.isEmpty { return value }
        }
        return nil
    }

    /// The models Grok says it has when a connection to it is opened
    /// (`_meta.modelState` in its answer to `initialize`), and the one it
    /// would use. This is how the list is learnt on a Mac where Grok has
    /// never run: the file `catalog(in:)` reads is only written once it has.
    public static func catalog(fromInitialize answer: [String: Any]) -> (models: [DeskModel], current: String) {
        guard let state = JSON.dictionary(JSON.dictionary(answer["_meta"])?["modelState"]) else { return ([], "") }
        let models = JSON.array(state["availableModels"]).compactMap { item -> DeskModel? in
            guard let entry = JSON.dictionary(item),
                  let id = (entry["modelId"] as? String) ?? (entry["id"] as? String), !id.isEmpty else { return nil }
            let meta = JSON.dictionary(entry["_meta"]) ?? [:]
            let window = intValue(meta["totalContextTokens"]) ?? 0
            let efforts = JSON.array(meta["reasoningEfforts"]).compactMap { item -> EffortChoice? in
                guard let effort = JSON.dictionary(item) else { return nil }
                let id = (effort["id"] as? String) ?? (effort["value"] as? String) ?? ""
                guard !id.isEmpty else { return nil }
                // Said here as "High Effort", and as "High" in the file. The
                // picker already says it is the effort.
                var label = (effort["label"] as? String) ?? id
                if label.hasSuffix(" Effort") { label.removeLast(" Effort".count) }
                return EffortChoice(id: id, label: label.isEmpty ? id : label)
            }
            return DeskModel(
                id: id,
                name: (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                contextWindow: window,
                contextWindows: window > 0 ? [window] : [],
                effort: (meta["reasoningEffort"] as? String) ?? efforts.first?.id ?? "",
                efforts: efforts
            )
        }
        return (models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                (state["currentModelId"] as? String) ?? "")
    }

    public static func catalog(in grokHome: URL) -> [DeskModel] {
        let candidates = [
            grokHome.appendingPathComponent("models_cache.json"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".grok/models_cache.json"),
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url) else { continue }
            let models = parseCatalog(data)
            guard !models.isEmpty else { continue }
            return models
        }
        return []
    }

    public static func parseCatalog(_ data: Data) -> [DeskModel] {
        guard let root = JSON.object(data: data) else { return [] }
        let table = JSON.dictionary(root["models"]) ?? root
        var models: [DeskModel] = []
        for (key, value) in table {
            guard let entry = JSON.dictionary(value) else { continue }
            let info = JSON.dictionary(entry["info"]) ?? entry
            if (info["hidden"] as? Bool) == true { continue }
            if (info["user_selectable"] as? Bool) == false { continue }
            let id = (info["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key
            let name = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id
            let window = intValue(info["context_window"]) ?? 0
            var windows = JSON.array(info["context_windows"]).compactMap { intValue($0) }
            if windows.isEmpty, window > 0 { windows = [window] }
            let efforts = JSON.array(info["reasoning_efforts"]).compactMap { item -> EffortChoice? in
                guard let effort = JSON.dictionary(item) else { return nil }
                let id = (effort["id"] as? String) ?? (effort["value"] as? String) ?? ""
                guard !id.isEmpty else { return nil }
                let label = (effort["label"] as? String) ?? id
                return EffortChoice(id: id, label: label)
            }
            let currentEffort = (info["reasoning_effort"] as? String) ?? efforts.first?.id ?? ""
            models.append(DeskModel(
                id: id,
                name: name,
                contextWindow: window,
                contextWindows: windows,
                effort: currentEffort,
                efforts: efforts
            ))
        }
        return models.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let text as String:
            return Int(text)
        default:
            return nil
        }
    }
}
