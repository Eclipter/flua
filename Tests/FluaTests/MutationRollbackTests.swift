import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import Dispatch
import AppKit
import Combine
import ImageIO
import UniformTypeIdentifiers

extension Bundle {
    static var module: Bundle { Bundle.main }
}

@main struct MutationRollbackTests {
    @MainActor
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FluaMutationRollback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(root: root, systemPlaybackEnabled: false)
        library.tick?.invalidate()
        try await Task.sleep(for: .milliseconds(250))
        await library.finishCatalogWrites()
        precondition(!library.screens.isEmpty, "assignment rollback tests require one connected display")
        library.state.playlists = [Playlist(id: "rollback", name: "Rollback", items: ["aurora", "ocean"], shuffle: false)]
        library.state.assign("aurora", display: "saved-display", playlistID: "rollback")
        library.state.nativePlayback["saved-display"] = true
        for screen in library.screens {
            let id = displayID(screen)
            library.state.assign("aurora", display: id, playlistID: "rollback")
            library.state.nativePlayback[id] = true
        }
        precondition(library.save())
        await library.finishCatalogWrites()

        library.selection = "aurora"
        library.section = "favorites"
        library.thumbnails["aurora"] = NSImage(size: NSSize(width: 1, height: 1))
        library.disk.thumbnails["aurora"] = "preserve"
        try rejectManifestWrite(library, "wallpaper removal") { library.remove(library.state.item("aurora")!) }
        precondition(library.thumbnails["aurora"] != nil && library.disk.thumbnails["aurora"] == "preserve",
                     "failed removal discarded thumbnail cleanup state")
        precondition(library.selection == "aurora", "failed removal changed selection")
        precondition(library.state.nativeCleanupDisplays.isEmpty, "failed removal kept uncommitted cleanup intent")

        let originalSection = library.section
        try rejectManifestWrite(library, "playlist creation") { library.createPlaylist("New") }
        precondition(library.section == originalSection, "failed playlist creation changed the selected section")
        try rejectManifestWrite(library, "playlist update") { library.updatePlaylist("rollback", interval: 60, shuffle: true) }
        try rejectManifestWrite(library, "playlist duplication") { library.duplicatePlaylist("rollback") }
        precondition(library.section == originalSection, "failed playlist duplication changed the selected section")
        try rejectManifestWrite(library, "playlist membership toggle") { library.toggleInPlaylist("aurora", "rollback") }
        try rejectManifestWrite(library, "playlist reorder") { library.moveInPlaylist("aurora", playlist: "rollback", delta: 1) }
        try rejectManifestWrite(library, "playlist deletion") { library.deletePlaylist("rollback") }
        precondition(library.section == originalSection, "failed playlist deletion changed the selected section")
        try rejectManifestWrite(library, "bulk playlist assignment") { library.addToPlaylist(["cosmos"], playlistID: "rollback") }
        try rejectManifestWrite(library, "playlist pause") { library.togglePlaylistPause() }

        library.selection = "ocean"
        try rejectManifestWrite(library, "wallpaper assignment") { library.applySelected() }
        try rejectManifestWrite(library, "playlist assignment") { library.startPlaylist("rollback") }
        try rejectManifestWrite(library, "playlist advancement") { library.advancePlaylists(force: true) }
        print("PASS: failed removal, playlist and assignment saves roll back in memory, preserve follow-up state, and reload consistently")

        library.state.blockedTags = ["fixture-tag"]
        precondition(library.save())
        library.selection = "aurora"
        library.importNotice = "Undo is available"
        let selectedTag = normalizedTags(library.state.item("aurora")!.tags).first!
        var publishedPreferences = 0
        let observer = library.$state.dropFirst().sink { _ in publishedPreferences += 1 }
        try rejectManifestWrite(library, "blocked tag addition") { library.blockTags(selectedTag) }
        precondition(library.selection == "aurora" && library.importNotice == "Undo is available",
                     "failed tag block changed selection or cleared the import notice")
        try rejectManifestWrite(library, "blocked tag removal") { library.unblockTag("fixture-tag") }
        try rejectManifestWrite(library, "theme") { library.setPreference(\.theme, to: "dark") }
        try rejectManifestWrite(library, "fullscreen pause") { library.setPreference(\.pauseOnFullscreen, to: false) }

        let app = NSApplication.shared
        let policy = app.activationPolicy()
        try rejectManifestWrite(library, "Dock visibility") { library.setHidesDockIcon(true) }
        try rejectManifestWrite(library, "menu bar visibility") { library.setShowsMenuBar(false) }
        precondition(app.activationPolicy() == policy, "failed preference save changed the activation policy")
        precondition(publishedPreferences == 0, "failed preferences were published to the UI")
        observer.cancel()
        print("PASS: failed preference writes preserve published state, selection, import notice and Dock policy")

        let fixtures = [root.appendingPathComponent("one.png"), root.appendingPathComponent("two.png")]
        let image = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        for fixture in fixtures {
            let destination = CGImageDestinationCreateWithURL(fixture as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, nil)
            precondition(CGImageDestinationFinalize(destination))
        }
        await library.importMedia(fixtures, playlistID: "rollback")?.value
        let imported = library.lastImportIDs
        let notice = library.importNotice
        let selection = library.selection
        precondition(imported.count == 2 && notice != nil)
        let media = imported.map { library.disk.url(for: library.state.item($0)!)! }
        for id in imported {
            library.thumbnails[id] = NSImage(size: NSSize(width: 1, height: 1))
            library.disk.thumbnails[id] = "preserve"
        }
        try rejectManifestWrite(library, "multi-item undo import") { library.undoImport() }
        precondition(library.lastImportIDs == imported && library.importNotice == notice && library.selection == selection,
                     "failed Undo Import discarded retry state or changed selection")
        precondition(imported.allSatisfy { library.thumbnails[$0] != nil && library.disk.thumbnails[$0] == "preserve" },
                     "failed Undo Import discarded thumbnails")
        var saves = 0
        library.onChange = { saves += 1 }
        library.undoImport()
        library.onChange = nil
        precondition(saves == 1, "Undo Import must commit once for the whole batch")
        precondition(library.lastImportIDs.isEmpty && library.importNotice == nil)
        let saved = try library.disk.load()
        for id in imported {
            precondition(saved.item(id) == nil && saved.playlist("rollback")?.items.contains(id) == false)
            precondition(library.thumbnails[id] == nil && library.disk.thumbnails[id] == nil)
        }
        precondition((fixtures + media).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        print("PASS: failed multi-item Undo Import retains retry state, and retry removes all entries in one commit")
    }

    @MainActor
    static func rejectManifestWrite(_ library: Library, _ name: String, mutation: () -> Void) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let expectedState = try encoder.encode(library.state)
        let originalManifest = try Data(contentsOf: library.disk.manifest)
        try FileManager.default.removeItem(at: library.disk.manifest)
        try FileManager.default.createDirectory(at: library.disk.manifest, withIntermediateDirectories: false)
        try Data("block".utf8).write(to: library.disk.manifest.appendingPathComponent("blocker"))

        mutation()
        let memoryAfterMutation = try encoder.encode(library.state)
        precondition(memoryAfterMutation == expectedState, "\(name) left memory ahead of the failed manifest commit")

        try FileManager.default.removeItem(at: library.disk.manifest)
        try originalManifest.write(to: library.disk.manifest, options: .atomic)
        let reloaded = try LibraryDisk(root: library.disk.root).load()
        let diskAfterMutation = try encoder.encode(reloaded)
        precondition(diskAfterMutation == expectedState, "\(name) changed the saved manifest after failure")
    }
}
