import Foundation

public struct PlanUsage: Equatable, Sendable {
    public var percent: Double
    public var periodEnd: Date
    public var label: String

    public init(percent: Double, periodEnd: Date, label: String) {
        self.percent = percent
        self.periodEnd = periodEnd
        self.label = label
    }

    public func remaining(at now: Date) -> String {
        let seconds = Int(periodEnd.timeIntervalSince(now))
        if seconds <= 0 { return "Quota reset" }
        if seconds < 120 {
            return "Resets in \(seconds)s"
        }
        if seconds < 3600 {
            return String(format: "Resets in %dm %02ds", seconds / 60, seconds % 60)
        }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours < 48 {
            return String(format: "Resets in %dh %02dm", hours, minutes)
        }
        return String(format: "Resets in %dd %dh", hours / 24, hours % 24)
    }

    public var percentText: String {
        if percent.rounded() == percent {
            return "\(Int(percent))%"
        }
        return String(format: "%.1f%%", percent)
    }
}

public enum UsageService {
    public static func parse(_ data: Data) throws -> PlanUsage {
        guard let root = JSON.object(data: data) else {
            throw ACPError.malformed("usage response was not an object")
        }
        let config = JSON.dictionary(root["config"]) ?? root
        let percent = number(config["creditUsagePercent"])
            ?? productPercent(config["productUsage"])
            ?? 0
        guard let end = periodEnd(config) else {
            throw ACPError.malformed("usage response has no period end")
        }
        let label = productPercent(config["productUsage"]) == nil ? "Usage" : "Usage"
        return PlanUsage(percent: min(100, max(0, percent)), periodEnd: end, label: label)
    }

    public static func load(grokHome: URL) async -> PlanUsage? {
        guard let token = accessToken(grokHome: grokHome) else { return nil }
        var request = URLRequest(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(clientVersion(grokHome: grokHome), forHTTPHeaderField: "x-grok-client-version")
        request.setValue("gdesk", forHTTPHeaderField: "x-grok-client-mode")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return try parse(data)
        } catch {
            return nil
        }
    }

    /// The version of Grok installed, which is what the usage service is told
    /// is asking. Grok records it in its home; the version this app was
    /// checked against stands in when that file is missing.
    static func clientVersion(grokHome: URL) -> String {
        guard let data = try? Data(contentsOf: grokHome.appendingPathComponent("version.json")),
              let object = JSON.object(data: data),
              let version = object["version"] as? String, !version.isEmpty,
              version.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" || $0.isLetter }) else {
            return "1.0.77"
        }
        return version
    }

    /// The sign-in of the Grok home in use, and of no other. A second home with
    /// no sign-in of its own must not quietly borrow the one in `~/.grok`: that
    /// would show one account's usage beside another home's sessions.
    static func accessToken(grokHome: URL) -> String? {
        guard let data = try? Data(contentsOf: grokHome.appendingPathComponent("auth.json")),
              let object = JSON.object(data: data) else { return nil }
        return token(in: object)
    }

    /// Whether a Grok home holds a sign-in.
    public static func isSignedIn(grokHome: URL) -> Bool {
        accessToken(grokHome: grokHome) != nil
    }

    /// Grok keeps one entry per sign-in service, each with its token under
    /// `key`. The xAI entry is used when there is one, and no other field
    /// named `key` anywhere in the file is ever mistaken for it.
    static func token(in object: [String: Any]) -> String? {
        let entries = object.keys.sorted { lhs, rhs in
            let left = lhs.contains("auth.x.ai"), right = rhs.contains("auth.x.ai")
            return left != right ? left : lhs < rhs
        }
        for name in entries {
            guard let entry = JSON.dictionary(object[name]),
                  let key = entry["key"] as? String, key.count > 20 else { continue }
            return key
        }
        return nil
    }

    private static func productPercent(_ value: Any?) -> Double? {
        for item in JSON.array(value) {
            guard let entry = JSON.dictionary(item) else { continue }
            let name = (entry["product"] as? String) ?? ""
            if name == "GrokBuild" || name == "Grok Build" {
                return number(entry["usagePercent"])
            }
        }
        return nil
    }

    private static func periodEnd(_ config: [String: Any]) -> Date? {
        if let period = JSON.dictionary(config["currentPeriod"]), let end = date(period["end"]) {
            return end
        }
        return date(config["billingPeriodEnd"])
    }

    private static func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    private static func number(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            return number.doubleValue
        case let text as String:
            return Double(text)
        default:
            return nil
        }
    }
}
