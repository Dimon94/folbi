import AppKit
import Combine
import Foundation
import SwiftUI

struct FocusedWorkspaceModelKey: FocusedValueKey {
    typealias Value = WorkspaceModel
}

extension FocusedValues {
    var workspaceModel: WorkspaceModel? {
        get { self[FocusedWorkspaceModelKey.self] }
        set { self[FocusedWorkspaceModelKey.self] = newValue }
    }
}

@MainActor
final class WorkspaceWindowRegistry: ObservableObject {
    static let shared = WorkspaceWindowRegistry()

    private struct Entry {
        weak var model: WorkspaceModel?
        weak var window: NSWindow?
    }

    private var entries: [UUID: Entry] = [:]
    private var orderedIDs: [UUID] = []
    private var hasClaimedLaunchRestoration = false

    @Published private(set) var activeWindowID: UUID?

    var openWorkspaces: [WorkspaceModel] {
        pruneDeallocatedEntries()
        return orderedIDs.compactMap { entries[$0]?.model }
    }

    var activeWorkspace: WorkspaceModel? {
        pruneDeallocatedEntries()
        if let keyWindow = NSApp?.keyWindow ?? NSApp?.mainWindow,
           let matched = entries.values.first(where: { $0.window === keyWindow })?.model {
            return matched
        }
        if let activeWindowID, let model = entries[activeWindowID]?.model {
            return model
        }
        return openWorkspaces.first
    }

    func claimLaunchRestoration() -> Bool {
        if hasClaimedLaunchRestoration {
            return false
        }
        hasClaimedLaunchRestoration = true
        return true
    }

    func register(_ model: WorkspaceModel, window: NSWindow? = nil) {
        pruneDeallocatedEntries()
        let id = model.windowID
        if entries[id] == nil {
            orderedIDs.append(id)
        }
        entries[id] = Entry(model: model, window: window ?? entries[id]?.window)
        if activeWindowID == nil {
            activeWindowID = id
        }
    }

    func attach(window: NSWindow, to model: WorkspaceModel) {
        register(model, window: window)
        if window.isKeyWindow || activeWindowID == nil {
            activeWindowID = model.windowID
        }
    }

    func markActive(_ model: WorkspaceModel, window: NSWindow? = nil) {
        register(model, window: window)
        if activeWindowID != model.windowID {
            activeWindowID = model.windowID
        }
    }

    func unregister(_ model: WorkspaceModel) {
        let id = model.windowID
        entries.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
        if activeWindowID == id {
            activeWindowID = openWorkspaces.last?.windowID
        }
    }

    func isActive(_ model: WorkspaceModel) -> Bool {
        activeWorkspace?.windowID == model.windowID
    }

    func window(for model: WorkspaceModel) -> NSWindow? {
        entries[model.windowID]?.window
    }

    func resetForTesting() {
        entries.removeAll()
        orderedIDs.removeAll()
        activeWindowID = nil
        hasClaimedLaunchRestoration = false
    }

    private func pruneDeallocatedEntries() {
        let deadIDs = entries.compactMap { id, entry in
            entry.model == nil ? id : nil
        }
        guard !deadIDs.isEmpty else { return }
        for id in deadIDs {
            entries.removeValue(forKey: id)
        }
        orderedIDs.removeAll { entries[$0] == nil }
        if let activeWindowID, entries[activeWindowID] == nil {
            self.activeWindowID = orderedIDs.last
        }
    }
}
