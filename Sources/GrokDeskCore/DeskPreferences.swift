import Foundation

public enum ColorMode: String, Codable, Equatable, Sendable {
    case light
    case dark
    case system
}

/// The face used for Grok's replies. Controls and your own messages stay in the system font.
public enum ProseFont: String, Codable, Equatable, Sendable {
    case serif
    case sans
}

public enum DeskAppearance: String, Equatable, Sendable {
    case light
    case dark
}

public struct DeskPreferences: Equatable, Codable, Sendable {
    public static let minimumWidth: Double = 200
    public static let maximumWidth: Double = 480
    public static let defaultWidth: Double = 264
    public static let minimumFontSize: Double = 12
    public static let maximumFontSize: Double = 22
    public static let defaultFontSize: Double = 14

    public var sidebarHidden: Bool
    public var sidebarWidth: Double
    public var collapsedProjects: [String]
    public var fontSize: Double
    public var colorMode: ColorMode
    public var proseFont: ProseFont

    /// When true, Return starts a new line and Command-Return sends.
    public var sendsWithCommandReturn: Bool
    /// The permission mode a new session starts in. Empty leaves it to Grok's own configuration.
    public var defaultPermissionMode: String
    /// The model and effort a new session starts with. Empty leaves each to Grok's default.
    public var defaultModel: String
    public var defaultEffort: String
    /// Post a system notification when Grok finishes while the app is in the background.
    public var notifyWhenDone: Bool
    /// Post a system notification when Grok stops to ask permission.
    public var notifyWhenAsked: Bool
    /// Keep the Mac from sleeping while Grok is working.
    public var keepAwake: Bool
    /// Show each stretch of Grok's work opened out instead of folded to one line.
    public var expandsWork: Bool
    /// List the sessions Grok creates for its own subagents.
    public var showsHelperSessions: Bool
    /// The `grok` to run, when it is not where it is looked for. Empty leaves it to be found.
    public var grokPath: String

    public init(
        sidebarHidden: Bool = false,
        sidebarWidth: Double = DeskPreferences.defaultWidth,
        collapsedProjects: [String] = [],
        fontSize: Double = DeskPreferences.defaultFontSize,
        colorMode: ColorMode = .system,
        proseFont: ProseFont = .serif,
        sendsWithCommandReturn: Bool = false,
        defaultPermissionMode: String = "",
        defaultModel: String = "",
        defaultEffort: String = "",
        notifyWhenDone: Bool = true,
        notifyWhenAsked: Bool = true,
        keepAwake: Bool = false,
        expandsWork: Bool = false,
        showsHelperSessions: Bool = false,
        grokPath: String = ""
    ) {
        self.sidebarHidden = sidebarHidden
        self.sidebarWidth = DeskPreferences.clampWidth(sidebarWidth)
        self.collapsedProjects = collapsedProjects
        self.fontSize = DeskPreferences.clampFontSize(fontSize)
        self.colorMode = colorMode
        self.proseFont = proseFont
        self.sendsWithCommandReturn = sendsWithCommandReturn
        self.defaultPermissionMode = defaultPermissionMode
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.notifyWhenDone = notifyWhenDone
        self.notifyWhenAsked = notifyWhenAsked
        self.keepAwake = keepAwake
        self.expandsWork = expandsWork
        self.showsHelperSessions = showsHelperSessions
        self.grokPath = grokPath
    }

    public static func clampWidth(_ value: Double) -> Double {
        min(maximumWidth, max(minimumWidth, value.isFinite ? value : defaultWidth))
    }

    public static func clampFontSize(_ value: Double) -> Double {
        min(maximumFontSize, max(minimumFontSize, value.isFinite ? value : defaultFontSize))
    }

    public func appearance(systemIsDark: Bool) -> DeskAppearance {
        switch colorMode {
        case .light:
            return .light
        case .dark:
            return .dark
        case .system:
            return systemIsDark ? .dark : .light
        }
    }

    /// A copy with one or more settings changed.
    public func with(_ change: (inout DeskPreferences) -> Void) -> DeskPreferences {
        var copy = self
        change(&copy)
        return copy.clamped()
    }

    public func togglingSidebar() -> DeskPreferences {
        with { $0.sidebarHidden.toggle() }
    }

    public func settingWidth(_ value: Double) -> DeskPreferences {
        with { $0.sidebarWidth = value }
    }

    public func settingFontSize(_ value: Double) -> DeskPreferences {
        with { $0.fontSize = value }
    }

    public func settingColorMode(_ mode: ColorMode) -> DeskPreferences {
        with { $0.colorMode = mode }
    }

    public func settingProseFont(_ font: ProseFont) -> DeskPreferences {
        with { $0.proseFont = font }
    }

    public func togglingCollapsed(_ directory: String) -> DeskPreferences {
        with { copy in
            if let index = copy.collapsedProjects.firstIndex(of: directory) {
                copy.collapsedProjects.remove(at: index)
            } else {
                copy.collapsedProjects.append(directory)
            }
        }
    }

    public func isCollapsed(_ directory: String) -> Bool {
        collapsedProjects.contains(directory)
    }

    public static func filter(_ projects: [Project], query: String) -> [Project] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return projects }
        return projects.compactMap { project in
            if matches(project.name, needle) || matches(project.directory, needle) {
                return project
            }
            let sessions = project.sessions.filter { matches($0.title, needle) }
            guard !sessions.isEmpty else { return nil }
            return Project(directory: project.directory, encodedName: project.encodedName, sessions: sessions)
        }
    }

    public static func load(grokHome: URL) -> DeskPreferences {
        let url = fileURL(grokHome: grokHome)
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(DeskPreferences.self, from: data) else {
            return DeskPreferences()
        }
        return stored.clamped()
    }

    /// True when the settings file may be written: it is not there, it is
    /// there and is settings, or it is there, is not settings, and a copy of
    /// it has just been kept. A file that cannot be opened, or cannot be
    /// copied aside, is left as it is.
    static func mayWrite(to url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard let data = try? Data(contentsOf: url) else { return false }
        if data.isEmpty || (try? JSONDecoder().decode(DeskPreferences.self, from: data)) != nil { return true }
        let copy = url.deletingPathExtension().appendingPathExtension("unreadable.json")
        return RecoveryCopy.keep(data, as: copy) != nil
    }

    private enum CodingKeys: String, CodingKey {
        case sidebarHidden
        case sidebarWidth
        case collapsedProjects
        case fontSize
        case colorMode
        case proseFont
        case sendsWithCommandReturn
        case defaultPermissionMode
        case defaultModel
        case defaultEffort
        case notifyWhenDone
        case notifyWhenAsked
        case keepAwake
        case expandsWork
        case showsHelperSessions
        case grokPath
    }

    /// Every key is optional on disk, so a file written by an older build still loads.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? container.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        sidebarHidden = value(.sidebarHidden, false)
        sidebarWidth = Self.clampWidth(value(.sidebarWidth, Self.defaultWidth))
        collapsedProjects = value(.collapsedProjects, [])
        fontSize = Self.clampFontSize(value(.fontSize, Self.defaultFontSize))
        colorMode = value(.colorMode, .system)
        proseFont = value(.proseFont, .serif)
        sendsWithCommandReturn = value(.sendsWithCommandReturn, false)
        defaultPermissionMode = value(.defaultPermissionMode, "")
        defaultModel = value(.defaultModel, "")
        defaultEffort = value(.defaultEffort, "")
        notifyWhenDone = value(.notifyWhenDone, true)
        notifyWhenAsked = value(.notifyWhenAsked, true)
        keepAwake = value(.keepAwake, false)
        expandsWork = value(.expandsWork, false)
        showsHelperSessions = value(.showsHelperSessions, false)
        grokPath = value(.grokPath, "")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sidebarHidden, forKey: .sidebarHidden)
        try container.encode(sidebarWidth, forKey: .sidebarWidth)
        try container.encode(collapsedProjects, forKey: .collapsedProjects)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(colorMode, forKey: .colorMode)
        try container.encode(proseFont, forKey: .proseFont)
        try container.encode(sendsWithCommandReturn, forKey: .sendsWithCommandReturn)
        try container.encode(defaultPermissionMode, forKey: .defaultPermissionMode)
        try container.encode(defaultModel, forKey: .defaultModel)
        try container.encode(defaultEffort, forKey: .defaultEffort)
        try container.encode(notifyWhenDone, forKey: .notifyWhenDone)
        try container.encode(notifyWhenAsked, forKey: .notifyWhenAsked)
        try container.encode(keepAwake, forKey: .keepAwake)
        try container.encode(expandsWork, forKey: .expandsWork)
        try container.encode(showsHelperSessions, forKey: .showsHelperSessions)
        try container.encode(grokPath, forKey: .grokPath)
    }

    public func save(grokHome: URL) {
        let url = Self.fileURL(grokHome: grokHome)
        // A settings file that cannot be read is never written over unless a
        // copy of it has been kept first.
        guard Self.mayWrite(to: url) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(clamped()) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func clamped() -> DeskPreferences {
        var copy = self
        copy.sidebarWidth = Self.clampWidth(sidebarWidth)
        copy.fontSize = Self.clampFontSize(fontSize)
        return copy
    }

    private static func fileURL(grokHome: URL) -> URL {
        grokHome
            .appendingPathComponent("grok-desk", isDirectory: true)
            .appendingPathComponent("preferences.json")
    }

    private static func matches(_ text: String, _ needle: String) -> Bool {
        text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
