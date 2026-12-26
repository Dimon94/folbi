import Foundation

enum WorkspaceSessionPreferences {
    static let restoreSessionAtLaunchKey = "restoreSessionAtLaunch"
    static let defaultRestoreSessionAtLaunch = true

    static func isSessionRestorationEnabled(in userDefaults: UserDefaults) -> Bool {
        guard let value = userDefaults.object(forKey: restoreSessionAtLaunchKey) as? Bool else {
            return defaultRestoreSessionAtLaunch
        }
        return value
    }
}

enum WorkspaceSessionSplitMode: Equatable, Hashable, Sendable, Codable {
    case single
    case splitTabs(secondaryTabPath: String, orientation: SplitOrientation)
    case markdownPreview(orientation: SplitOrientation)

    private enum CodingKeys: String, CodingKey {
        case kind
        case secondaryTabPath
        case orientation
    }

    private enum Kind: String, Codable {
        case single
        case splitTabs
        case markdownPreview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .single:
            self = .single
        case .splitTabs:
            let secondaryTabPath = try container.decode(String.self, forKey: .secondaryTabPath)
            let orientation = try container.decode(SplitOrientation.self, forKey: .orientation)
            self = .splitTabs(secondaryTabPath: secondaryTabPath, orientation: orientation)
        case .markdownPreview:
            let orientation = try container.decode(SplitOrientation.self, forKey: .orientation)
            self = .markdownPreview(orientation: orientation)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .single:
            try container.encode(Kind.single, forKey: .kind)
        case .splitTabs(let secondaryTabPath, let orientation):
            try container.encode(Kind.splitTabs, forKey: .kind)
            try container.encode(secondaryTabPath, forKey: .secondaryTabPath)
            try container.encode(orientation, forKey: .orientation)
        case .markdownPreview(let orientation):
            try container.encode(Kind.markdownPreview, forKey: .kind)
            try container.encode(orientation, forKey: .orientation)
        }
    }
}

struct WorkspaceSessionSnapshot: Equatable, Sendable, Codable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let rootFolderPaths: [String]
    let openTabPaths: [String]
    let primaryTabPath: String?
    let focusedPane: WorkspacePane
    let splitMode: WorkspaceSessionSplitMode
    let splitOrientation: SplitOrientation

    init(
        schemaVersion: Int = WorkspaceSessionSnapshot.currentSchemaVersion,
        rootFolderPaths: [String],
        openTabPaths: [String],
        primaryTabPath: String?,
        focusedPane: WorkspacePane,
        splitMode: WorkspaceSessionSplitMode,
        splitOrientation: SplitOrientation
    ) {
        self.schemaVersion = schemaVersion
        self.rootFolderPaths = rootFolderPaths
        self.openTabPaths = openTabPaths
        self.primaryTabPath = primaryTabPath
        self.focusedPane = focusedPane
        self.splitMode = splitMode
        self.splitOrientation = splitOrientation
    }
}

final class WorkspaceSessionStore: @unchecked Sendable {
    static let shared = WorkspaceSessionStore()

    let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.folbi.workspace-session-store", qos: .utility)

    init(fileURL: URL = WorkspaceSessionStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let baseURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return baseURL
            .appendingPathComponent("Folbi", isDirectory: true)
            .appendingPathComponent("workspace-session.json", isDirectory: false)
    }

    func load() -> WorkspaceSessionSnapshot? {
        ioQueue.sync {
            Self.readSnapshot(from: fileURL)
        }
    }

    func saveAsync(_ snapshot: WorkspaceSessionSnapshot) {
        let targetURL = fileURL
        ioQueue.async {
            try? Self.writeSnapshot(snapshot, to: targetURL)
        }
    }

    @discardableResult
    func saveSync(_ snapshot: WorkspaceSessionSnapshot) -> Bool {
        let targetURL = fileURL
        return ioQueue.sync {
            do {
                try Self.writeSnapshot(snapshot, to: targetURL)
                return true
            } catch {
                return false
            }
        }
    }

    private static func readSnapshot(from url: URL) -> WorkspaceSessionSnapshot? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        guard let snapshot = try? JSONDecoder().decode(WorkspaceSessionSnapshot.self, from: data),
              snapshot.schemaVersion == WorkspaceSessionSnapshot.currentSchemaVersion else {
            return nil
        }
        return snapshot
    }

    private static func writeSnapshot(_ snapshot: WorkspaceSessionSnapshot, to url: URL) throws {
        let directoryURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: url, options: .atomic)
    }
}
