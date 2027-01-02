import Foundation

struct Config {
    var source: SourceConfig
    var destination: DestinationConfig
    var exclude: ExcludeConfig
    var retention: RetentionConfig
    var protection: ProtectionConfig = ProtectionConfig()
    var databases: DatabaseConfig = DatabaseConfig()
    var coverage: CoverageConfig = CoverageConfig()
    var applications: ApplicationsConfig = ApplicationsConfig()
    var performance: PerformanceConfig = PerformanceConfig()
    /// Encrypted store on the backup disk (4.1). Empty = plain folder (3.x setups).
    var encryption: EncryptionConfig = EncryptionConfig()
    /// User-defined restore topics; they extend (and can override) the built-in ones.
    var topics: [String: [String]] = [:]
    /// Public websites to copy (`[website.<name>]`), in file order. Empty = the feature does nothing.
    var websites: [WebsiteConfig] = []

    static var defaultPath: URL {
        URL(fileURLWithPath: AppIdentity.configDir + "/config.toml")
    }

    static func load(from url: URL) throws -> Config {
        let content = try String(contentsOf: url, encoding: .utf8)
        return try parseTOML(content)
    }

    /// A plain backup uses today's saved choices; only picker confirmation replaces them.
    static func forBackup(from url: URL = defaultPath, selectedPaths: [String]? = nil,
                          includeRightsManagedFiles: Bool? = nil) throws -> Config {
        var config = try load(from: url)
        if let selectedPaths { config.source.paths = selectedPaths }
        if let includeRightsManagedFiles {
            config.protection.includeRightsManagedFiles = includeRightsManagedFiles
        }
        return config
    }

    func save(to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var out: [String] = []
        out.append("[source]")
        out.append("paths = [")
        for path in source.paths {
            out.append("    \"\(Self.escape(path))\",")
        }
        out.append("]")
        out.append("")
        out.append("[destination]")
        out.append("path = \"\(Self.escape(destination.path))\"")
        out.append("")
        out.append("[exclude]")
        out.append("patterns = [")
        for pattern in exclude.patterns {
            out.append("    \"\(Self.escape(pattern))\",")
        }
        out.append("]")
        out.append("")
        out.append("[retention]")
        out.append("hourly = \(retention.hourly)")
        out.append("daily = \(retention.daily)")
        out.append("weekly = \(retention.weekly)")
        out.append("monthly = \(retention.monthly)")
        out.append("max_gb = \(retention.maxGB)")
        out.append("min_days = \(retention.minDays)")
        out.append("")
        if let setup = encryption.setup {
            out.append("[encryption]")
            out.append("container = \"\(Self.escape(setup.container))\"")
            out.append("volume = \"\(Self.escape(setup.volume))\"")
            if !encryption.share.isEmpty { out.append("share = \"\(Self.escape(encryption.share))\"") }
            out.append("")
        }
        if let compress = performance.compress {
            out.append("[performance]")
            out.append("compress = \(compress)")
            out.append("")
        }
        out.append("[protection]")
        out.append("include_rights_managed_files = \(protection.includeRightsManagedFiles)")
        out.append("include_cloud_storage = \(protection.includeCloudStorage)")
        out.append("")
        out.append("[applications]")
        out.append("capture = \(applications.capture)")
        out.append("exclude_bundle_ids = [")
        for identifier in applications.excludeBundleIDs { out.append("    \"\(Self.escape(identifier))\",") }
        out.append("]")
        out.append("")
        out.append("[databases]")
        out.append("sqlite = [")
        for path in databases.sqlite { out.append("    \"\(Self.escape(path))\",") }
        out.append("]")
        out.append("postgres = [")
        for name in databases.postgres { out.append("    \"\(Self.escape(name))\",") }
        out.append("]")
        out.append("postgres_cluster_incremental = \(databases.postgresClusterIncremental)")
        out.append("")
        out.append("[coverage]")
        out.append("auto_include = \(coverage.autoInclude)")
        out.append("ignore = [")
        for path in coverage.ignore { out.append("    \"\(Self.escape(path))\",") }
        out.append("]")
        out.append("ignore_apps = [")
        for app in coverage.ignoreApps { out.append("    \"\(Self.escape(app))\",") }
        out.append("]")
        out.append("")
        if !topics.isEmpty {
            out.append("[topics]")
            for name in topics.keys.sorted() {
                out.append("\"\(Self.escape(name))\" = [")
                for path in topics[name] ?? [] { out.append("    \"\(Self.escape(path))\",") }
                out.append("]")
            }
            out.append("")
        }
        for website in websites {
            out.append("[\(Self.websitePrefix)\(website.name)]")
            out.append("url = \"\(Self.escape(website.url))\"")
            out.append("rate = \(website.rate)")
            out.append("schedule = \"\(Self.escape(website.schedule))\"")
            out.append("enabled = \(website.enabled)")
            out.append("robots = \"\(Self.escape(website.robots))\"")
            out.append("")
        }

        let data = out.joined(separator: "\n").data(using: .utf8)!
        try data.write(to: url, options: [.atomic])
        // Set config permissions to 0600 (owner-only)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func parseTOML(_ content: String) throws -> Config {
        var config = Config(
            source: SourceConfig(paths: []),
            destination: DestinationConfig(path: ""),
            exclude: ExcludeConfig(patterns: []),
            retention: RetentionConfig()
        )

        var currentSection = ""
        var arrayState: (section: String, key: String, values: [String])?

        for rawLine in content.components(separatedBy: .newlines) {
            let line = stripComment(from: rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            if var state = arrayState {
                if let closeIdx = line.firstIndex(of: "]") {
                    let beforeClose = String(line[..<closeIdx])
                    state.values.append(contentsOf: parseArrayItems(from: beforeClose))
                    assign(section: state.section, key: state.key, values: state.values, to: &config)
                    arrayState = nil
                } else {
                    state.values.append(contentsOf: parseArrayItems(from: line))
                    arrayState = state
                }
                continue
            }

            if line.hasPrefix("["), line.hasSuffix("]"), !line.hasPrefix("[[") {
                currentSection = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                // A section with only defaults still names a site.
                if currentSection.hasPrefix(websitePrefix) { updateWebsite(currentSection, in: &config) { _ in } }
                continue
            }

            guard let eqIndex = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)

            if value.hasPrefix("[") {
                let afterOpen = String(value.dropFirst())
                if let closeIndex = afterOpen.firstIndex(of: "]") {
                    let inner = String(afterOpen[..<closeIndex])
                    let values = parseArrayItems(from: inner)
                    assign(section: currentSection, key: key, values: values, to: &config)
                } else {
                    let initial = parseArrayItems(from: afterOpen)
                    arrayState = (section: currentSection, key: key, values: initial)
                }
                continue
            }

            if let str = parseQuotedString(value) {
                assign(section: currentSection, key: key, stringValue: str, to: &config)
            } else if let boolValue = parseBool(value) {
                assign(section: currentSection, key: key, boolValue: boolValue, to: &config)
            } else if let intValue = UInt32(value) {
                assign(section: currentSection, key: key, intValue: intValue, to: &config)
            } else if let number = Double(value), number.isFinite {
                assignWebsite(section: currentSection, key: key, number: number, to: &config)
            }
        }

        // Migrate old format: if paths is empty but we got a legacy "path" + "extra_paths"
        if config.source.paths.isEmpty, let legacy = config.source.legacyPath {
            config.source.paths = [legacy] + config.source.legacyExtraPaths
            config.source.legacyPath = nil
            config.source.legacyExtraPaths = []
        }

        return config
    }

    private static let websitePrefix = "website."

    private static func updateWebsite(_ section: String, in config: inout Config, _ change: (inout WebsiteConfig) -> Void) {
        let name = String(section.dropFirst(websitePrefix.count))
        if let index = config.websites.firstIndex(where: { $0.name == name }) {
            change(&config.websites[index])
        } else {
            var website = WebsiteConfig(name: name)
            change(&website)
            config.websites.append(website)
        }
    }

    private static func assignWebsite(section: String, key: String, number: Double, to config: inout Config) {
        guard section.hasPrefix(websitePrefix), key == "rate" else { return }
        updateWebsite(section, in: &config) { $0.rate = number }
    }

    private static func assign(section: String, key: String, stringValue: String, to config: inout Config) {
        if section.hasPrefix(websitePrefix) {
            updateWebsite(section, in: &config) {
                switch key {
                case "url": $0.url = stringValue
                case "schedule": $0.schedule = stringValue
                case "robots": $0.robots = stringValue
                default: break
                }
            }
            return
        }
        switch "\(section).\(key)" {
        case "source.path": config.source.legacyPath = stringValue
        case "destination.path": config.destination.path = stringValue
        case "encryption.container": config.encryption.container = stringValue
        case "encryption.volume": config.encryption.volume = stringValue
        case "encryption.share": config.encryption.share = stringValue
        default: break
        }
    }

    private static func assign(section: String, key: String, intValue: UInt32, to config: inout Config) {
        assignWebsite(section: section, key: key, number: Double(intValue), to: &config)
        switch "\(section).\(key)" {
        case "retention.hourly": config.retention.hourly = intValue
        case "retention.daily": config.retention.daily = intValue
        case "retention.weekly": config.retention.weekly = intValue
        case "retention.monthly": config.retention.monthly = intValue
        case "retention.max_gb": config.retention.maxGB = intValue
        case "retention.min_days": config.retention.minDays = intValue
        default: break
        }
    }

    private static func assign(section: String, key: String, values: [String], to config: inout Config) {
        if section == "topics" {
            let name = key.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !name.isEmpty { config.topics[name] = values }
            return
        }
        switch "\(section).\(key)" {
        case "source.paths": config.source.paths = values
        case "source.extra_paths": config.source.legacyExtraPaths = values
        case "exclude.patterns": config.exclude.patterns = values
        case "databases.sqlite": config.databases.sqlite = values
        case "databases.postgres": config.databases.postgres = values
        case "coverage.ignore": config.coverage.ignore = values
        case "coverage.ignore_apps": config.coverage.ignoreApps = values
        case "applications.exclude_bundle_ids": config.applications.excludeBundleIDs = values
        default: break
        }
    }

    private static func assign(section: String, key: String, boolValue: Bool, to config: inout Config) {
        if section.hasPrefix(websitePrefix) {
            if key == "enabled" { updateWebsite(section, in: &config) { $0.enabled = boolValue } }
            return
        }
        switch "\(section).\(key)" {
        case "protection.include_rights_managed_files": config.protection.includeRightsManagedFiles = boolValue
        case "protection.include_cloud_storage": config.protection.includeCloudStorage = boolValue
        case "applications.capture": config.applications.capture = boolValue
        case "performance.compress": config.performance.compress = boolValue
        case "coverage.auto_include": config.coverage.autoInclude = boolValue
        case "databases.postgres_cluster_incremental": config.databases.postgresClusterIncremental = boolValue
        default: break
        }
    }

    private static func parseBool(_ value: String) -> Bool? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private static func parseQuotedString(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        return inner
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    private static func parseArrayItems(from input: String) -> [String] {
        var items: [String] = []
        var inQuotes = false
        var escaped = false
        var token = ""
        for char in input {
            if escaped { token.append(char); escaped = false; continue }
            if char == "\\" { escaped = true; token.append(char); continue }
            if char == "\"" {
                inQuotes.toggle()
                token.append(char)
                if !inQuotes, let parsed = parseQuotedString(token) {
                    items.append(parsed)
                    token = ""
                }
                continue
            }
            if inQuotes { token.append(char) }
        }
        return items
    }

    private static func stripComment(from line: String) -> String {
        var out = ""
        var inQuotes = false
        var escaped = false
        for char in line {
            if escaped { out.append(char); escaped = false; continue }
            if char == "\\" { escaped = true; out.append(char); continue }
            if char == "\"" { inQuotes.toggle(); out.append(char); continue }
            if char == "#", !inQuotes { break }
            out.append(char)
        }
        return out
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
}

struct SourceConfig {
    var paths: [String]
    // Legacy migration support
    var legacyPath: String?
    var legacyExtraPaths: [String] = []

    func allExpandedPaths() -> [String] {
        paths.map { ConfigDiscovery.expand($0) }
    }
}

extension Config {
    /// The physical backup disk: the one holding the encrypted store, or the one holding the
    /// backup folder of a plain setup. What the menu names, measures and ejects.
    var diskURL: URL {
        if let setup = encryption.setup { return URL(fileURLWithPath: setup.container).deletingLastPathComponent() }
        return URL(fileURLWithPath: destination.path).deletingLastPathComponent()
    }
}

/// The encrypted store a config writes into: the image on the backup disk and the volume
/// inside it. `destination.path` then points inside the opened volume.
struct EncryptionConfig: Equatable {
    var container: String = ""
    var volume: String = ""
    /// The NAS shared folder holding `container` (`smb://user@host/share`, 4.4); empty for a disk.
    var share: String = ""
    var networkShare: NetworkShare? { share.isEmpty ? nil : NetworkShare(url: share) }
    var setup: EncryptedStore.Setup? {
        container.isEmpty || volume.isEmpty ? nil : EncryptedStore.Setup(container: container, volume: volume)
    }
}

/// Folders the coverage audit must not report (the user said "non mi interessa").
struct CoverageConfig: Equatable {
    var autoInclude = true
    var ignore: [String] = []
    /// Apps of the old Mac the user does not want back: never listed as missing.
    var ignoreApps: [String] = []
}

struct PerformanceConfig: Equatable {
    /// Transparent compression of new copies. Not set: on in an encrypted store, off elsewhere.
    var compress: Bool?
}

struct ApplicationsConfig: Equatable {
    var capture = true
    var excludeBundleIDs: [String] = []
}

struct DestinationConfig {
    var path: String
}

struct ExcludeConfig {
    var patterns: [String]
}

struct RetentionConfig {
    var hourly: UInt32 = 24
    var daily: UInt32 = 30
    var weekly: UInt32 = 52
    var monthly: UInt32 = 0
    /// Most space the backups may use, in GB (0 = no limit, 4.6). Beyond it the oldest go.
    var maxGB: UInt32 = 0
    /// Days never deleted to stay under the limit, whatever the space.
    var minDays: UInt32 = 7
}

/// Missing keys, including older label-based configurations, default to exclusion.
struct ProtectionConfig {
    var includeRightsManagedFiles: Bool = false
    /// OneDrive/Dropbox/Google Drive et al. (~/Library/CloudStorage). Config-only: no UI
    /// checkbox on purpose -- edit config.toml directly to turn this on.
    var includeCloudStorage: Bool = false
}

/// Patterns excluded from every backup by default. Also used by discovery when sizing a
/// candidate directory, so a folder that is only large because of its cache still counts
/// as configuration.
let sqliteFileExcludePatterns = ["*.sqlite", "*.sqlite3", "*.db", "*.db-wal", "*.db-shm"]

let baseExcludePatterns: [String] = [
    // macOS system junk (CCC-recommended)
    ".DS_Store", ".Trash", ".Trashes", ".Spotlight-V100",
    ".fseventsd", ".TemporaryItems", ".VolumeIcon.icns",
    "DocumentRevisions-V100",
    // Git internals (large object store -- repo is re-cloneable)
    ".git/objects", ".git/lfs",
    // Dev build artifacts (regenerable via build/install)
    "node_modules", ".next", ".nuxt", "dist", "build/intermediates",
    "target/debug", "target/release",
    ".build", "DerivedData",
    "__pycache__", ".venv", ".tox", "*.pyc",
    ".cache", "*.tmp", "*.swp",
    // App caches inside backed-up dirs
    "Caches", "GPUCache", "ShaderCache", "Code Cache",
    "CachedData", "CachedExtensions", "CachedExtensionVSIXs",
    // Large binaries
    "*.iso", "*.dmg",
    // AI tool caches (regenerable)
    "embedding-cache.db*", "session-store.db*", "session.db",
    "marketplace-cache", "*.jsonl",
    // Logs
    "*.log",
    // AI models (huge, re-downloadable)
    ".ollama/models", ".lmstudio",
    // VM/container engine disk images (huge, regenerable via start/up -- see scar 2026-09-27:
    // a stopped Colima VM disk went from 20GB to 192GB across snapshots and filled the backup
    // destination because it changes too often for hard-link dedup to help)
    ".colima", ".lima", ".orbstack",
    // Caches, state and runtime data inside otherwise-config directories.
    // Discovery picks the directories; these keep the data out of them.
    "logs", "log", "sessions", "session-state", "session-store",
    "backups", "worktrees", "blobs", "models", "registry", "downloads",
    "language_servers", "shell-snapshots", "crashpad", "tmp", "temp",
    "*-cache", "*-caches", "*-profile", "*-profiles", "*-backups", "*.old", "*.bak",
] + sqliteFileExcludePatterns

/// The full default exclusion set: the patterns above plus the hidden paths discovery
/// refuses to treat as configuration. The second group matters because a folder can be
/// included as a whole source (`~/.local`) while a branch inside it is pure data
/// (`~/.local/share`) — filtering that only during discovery would still let the backup
/// copy it.
let defaultExcludePatterns: [String] =
    baseExcludePatterns + ConfigDiscovery.hiddenDenyPaths.sorted()

func generateDefaultConfig(backupPath: String) -> Config {
    let (discovered, dataExclusions) = ConfigDiscovery.discoverAll()
    var paths: [String] = []
    for item in discovered where !item.sensitive {
        for path in item.paths where !ConfigDiscovery.isForbidden(path) {
            paths.append(path)
        }
    }
    // Always include the backup config itself (for portability)
    paths.append("~/.config/macbackup4dev")

    // Never list a directory and its own children as separate sources
    paths = ConfigDiscovery.pruneRedundant(paths)

    // Repos are discovered individually (~/GitHub/*, ~/Developer/*, ~/Projects/*)

    return Config(
        source: SourceConfig(paths: paths),
        destination: DestinationConfig(path: backupPath),
        exclude: ExcludeConfig(patterns: defaultExcludePatterns + dataExclusions.sorted()),
        retention: RetentionConfig()
    )
}
