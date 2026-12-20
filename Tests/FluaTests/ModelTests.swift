import Foundation

@main struct ModelTests {
    static func batteryPowerTests() {
        let battery: [String: Any] = ["Type": "InternalBattery", "Is Present": true,
                                      "Current Capacity": 20, "Max Capacity": 100]
        let snapshot = BatteryPower.fromSources([battery], onBattery: true, lowPower: true)
        precondition(snapshot.hasInternalBattery && snapshot.percentage == 20)
        var policy = PlaybackPolicy(pauseOnBattery: true, pauseOnLowPower: true,
                                    pauseOnLowBattery: true, lowPowerThreshold: 20, pauseOnFullscreen: true)
        precondition(snapshot.pauseReason(for: policy) == .onBattery)
        policy.pauseOnBattery = false
        precondition(snapshot.pauseReason(for: policy) == .lowPower)
        policy.pauseOnLowPower = false
        precondition(snapshot.pauseReason(for: policy) == .lowBattery(20))
        policy.lowPowerThreshold = 19
        precondition(snapshot.pauseReason(for: policy) == nil)
        policy.lowPowerThreshold = 200
        let ac = BatteryPower.fromSources([battery], onBattery: false, lowPower: false)
        precondition(ac.pauseReason(for: policy) == nil)
        let absent = BatteryPower.fromSources([["Type": "InternalBattery", "Is Present": false]], onBattery: true, lowPower: false)
        precondition(!absent.hasInternalBattery && absent.percentage == nil && absent.pauseReason(for: policy) == nil)
        let malformed = BatteryPower.fromSources([battery, ["Type": "InternalBattery", "Is Present": true,
                                                           "Current Capacity": true, "Max Capacity": 100]],
                                                 onBattery: true, lowPower: false)
        precondition(malformed.hasInternalBattery && malformed.percentage == nil && malformed.pauseReason(for: policy) == nil)
        let external = BatteryPower.fromSources([["Type": "UPS", "Is Present": true,
                                                  "Current Capacity": 10, "Max Capacity": 100]],
                                                onBattery: true, lowPower: false)
        precondition(!external.hasInternalBattery && external.percentage == nil)
    }

    static func builtInSceneCatalogTests() {
        let expected = ["aurora", "cosmos", "ocean", "ember", "ink", "dunes", "contour", "opal", "pelagic", "lanterns", "rain"]
        let initial = LibraryState.initial
        precondition(initial.wallpapers.map(\.id) == expected, "initial library scene catalog order changed")
        let expectedColors = ["ink": "Neutral", "dunes": "Orange", "contour": "Green", "opal": "Neutral",
                              "pelagic": "Cyan", "lanterns": "Orange", "rain": "Blue"]
        let newScenes = initial.wallpapers.filter { expectedColors[$0.id] != nil }
        precondition(newScenes.count == expectedColors.count)
        for scene in newScenes {
            precondition(scene.color == expectedColors[scene.id], "scene color is not recognized: \(scene.id)")
            precondition(initial.isPlayable(scene), "built-in scene is not playable: \(scene.id)")
        }
        let descriptors = providerCatalog(from: initial).items.filter { expectedColors[$0.id] != nil }
        precondition(descriptors.count == expectedColors.count)
        precondition(descriptors.allSatisfy { $0.file.isEmpty && initial.isPlayable(initial.item($0.id)!) },
                     "built-in scene provider descriptors must be playable and file-free")

        var legacy = LibraryState.initial
        legacy.wallpapers.removeAll { ["ink", "dunes", "contour", "opal", "pelagic", "lanterns", "rain", "cosmos"].contains($0.id) }
        legacy.wallpapers[0].title = "My edited aurora"
        legacy.wallpapers[0].favorite = true
        let encoder = JSONEncoder()
        let data = try! encoder.encode(legacy)
        var object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        object.removeValue(forKey: "builtInSceneCatalogVersion")
        let legacyData = try! JSONSerialization.data(withJSONObject: object)
        let upgraded = try! JSONDecoder().decode(LibraryState.self, from: legacyData)
        precondition(Set(upgraded.wallpapers.map(\.id)).isSuperset(of: Set(expected).subtracting(["cosmos"])),
                     "version 0 library did not receive both catalog additions")
        precondition(upgraded.item("cosmos") == nil, "upgrade resurrected a deleted original scene")
        precondition(upgraded.item("aurora")?.title == "My edited aurora" && upgraded.item("aurora")?.favorite == true,
                     "upgrade discarded user edits")

        var versionOne = LibraryState.initial
        versionOne.wallpapers.removeAll { ["pelagic", "lanterns", "rain", "cosmos", "ink"].contains($0.id) }
        var versionOneObject = try! JSONSerialization.jsonObject(with: encoder.encode(versionOne)) as! [String: Any]
        versionOneObject["builtInSceneCatalogVersion"] = 1
        let versionOneData = try! JSONSerialization.data(withJSONObject: versionOneObject)
        let versionOneUpgrade = try! JSONDecoder().decode(LibraryState.self, from: versionOneData)
        precondition(Set(versionOneUpgrade.wallpapers.map(\.id)).isSuperset(of: ["pelagic", "lanterns", "rain"])
                     && versionOneUpgrade.item("cosmos") == nil && versionOneUpgrade.item("ink") == nil, "version 1 upgrade added the new scenes or restored an old deletion incorrectly")

        for (id, version) in [("ink", 0), ("pelagic", 1)] {
            var collision = LibraryState.initial
            collision.wallpapers.removeAll { ["ink", "dunes", "contour", "opal", "pelagic", "lanterns", "rain"].contains($0.id) }
            let customScene = Wallpaper(id: id, title: "My imported artwork", kind: "image", file: "custom.png")
            collision.wallpapers.append(customScene)
            var collisionObject = try! JSONSerialization.jsonObject(with: encoder.encode(collision)) as! [String: Any]
            collisionObject["builtInSceneCatalogVersion"] = version
            let collisionData = try! JSONSerialization.data(withJSONObject: collisionObject)
            let collisionUpgrade = try! JSONDecoder().decode(LibraryState.self, from: collisionData)
            precondition(collisionUpgrade.wallpapers.filter { $0.id == id }.count == 1
                         && collisionUpgrade.item(id) == customScene, "upgrade duplicated or replaced a colliding user ID")
        }

        var deleted = upgraded
        deleted.wallpapers.removeAll { $0.id == "ink" }
        let roundTrip = try! JSONDecoder().decode(LibraryState.self, from: encoder.encode(deleted))
        precondition(!roundTrip.wallpapers.contains { $0.id == "ink" }, "saved scene deletion was resurrected")
        var currentVersionDeleted = LibraryState.initial
        currentVersionDeleted.wallpapers.removeAll { $0.id == "rain" }
        let currentVersionRoundTrip = try! JSONDecoder().decode(LibraryState.self, from: encoder.encode(currentVersionDeleted))
        precondition(!currentVersionRoundTrip.wallpapers.contains { $0.id == "rain" }, "current-version scene deletion was resurrected")
    }

    static func builtInPlaylistTests() throws {
        let initial = LibraryState.initial
        let preset = Playlist(id: "after-dark", name: "After Dark", items: ["cosmos", "pelagic", "lanterns", "rain"])
        precondition(initial.playlist(preset.id) == preset)
        precondition(initial.browsing(section: "playlist:after-dark").map(\.id) == preset.items)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var legacy = initial
        legacy.playlists = [Playlist(id: "ambient", name: "My mornings", items: ["ocean"], interval: 300, shuffle: false)]
        legacy.wallpapers.removeAll { $0.id == "cosmos" || $0.id == "rain" }
        legacy.wallpapers.append(Wallpaper(id: "rain", title: "My rain", kind: "image", file: "rain.png"))
        var fixture = try JSONSerialization.jsonObject(with: encoder.encode(legacy)) as! [String: Any]
        fixture["builtInSceneCatalogVersion"] = 2
        var upgraded = try decoder.decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: fixture))
        precondition(upgraded.playlists.dropLast().elementsEqual(legacy.playlists))
        precondition(upgraded.playlist(preset.id)?.items == ["pelagic", "lanterns"])
        precondition(upgraded.wallpapers == legacy.wallpapers)

        upgraded.removePlaylist(preset.id)
        let reopened = try decoder.decode(LibraryState.self, from: encoder.encode(upgraded))
        precondition(reopened.playlists == legacy.playlists, "upgrade restored a deleted playlist")

        let custom = Playlist(id: preset.id, name: "My nights", items: ["ocean"])
        fixture["playlists"] = try JSONSerialization.jsonObject(with: encoder.encode(legacy.playlists + [custom]))
        let collision = try decoder.decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: fixture))
        precondition(collision.playlists == legacy.playlists + [custom])

        legacy.wallpapers.removeAll { preset.items.contains($0.id) }
        fixture["wallpapers"] = try JSONSerialization.jsonObject(with: encoder.encode(legacy.wallpapers))
        fixture["playlists"] = try JSONSerialization.jsonObject(with: encoder.encode(legacy.playlists))
        let empty = try decoder.decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: fixture))
        precondition(empty.playlists == legacy.playlists, "upgrade added an empty playlist")
    }

    static func playlistTargetTests() {
        let start = Date(timeIntervalSince1970: 1_000)
        let due = start.addingTimeInterval(60)
        var state = LibraryState.initial
        state.shuffle = false
        state.playlists[0].interval = 60
        for id in ["stopped", "active", "not-due", "disconnected"] {
            state.assign("aurora", display: id, playlistID: "ambient", now: id == "not-due" ? due : start)
            state.assign("ember", display: id, surface: .lockScreen)
        }
        var single = LibraryState.initial
        single.shuffle = false
        single.playlists[0].interval = 60
        single.assign("aurora", display: "single", playlistID: "ambient", now: start)
        let singleBeforeNotDue = single.displays["single"]
        precondition(single.advance(display: "single", now: due.addingTimeInterval(-1)) == nil)
        precondition(single.displays["single"] == singleBeforeNotDue, "not-due advancement changed the assignment")
        precondition(single.advance(display: "single", now: due)?.id == "ocean", "due advancement did not select the next wallpaper")
        let stopped = state.displays["stopped"]
        let disconnected = state.displays["disconnected"]
        let notDue = state.displays["not-due"]
        let lock = state.displays["active"]?.lockScreen
        let changes = state.advancePlaylists(displayIDs: ["stopped", "active", "not-due"], targetDisplayIDs: ["stopped", "active", "not-due"],
                                             stoppedDisplayIDs: ["stopped"], surfaces: WallpaperSurface.allCases,
                                             mirrored: false, now: due, force: false, backwards: false)
        precondition(changes == ["active": [.desktop]], "automatic apply must target only the display/surface that advanced")
        precondition(state.displays["stopped"] == stopped)
        precondition(state.displays["not-due"] == notDue)
        precondition(state.displays["disconnected"] == disconnected)
        precondition(state.displays["active"]?.desktop.wallpaperID == "ocean")
        precondition(state.displays["active"]?.lockScreen == lock)
        precondition(state.advancePlaylists(displayIDs: ["active"], targetDisplayIDs: [], stoppedDisplayIDs: [],
                                            surfaces: [.desktop], mirrored: false, now: due, force: true, backwards: false).isEmpty)

        state.assign("aurora", display: "active", surface: .lockScreen, playlistID: "ambient", now: start)
        let desktop = state.displays["active"]?.desktop
        let manual = state.advancePlaylists(displayIDs: ["active", "stopped"], targetDisplayIDs: ["active"],
                                            stoppedDisplayIDs: [], surfaces: [.lockScreen], mirrored: false,
                                            now: due, force: true, backwards: false)
        precondition(manual == ["active": [.lockScreen]])
        precondition(state.displays["active"]?.lockScreen?.wallpaperID == "ocean")
        precondition(state.displays["active"]?.desktop == desktop)
        precondition(state.displays["stopped"] == stopped)
        _ = state.advancePlaylists(displayIDs: ["active"], targetDisplayIDs: ["active"], stoppedDisplayIDs: [],
                                   surfaces: [.lockScreen], mirrored: false, now: due, force: true, backwards: true)
        precondition(state.displays["active"]?.lockScreen?.wallpaperID == "aurora")

        state.setSurfacesLinked(true, display: "active")
        let linked = state.advancePlaylists(displayIDs: ["active"], targetDisplayIDs: ["active"], stoppedDisplayIDs: [],
                                            surfaces: WallpaperSurface.allCases, mirrored: false,
                                            now: due.addingTimeInterval(60), force: false, backwards: false)
        precondition(Set(linked.keys) == ["active"])
        precondition(state.displays["active"]?.desktop.wallpaperID == "cosmos", "linked surfaces advanced more than once")
        precondition(state.displays["active"]?.lockScreen == state.displays["active"]?.desktop)

        var mirrored = LibraryState.initial
        mirrored.shuffle = false
        mirrored.playlists[0].interval = 60
        for id in ["A", "B", "stopped"] {
            mirrored.assign("aurora", display: id, playlistID: "ambient", now: start)
            mirrored.assign(id == "A" ? "ember" : "cosmos", display: id, surface: .lockScreen)
        }
        let lockA = mirrored.displays["A"]?.lockScreen
        let lockB = mirrored.displays["B"]?.lockScreen
        let stoppedMirrored = mirrored.displays["stopped"]
        let mirroredChanges = mirrored.advancePlaylists(displayIDs: ["A", "B", "stopped"], targetDisplayIDs: ["A", "B", "stopped"],
                                                        stoppedDisplayIDs: ["stopped"], surfaces: WallpaperSurface.allCases,
                                                        mirrored: true, now: due, force: false, backwards: false)
        precondition(mirroredChanges == ["A": [.desktop], "B": [.desktop]])
        precondition(mirrored.displays["A"]?.desktop.wallpaperID == "ocean")
        precondition(mirrored.displays["A"]?.desktop == mirrored.displays["B"]?.desktop)
        precondition(mirrored.displays["A"]?.lockScreen == lockA && mirrored.displays["B"]?.lockScreen == lockB)
        precondition(mirrored.displays["stopped"] == stoppedMirrored)
        mirrored.blockedTags = ["nature", "water", "stars", "warm"]
        let beforeBlocked = mirrored.displays
        precondition(mirrored.advancePlaylists(displayIDs: ["A", "B"], targetDisplayIDs: ["A", "B"], stoppedDisplayIDs: [],
                                               surfaces: WallpaperSurface.allCases, mirrored: true,
                                               now: due, force: true, backwards: false).isEmpty)
        precondition(mirrored.displays == beforeBlocked)
        print("PASS: playlist batches target only advanced connected displays and surfaces; stopped, not-due and independent choices survive")
    }

    static func main() throws {
        batteryPowerTests()
        builtInSceneCatalogTests()
        try builtInPlaylistTests()
        playlistTargetTests()
        var blockedPlaylist = LibraryState.initial
        blockedPlaylist.shuffle = false
        blockedPlaylist.blockedTags = ["nature"]
        let savedPlaylist = blockedPlaylist.playlists[0]
        precondition(blockedPlaylist.playableItems(in: savedPlaylist).map(\.id) == ["ocean", "cosmos", "ember"])
        precondition(blockedPlaylist.playlists[0] == savedPlaylist)
        precondition(blockedPlaylist.assign(blockedPlaylist.playableItems(in: savedPlaylist)[0].id,
                                            display: "playlist-test", playlistID: "ambient"))
        precondition(blockedPlaylist.displays["playlist-test"]?.desktop.wallpaperID == "ocean")
        precondition(blockedPlaylist.advance(display: "playlist-test", force: true)?.id == "cosmos")
        precondition(blockedPlaylist.advance(display: "playlist-test", force: true, backwards: true)?.id == "ocean")
        blockedPlaylist.shuffle = true
        for _ in 0..<25 {
            let old = blockedPlaylist.displays["playlist-test"]?.desktop.wallpaperID
            let next = blockedPlaylist.advance(display: "playlist-test", force: true)
            precondition(next.map { blockedPlaylist.isPlayable($0) } == true && next?.id != old)
        }
        var newlyBlockedCurrent = LibraryState.initial
        newlyBlockedCurrent.shuffle = false
        newlyBlockedCurrent.assign("aurora", display: "blocked-current", playlistID: "ambient")
        newlyBlockedCurrent.blockedTags = ["nature"]
        precondition(newlyBlockedCurrent.advance(display: "blocked-current", force: true)?.id == "ocean")
        blockedPlaylist.blockedTags = ["nature", "space", "stars", "blue", "water", "calm", "warm", "abstract", "orange", "ink", "mountains", "rice paper", "desert", "dunes", "terracotta", "topographic", "jade", "map", "lines", "op art", "monochrome", "stripes", "jellyfish", "ocean", "bioluminescence", "lanterns", "night sky", "paper", "rain", "city", "night", "neon"]
        let assignmentBeforeBlockedAdvance = blockedPlaylist.displays["playlist-test"]
        precondition(blockedPlaylist.advance(display: "playlist-test", force: true) == nil)
        precondition(blockedPlaylist.displays["playlist-test"] == assignmentBeforeBlockedAdvance)
        precondition(blockedPlaylist.playlists[0] == savedPlaylist)
        precondition(providerCatalog(from: blockedPlaylist).items.isEmpty)
        var eligibilityParity = LibraryState.initial
        eligibilityParity.blockedTags = ["nature"]
        eligibilityParity.wallpapers.append(contentsOf: [
            Wallpaper(id: "unsupported", title: "Unsupported", kind: "unsupported"),
            Wallpaper(id: "malformed", title: "Malformed", kind: "image", file: "../outside.png"),
            Wallpaper(id: "missing-file", title: "Missing file", kind: "video"),
            Wallpaper(id: "valid-file", title: "Valid file", kind: "image", file: "inside.png")
        ])
        eligibilityParity.playlists[0].items.append(contentsOf: ["unsupported", "malformed", "missing-file", "valid-file"])
        let playlistEligibility = Set(eligibilityParity.playableItems(in: eligibilityParity.playlists[0]).map(\.id))
        let descriptorEligibility = Set(providerCatalog(from: eligibilityParity).items.map(\.id))
        precondition(playlistEligibility == Set(eligibilityParity.playlists[0].items).intersection(descriptorEligibility))
        print("PASS: blocked playlist items are skipped in order and history without changing saved playlists")

        var live = LibraryState.initial
        live.displayMode = "perDisplay"
        let initialTime = Date(timeIntervalSince1970: 10)
        live.assign("aurora", display: "first", playlistID: "ambient", now: initialTime)
        live.assign("ember", display: "second")
        var configuration = ConfigurationDraft()
        configuration.changes.append(.surfaceMode(.still, displays: ["first"], surface: .lockScreen))
        live.shuffle = false
        _ = live.advance(display: "first", now: Date(timeIntervalSince1970: 20), force: true)
        let advanced = live.displays["first"]!.desktop
        let preview = configuration.applying(to: live)
        precondition(preview.displays["first"]?.desktop == advanced, "draft preview rewound playlist progress")
        precondition(preview.displays["first"]?.lockScreen?.mode == .still)
        live.removePlaylist("ambient")
        precondition(configuration.applying(to: live).displays["first"]?.desktop.playlistID == nil)
        live.remove("ocean")
        let removedPreview = configuration.applying(to: live)
        precondition(removedPreview.displays["first"]?.desktop.wallpaperID == nil, "draft restored a removed wallpaper")
        precondition(removedPreview.displays["second"] == live.displays["second"])

        live.assign("cosmos", display: "first")
        configuration.changes.append(.displayMode("mirrored", displays: ["first", "second"], preferredSource: "first"))
        live.assign("ember", display: "first", now: Date(timeIntervalSince1970: 30))
        let mirrored = configuration.applying(to: live)
        precondition(mirrored.displays["second"] == mirrored.displays["first"])
        precondition(mirrored.displays["second"]?.desktop == live.displays["first"]?.desktop)
        configuration.changes.append(.surfacesLinked(true, displays: ["first", "second"]))
        configuration.changes.append(.surfaceMode(.still, displays: ["first", "second"], surface: .lockScreen))
        configuration.changes.append(.surfacesLinked(false, displays: ["first", "second"]))
        configuration.changes.append(.surfaceMode(.animated, displays: ["first", "second"], surface: .lockScreen))
        let unlinked = configuration.applying(to: live)
        precondition(unlinked.displays["first"]?.desktop.mode == .still)
        precondition(unlinked.displays["first"]?.lockScreen?.mode == .animated)
        precondition(unlinked.displays["first"]?.surfacesLinked == false)
        print("PASS: configuration drafts preserve live assignments, removal, playlist progress, mirroring, and edit order")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FluaTests-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let support = dir.appendingPathComponent("ApplicationSupport", isDirectory: true)
        let fm = FileManager.default
        let fresh = LibraryPaths.resolve(applicationSupport: support)
        precondition(fresh == support.appendingPathComponent("Flua", isDirectory: true))
        precondition(LibraryPaths.isIsolatedVerificationRoot(dir.appendingPathComponent("verification"), applicationSupport: support))
        let absentSupport = dir.appendingPathComponent("CaseSupport", isDirectory: true)
        try fm.createDirectory(at: absentSupport, withIntermediateDirectories: true)
        let caseVariant = URL(fileURLWithPath: absentSupport.path.replacingOccurrences(of: "CaseSupport", with: "casesupport") + "/flua", isDirectory: true)
        precondition(!LibraryPaths.isIsolatedVerificationRoot(caseVariant, applicationSupport: absentSupport))
        precondition(!LibraryPaths.isIsolatedVerificationRoot(fresh, applicationSupport: support))
        precondition(!LibraryPaths.isIsolatedVerificationRoot(fresh.appendingPathComponent("nested"), applicationSupport: support))
        precondition(!LibraryPaths.isIsolatedVerificationRoot(support, applicationSupport: support))
        for flag in ["--smoke-test", "--startup-smoke", "--preview-smoke", "--scroll-benchmark", "--accessibility-audit"] {
            let invalidArguments = [
                [flag], [flag, "--data-dir"], [flag, "--data-dir", ""], [flag, "--data-dir", "--other-flag"],
                [flag, "--data-dir", fresh.path], [flag, "--data-dir", fresh.appendingPathComponent("nested").path],
                [flag, "--data-dir", support.path]
            ]
            for arguments in invalidArguments {
                do {
                    _ = try LibraryPaths.launchConfiguration(arguments: arguments, applicationSupport: support)
                    preconditionFailure("Verification accepted an absent or overlapping data directory: \(arguments)")
                } catch {
                    precondition(error.localizedDescription.contains("--data-dir"))
                }
            }
            let isolated = dir.appendingPathComponent("verification")
            let launch = try LibraryPaths.launchConfiguration(arguments: [flag, "--data-dir", isolated.path], applicationSupport: support)
            precondition(launch.root.path == isolated.path && !launch.systemPlaybackEnabled)
            precondition(!fm.fileExists(atPath: isolated.path))
        }
        let ordinaryLaunch = try LibraryPaths.launchConfiguration(arguments: [], applicationSupport: support)
        precondition(ordinaryLaunch.root == fresh && ordinaryLaunch.systemPlaybackEnabled)
        precondition(!fm.fileExists(atPath: support.path))
        print("PASS: verification launch arguments reject unsafe roots before library access and disable native playback")

        let unrelated = support.appendingPathComponent("OtherLibrary", isDirectory: true)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: true)
        let original = Data("unrelated-library".utf8)
        try original.write(to: unrelated.appendingPathComponent("library.json"))
        precondition(LibraryPaths.resolve(applicationSupport: support) == fresh)
        precondition(!fm.fileExists(atPath: fresh.path))
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        let alias = dir.appendingPathComponent("library-alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: fresh)
        precondition(!LibraryPaths.isIsolatedVerificationRoot(alias, applicationSupport: support))
        do {
            _ = try LibraryPaths.launchConfiguration(arguments: ["--preview-smoke", "--data-dir", alias.path], applicationSupport: support)
            preconditionFailure("Preview verification accepted a symlink into the protected library")
        } catch {
            precondition(error.localizedDescription.contains("must not overlap"))
        }
        let current = Data("flua-library".utf8)
        try current.write(to: fresh.appendingPathComponent("library.json"))
        precondition(LibraryPaths.resolve(applicationSupport: support) == fresh)
        let bound = dir.appendingPathComponent("mock-library/catalog.json")
        precondition(LibraryPaths.resolve(applicationSupport: support, boundCatalog: bound).path == bound.deletingLastPathComponent().path)
        precondition(LibraryPaths.resolve(applicationSupport: support, boundCatalog: dir.appendingPathComponent("mock-library/other.json")) == fresh)
        precondition(LibraryPaths.resolve(applicationSupport: support, boundCatalog: nil) == fresh)
        precondition(!fm.fileExists(atPath: bound.deletingLastPathComponent().path))
        let retained = try Data(contentsOf: fresh.appendingPathComponent("library.json"))
        let unrelatedData = try Data(contentsOf: unrelated.appendingPathComponent("library.json"))
        precondition(retained == current && unrelatedData == original)
        print("PASS: library path resolution preserves existing data and leaves unrelated directories untouched")
        let disk = try LibraryDisk(root: dir)
        var state = try disk.load()
        precondition(state.wallpapers.count == 11)
        precondition(state.displayMode == "mirrored")
        precondition(state.accentColor == nil)
        precondition(state.nativePlayback.isEmpty)
        precondition(state.nativeCleanupDisplays.isEmpty)
        var nativeState = state
        nativeState.nativePlayback = ["active": true, "stopped": false, "disconnected": true]
        nativeState.nativeCleanupDisplays = ["removed-display"]
        try disk.save(nativeState)
        let nativeRoundTrip = try disk.load()
        precondition(nativeRoundTrip.nativePlayback == nativeState.nativePlayback)
        precondition(nativeRoundTrip.nativeCleanupDisplays == nativeState.nativeCleanupDisplays)
        precondition(nativeRoundTrip.nativeRestorationDisplays(connected: ["active", "stopped", "legacy"]) == ["active"])
        precondition(nativeRoundTrip.nativeRestorationDisplays(connected: ["active", "disconnected", "stopped", "legacy"], previouslyConnected: ["active"]) == ["disconnected"])
        precondition(nativeRoundTrip.nativeRestorationDisplays(connected: ["active"], previouslyConnected: ["active"]) == [])
        precondition(nativeRoundTrip.nativeRestorationDisplays(connected: [], previouslyConnected: ["active"]) == [])
        var activeNativeDisplays = nativeRoundTrip
        activeNativeDisplays.nativePlayback = ["active": true, "second": true, "stopped": false]
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: ["stopped"], connected: ["active", "second", "stopped"], mirrored: false) == [])
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: ["active"], connected: ["active", "second", "stopped"], mirrored: false) == ["active"])
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: ["stopped"], connected: ["active", "second", "stopped"], mirrored: true) == ["active", "second"])
        let connected = ["active", "second", "stopped", "removed-display"]
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: ["active", "disconnected"], connected: connected, mirrored: false) == ["active", "removed-display"])
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: [], connected: connected, mirrored: false) == ["removed-display"])
        precondition(activeNativeDisplays.nativeAssignmentRefreshDisplays(changed: [], connected: connected, mirrored: true).isEmpty)
        precondition(activeNativeDisplays.nativeApplicationDisplays(targeted: ["stopped"], connected: ["active", "second", "stopped"]) == ["active", "second", "stopped"])
        var nativeAssignments = LibraryState.initial
        nativeAssignments.assign("aurora", display: "active")
        nativeAssignments.assign("ocean", display: "active", surface: .lockScreen)
        nativeAssignments.assign("ember", display: "other")
        var changedNativeAssignments = nativeAssignments
        changedNativeAssignments.setMode(.still, display: "active", surface: .lockScreen)
        changedNativeAssignments.assign("cosmos", display: "other")
        precondition(changedNativeAssignments.nativeAssignmentChanges(from: nativeAssignments.displays, displays: ["active", "other", "missing"]) == ["active", "other"])
        var metadataOnlyNativeAssignment = nativeAssignments
        metadataOnlyNativeAssignment.assign("aurora", display: "active", now: Date(timeIntervalSince1970: 42))
        precondition(metadataOnlyNativeAssignment.nativeAssignmentChanges(from: nativeAssignments.displays, displays: ["active"]).isEmpty)
        var removedNativeAssignment = nativeAssignments
        removedNativeAssignment.remove("ocean")
        precondition(removedNativeAssignment.nativeAssignmentChanges(from: nativeAssignments.displays, displays: ["active"]) == ["active"])
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(nativeState)) as! [String: Any]
        legacy.removeValue(forKey: "nativePlayback")
        legacy.removeValue(forKey: "nativeCleanupDisplays")
        let legacyNativeState = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(legacyNativeState.nativePlayback.isEmpty && legacyNativeState.nativeCleanupDisplays.isEmpty
            && legacyNativeState.wallpapers == state.wallpapers)
        print("PASS: native playback and cleanup intent persist and default safely for legacy libraries")

        precondition(state.theme == nil)
        var themeState = state
        for theme in ["light", "dark"] {
            themeState.theme = theme
            try disk.save(themeState)
            let restoredTheme = try disk.load()
            precondition(restoredTheme.theme == theme && restoredTheme.wallpapers == state.wallpapers)
        }
        themeState.theme = nil
        let systemThemeData = try JSONEncoder().encode(themeState)
        let systemThemeJSON = try JSONSerialization.jsonObject(with: systemThemeData) as! [String: Any]
        precondition(systemThemeJSON["theme"] == nil)
        let legacyTheme = try JSONDecoder().decode(LibraryState.self, from: systemThemeData)
        precondition(legacyTheme.theme == nil && legacyTheme.wallpapers == state.wallpapers)
        try disk.save(state)
        print("PASS: light and dark themes persist and missing preferences follow the system")

        var accentState = state
        accentState.accentColor = "Purple"
        try disk.save(accentState)
        let restoredAccent = try disk.load()
        precondition(restoredAccent.accentColor == "Purple" && restoredAccent.wallpapers == state.wallpapers)
        accentState.accentColor = nil
        let systemAccentData = try JSONEncoder().encode(accentState)
        let systemAccentJSON = try JSONSerialization.jsonObject(with: systemAccentData) as! [String: Any]
        precondition(systemAccentJSON["accentColor"] == nil)
        let legacyAccent = try JSONDecoder().decode(LibraryState.self, from: systemAccentData)
        precondition(legacyAccent.accentColor == nil && legacyAccent.wallpapers == state.wallpapers)
        try disk.save(state)
        print("PASS: accent preference persists and missing preferences follow the system")
        var presence = LibraryState.initial
        precondition(presence.showsMenuBar && presence.hidesDockIcon == false)
        let defaultJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(presence)) as! [String: Any]
        precondition(defaultJSON["showInMenuBar"] == nil && defaultJSON["hideFromDock"] == nil)
        presence.setHidesDockIcon(true)
        precondition(presence.hidesDockIcon)
        let savedPresence = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(presence))
        precondition(savedPresence.hidesDockIcon && savedPresence.showsMenuBar && savedPresence.wallpapers == presence.wallpapers)
        presence.setShowsMenuBar(false)
        precondition(presence.showsMenuBar == false && presence.hidesDockIcon == false && presence.hideFromDock == nil)
        presence.setHidesDockIcon(true)
        precondition(presence.hidesDockIcon == false)
        var inconsistent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(LibraryState.initial)) as! [String: Any]
        inconsistent["showInMenuBar"] = false
        inconsistent["hideFromDock"] = true
        let rejected = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: inconsistent))
        precondition(rejected.showsMenuBar == false && rejected.hidesDockIcon == false && rejected.hideFromDock == nil)
        inconsistent.removeValue(forKey: "showInMenuBar")
        inconsistent.removeValue(forKey: "hideFromDock")
        let legacyPresence = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: inconsistent))
        precondition(legacyPresence.showsMenuBar && legacyPresence.hidesDockIcon == false)
        print("PASS: dock hiding requires the menu bar icon and legacy libraries keep both defaults")
        precondition(LibraryState.initial.showWindowOnStartup)
        var startup = LibraryState.initial
        startup.showWindowOnStartup = false
        try disk.save(startup)
        let savedStartup = try disk.load()
        precondition(!savedStartup.showWindowOnStartup && savedStartup.wallpapers == startup.wallpapers)
        startup.showWindowOnStartup = true
        let restoredStartup = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(startup))
        precondition(restoredStartup.showWindowOnStartup)
        var legacyStartup = try JSONSerialization.jsonObject(with: JSONEncoder().encode(startup)) as! [String: Any]
        legacyStartup.removeValue(forKey: "showWindowOnStartup")
        let restoredLegacyStartup = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: legacyStartup))
        precondition(restoredLegacyStartup.showWindowOnStartup && restoredLegacyStartup.wallpapers == startup.wallpapers)
        try disk.save(state)
        print("PASS: startup window preference persists and legacy libraries show the window")
        precondition(legacyPresence.lowPowerThreshold == 20)
        precondition(LibraryState.initial.pauseOnLowPower == true)
        precondition(LibraryState.initial.lowPowerThreshold == 20)
        precondition(LibraryState.initial.interval == 3600)
        precondition(LibraryState.initial.shuffle == true)
        var lowPowerTestState = presence
        lowPowerTestState.lowPowerThreshold = 30
        let encodedLP = try JSONEncoder().encode(lowPowerTestState)
        let decodedLP = try JSONDecoder().decode(LibraryState.self, from: encodedLP)
        precondition(decodedLP.lowPowerThreshold == 30)
        precondition(!LibraryState.initial.pauseOnBattery && !LibraryState.initial.pauseOnLowBattery)
        precondition(LibraryState.initial.batteryPauseTip == nil)
        for tip in [BatteryPauseTip.offered, .dismissed] {
            var state = LibraryState.initial
            state.batteryPauseTip = tip
            let restored = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
            precondition(restored.batteryPauseTip == tip)
        }
        for lowPower in [false, true] {
            for lowBattery in [false, true] {
                var independent = LibraryState.initial
                independent.pauseOnLowPower = lowPower
                independent.pauseOnLowBattery = lowBattery
                let restored = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(independent))
                precondition(restored.pauseOnLowPower == lowPower && restored.pauseOnLowBattery == lowBattery)
                let policy = providerCatalog(from: restored).playbackPolicy!
                precondition(policy.pauseOnLowPower == lowPower && policy.pauseOnLowBattery == lowBattery)
                var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(independent)) as! [String: Any]
                legacy.removeValue(forKey: "pauseOnLowBattery")
                let migrated = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: legacy))
                precondition(migrated.pauseOnLowBattery == lowPower)
                var legacyPolicy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as! [String: Any]
                legacyPolicy.removeValue(forKey: "pauseOnLowBattery")
                let migratedPolicy = try JSONDecoder().decode(PlaybackPolicy.self, from: JSONSerialization.data(withJSONObject: legacyPolicy))
                precondition(migratedPolicy.pauseOnLowBattery == lowPower)
            }
        }
        print("PASS: low power and low battery preferences persist independently and preserve legacy behavior")
        precondition(resolvedDisplayMode(nil) == "perDisplay")
        var legacyState = state
        legacyState.displayMode = nil
        let restoredLegacyState = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(legacyState))
        precondition(restoredLegacyState.displayMode == nil && resolvedDisplayMode(restoredLegacyState.displayMode) == "perDisplay")
        state.displays["display-A"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "aurora", playlistID: "ambient", changedAt: Date(timeIntervalSince1970: 0)))
        state.shuffle = false
        precondition(state.advance(display: "display-A", now: Date(timeIntervalSince1970: 3599)) == nil)
        precondition(state.advance(display: "display-A", now: Date(timeIntervalSince1970: 3600))?.id == "ocean")
        precondition(state.advance(display: "display-A", now: Date(timeIntervalSince1970: 3601)) == nil)
        state.shuffle = true
        state.playlists[0].interval = 86_400
        state.playlists[0].shuffle = false
        state.displays["display-A"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "aurora", playlistID: "ambient", changedAt: Date(timeIntervalSince1970: 10_000)))
        precondition(state.advance(display: "display-A", now: Date(timeIntervalSince1970: 10_000 + 86_399)) == nil)
        precondition(state.advance(display: "display-A", now: Date(timeIntervalSince1970: 10_000 + 86_400))?.id == "ocean")
        state.playlists[0].interval = nil
        state.playlists[0].shuffle = nil
        state.shuffle = false
        state.displays["display-A"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "aurora", playlistID: "ambient"))
        var tvPrimary = state
        tvPrimary.assign("ocean", display: "TV")
        for remaining in [["display-A", "TV"], ["TV", "display-A"], ["display-A"]] {
            var restored = tvPrimary
            _ = restored.synchronizeMirrored(displayIDs: remaining, preferredSource: "TV")
            precondition(restored.displays["display-A"] == tvPrimary.displays["TV"])
        }
        let mirroredAssignment = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "ocean", playlistID: "ambient", index: 1,
                                                   changedAt: Date(timeIntervalSince1970: 2_000), history: ["aurora"]))
        state.displays["display-B"] = mirroredAssignment
        precondition(state.synchronizeMirrored(displayIDs: ["display-A", "display-B", "display-C"], preferredSource: "display-B")?.id == "ocean")
        precondition(state.displays["display-A"] == mirroredAssignment && state.displays["display-B"] == mirroredAssignment && state.displays["display-C"] == mirroredAssignment)
        precondition(state.advanceMirrored(displayIDs: ["display-A", "display-B", "display-C"], force: true)?.id == "cosmos")
        precondition(state.displays["display-A"] == state.displays["display-B"] && state.displays["display-B"] == state.displays["display-C"])
        state.shuffle = true
        for _ in 0..<100 {
            let old = state.displays["display-A"]?.desktop.wallpaperID
            let next = state.advance(display: "display-A", force: true)
            precondition(next != nil && next?.id != old)
            precondition(state.advance(display: "display-A", force: true, backwards: true)?.id == old)
        }
        let oldSchema = Data("{\"id\":\"old\",\"title\":\"Old scene\",\"kind\":\"video\",\"tags\":\"\",\"favorite\":false,\"speed\":1,\"volume\":0,\"dimming\":0,\"fit\":false}".utf8)
        let oldWallpaper = try JSONDecoder().decode(Wallpaper.self, from: oldSchema)
        precondition(oldWallpaper.videoEdit == nil && oldWallpaper.metadata == nil && oldWallpaper.sourceAttribution == nil)
        precondition(oldWallpaper.originalCatalogItemID == nil)
        // Regression: older persisted catalogs carrying `volume` still decode; the dropped field is not re-published.
        let reencoded = String(data: try JSONEncoder().encode(oldWallpaper), encoding: .utf8)!
        precondition(!reencoded.contains("volume"))
        var attributedWallpaper = oldWallpaper
        attributedWallpaper.sourceAttribution = WallpaperSourceAttribution(
            catalogItemID: "nasa-third-stage-firing", sourceName: "NASA SVS",
            sourceURL: "https://svs.gsfc.nasa.gov/12729/", creator: "NASA/JHUAPL",
            licenseName: "Public domain", licenseURL: "https://svs.gsfc.nasa.gov/help/",
            modificationNotice: "Preview excerpt resized for Flua.")
        let savedAttribution = try JSONDecoder().decode(Wallpaper.self, from: JSONEncoder().encode(attributedWallpaper)).sourceAttribution
        var originalDownload = attributedWallpaper
        originalDownload.originalCatalogItemID = "original-download-id"
        let restoredDownload = try JSONDecoder().decode(Wallpaper.self, from: JSONEncoder().encode(originalDownload))
        precondition(restoredDownload.originalCatalogItemID == "original-download-id"
            && restoredDownload.sourceAttribution == savedAttribution)
        precondition(savedAttribution == attributedWallpaper.sourceAttribution)
        precondition(savedAttribution?.isValid == true)
        var archivedSourceAttribution = attributedWallpaper
        archivedSourceAttribution.sourceAttribution = WallpaperSourceAttribution(
            catalogItemID: "wikimediaCommons:12", sourceName: "Wikimedia Commons",
            sourceURL: "https://commons.wikimedia.org/wiki/File:Landscape.webm", creator: "Kevinpcarter",
            licenseName: "CC BY-SA 3.0", licenseURL: "https://creativecommons.org/licenses/by-sa/3.0/",
            modificationNotice: "Downloaded as a server-generated QuickTime transcode.")
        let restoredArchivedAttribution = try JSONDecoder().decode(
            Wallpaper.self, from: JSONEncoder().encode(archivedSourceAttribution)).sourceAttribution
        precondition(restoredArchivedAttribution == archivedSourceAttribution.sourceAttribution,
                     "Removing a Discover source must not discard existing attribution records")
        var unsafeAttribution = attributedWallpaper.sourceAttribution!
        unsafeAttribution.licenseURL = "javascript:alert(1)"
        precondition(!unsafeAttribution.isValid)
        unsafeAttribution.licenseURL = "https://creativecommons.org/licenses/by/4.0/"
        unsafeAttribution.modificationNotice = String(repeating: "a", count: WallpaperSourceAttribution.maximumModificationNoticeCount)
        precondition(unsafeAttribution.isValid, "valid long attribution must survive package export notices")
        unsafeAttribution.modificationNotice?.append(" \(WallpaperSourceAttribution.videoExportNotice)")
        precondition(unsafeAttribution.isValid, "video export notices must fit without truncating the original attribution")
        let oldEdit = try JSONDecoder().decode(VideoEdit.self, from: Data("{\"start\":0.25,\"end\":0.75,\"thumbnail\":0.5,\"includeAudio\":true,\"quality\":\"medium\"}".utf8))
        precondition(oldEdit == VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.5, quality: "medium"))
        let reencodedEdit = try JSONEncoder().encode(oldEdit)
        precondition(!String(decoding: reencodedEdit, as: UTF8.self).contains("includeAudio"))
        state.displays["display-A"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "aurora"))
        state.displays["display-B"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "ember"))
        state.remove("ember")
        precondition(state.displays["display-B"] == nil)
        precondition(state.playlists.allSatisfy { !$0.items.contains("ember") })
        let activeID = state.displays["display-A"]!.desktop.wallpaperID!
        state.remove(activeID)
        precondition(state.displays["display-A"] == nil)
        state.displayMode = "perDisplay"
        try disk.save(state)
        let restored = try disk.load()
        precondition(restored.wallpapers == state.wallpapers && restored.playlists == state.playlists && restored.displays == state.displays && restored.displayMode == "perDisplay")
        precondition(disk.url(for: Wallpaper(title: "bad", kind: "video", file: "../../secret")) == nil)
        precondition(disk.url(for: Wallpaper(title: "good", kind: "video", file: "clip.mp4"))!.deletingLastPathComponent() == disk.assets)
        // Numeric entry validation: valid entries apply, invalid/out-of-range preserve the current value.
        var (applied, text) = applyNumericEntry(draft: "1.5", current: 1.0, range: 0.25...2, parse: { Double($0) }, format: { String(format: "%.2f", $0) })
        precondition(applied == 1.5 && text == "1.50")
        (applied, text) = applyNumericEntry(draft: "50", current: 0.3, range: 0...0.85, parse: { Double($0).map { $0 / 100 } }, format: { "\(Int($0 * 100))%" })
        precondition(applied == 0.5 && text == "50%")
        (applied, text) = applyNumericEntry(draft: "90", current: 0.3, range: 0...0.85, parse: { Double($0).map { $0 / 100 } }, format: { "\(Int($0 * 100))%" })
        precondition(applied == 0.3 && text == "30%") // out of range preserved
        (applied, text) = applyNumericEntry(draft: "abc", current: 1.0, range: 0.25...2, parse: { Double($0) }, format: { String(format: "%.2f", $0) })
        precondition(applied == 1.0 && text == "1.00") // unparseable preserved
        (applied, text) = applyNumericEntry(draft: "-1", current: 1.0, range: 0.25...2, parse: { Double($0) }, format: { String(format: "%.2f", $0) })
        precondition(applied == 1.0 && text == "1.00") // below range preserved
        for invalid in ["", " ", "nan", "inf", "-inf", "1e999", "2.01", "0.24", "1.5×"] {
            let result = applyNumericEntry(draft: invalid, current: 1, range: 0.25...2, parse: Double.init, format: { String(format: "%.2f", $0) })
            precondition(result.0 == 1 && result.1 == "1.00")
        }
        for entry in ["0.25", "2", " 1.25\n"] {
            let result = applyNumericEntry(draft: entry, current: 1, range: 0.25...2, parse: Double.init, format: { String(format: "%.2f", $0) })
            precondition(result.0 == Double(entry.trimmingCharacters(in: .whitespacesAndNewlines))!)
        }
        for percent in [0.0, 29, 57, 85, 100, 37.5] {
            let formatted = formatPercentage(percent / 100)
            precondition(Double(formatted) == percent)
            let result = applyNumericEntry(draft: formatted, current: 0.2, range: 0...1, parse: { Double($0).map { $0 / 100 } }, format: formatPercentage)
            precondition(result.0 == percent / 100 && result.1 == formatted)
        }
        for (range, upper) in [(0.0...0.85, "85"), (0.0...1.0, "100")] {
            for entry in ["0", upper] {
                let result = applyNumericEntry(draft: entry, current: 0.2, range: range, parse: { Double($0).map { $0 / 100 } }, format: formatPercentage)
                precondition(result.0 == Double(entry)! / 100)
            }
            let result = applyNumericEntry(draft: "101", current: 0.2, range: range, parse: { Double($0).map { $0 / 100 } }, format: formatPercentage)
            precondition(result.0 == 0.2 && result.1 == "20")
        }
        try surfaceAssignmentTests(disk: disk)
        try browsingTests(disk: disk)
        let invalid = Data("not valid json".utf8)
        try invalid.write(to: disk.manifest)
        do { _ = try disk.load(); preconditionFailure("Corrupt library accepted") } catch LibraryError.invalidLibrary {}
        let preserved = try Data(contentsOf: disk.manifest)
        precondition(preserved == invalid)
        state.playlists = [Playlist(id: "empty", name: "Empty")]
        state.displays["display-C"] = DisplayAssignment(desktop: SurfaceAssignment(playlistID: "empty"))
        precondition(state.advance(display: "display-C", force: true) == nil)
        try stillFrameAndModeTests()
        try catalogTests(dir.appendingPathComponent("catalog-case"))
        print("PASS: global, per-playlist and mirrored scheduling, 100 shuffle transitions, removal cleanup, persistence, path validation, corrupt-library preservation, empty playlists, still frames, provider catalog")
    }
    static func stillFrameAndModeTests() throws {
        precondition(stillFrameTime(edit: nil, duration: nil) == 0)
        precondition(stillFrameTime(edit: VideoEdit(thumbnail: -2), duration: nil) == 0)
        precondition(stillFrameTime(edit: VideoEdit(thumbnail: 1.5), duration: nil) == 1.5)
        let inside = VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.5)
        precondition(stillFrameTime(edit: inside, duration: 1) == 0.5)
        precondition(stillFrameTime(edit: VideoEdit(start: 0.25, end: 0.75, thumbnail: 0), duration: 1) == 0.25)
        precondition(stillFrameTime(edit: VideoEdit(start: 0.25, end: 0.75, thumbnail: 9), duration: 1) == 0.75 - 1.0 / 600)
        precondition(stillFrameTime(edit: VideoEdit(start: 2, end: 1, thumbnail: 0.2), duration: 5) == 0.2)
        precondition(stillFrameTime(edit: VideoEdit(thumbnail: 9), duration: 1) == 1 - 1.0 / 600)
        var library = LibraryState()
        library.wallpapers = [Wallpaper(id: "clip", title: "Clip", kind: "video", file: "clip.mov", videoEdit: inside)]
        precondition(library.assign("clip", display: "A"))
        library.setMode(.still, display: "A", surface: .desktop)
        library.paused = true
        library.paused = false
        let decoded = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(library))
        precondition(decoded.paused == false && decoded.displays["A"]?.desktop.mode == .still && decoded.displays["A"]?.desktop.wallpaperID == "clip")
    }
    static func catalogTests(_ root: URL) throws {
        let disk = try LibraryDisk(root: root)
        precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Stills", isDirectory: true).path))
        var state = LibraryState()
        state.blockedTags = ["hidden"]
        state.pauseOnBattery = true
        state.pauseOnLowPower = true
        state.lowPowerThreshold = 140
        state.pauseOnFullscreen = false
        let playbackPolicy = PlaybackPolicy(pauseOnBattery: true, pauseOnLowPower: true,
                                           lowPowerThreshold: 100, pauseOnFullscreen: false)
        state.wallpapers = [
            Wallpaper(id: "clip", title: "Clip", kind: "video", file: "clip.mov", speed: 1.5, dimming: 0.25, fit: true,
                      videoEdit: VideoEdit(start: 0.25, end: 0.75, thumbnail: 0.5)),
            Wallpaper(id: "pic", title: "Pic", kind: "image", file: "pic.png"),
            Wallpaper(id: "aurora", title: "Northern lights", kind: "aurora", speed: 0.5, dimming: 0.2),
            Wallpaper(id: "escape", title: "Escape", kind: "video", file: "../secret.mov"),
            Wallpaper(id: "hidden-pic", title: "Hidden", kind: "image", file: "hidden.png", tags: "hidden"),
            Wallpaper(id: "ember", title: "Ember", kind: "ember", tags: "hidden"),
            Wallpaper(id: "plugin", title: "Plugin", kind: "plugin"),
            Wallpaper(id: "bad", title: "Bad", kind: "video", file: "bad.mov", videoEdit: VideoEdit(start: 2, end: 1, thumbnail: 0.2))
        ]
        precondition(state.assign("clip", display: "A"))
        state.setMode(.still, display: "A", surface: .desktop)
        precondition(state.assign("clip", display: "B"))
        state.setMode(.still, display: "B", surface: .desktop)
        precondition(state.assign("clip", display: "A", surface: .lockScreen))
        precondition(state.assign("pic", display: "C", surface: .lockScreen))
        state.setMode(.still, display: "C", surface: .lockScreen)
        precondition(state.assign("pic", display: "D"))
        state.setMode(.still, display: "D", surface: .desktop)
        precondition(state.assign("pic", display: "E"))
        state.setMode(.animated, display: "E", surface: .desktop)
        precondition(state.assign("aurora", display: "F"))
        state.setMode(.still, display: "F", surface: .desktop)
        let catalog = providerCatalog(from: state)
        precondition(catalog == ProviderCatalog(items: [
            .init(id: "clip", title: "Clip", kind: "video", file: "Media/clip.mov", fit: "fit", speed: 1.5, dimming: 0.25,
                  trimStart: 0.25, trimEnd: 0.75, still: 0.5, desktop: .still, lockScreen: .animated,
                  playbackPolicy: playbackPolicy),
            .init(id: "pic", title: "Pic", kind: "image", file: "Media/pic.png", fit: "fill", lockScreen: .still,
                  playbackPolicy: playbackPolicy),
            .init(id: "aurora", title: "Northern lights", kind: "aurora", file: "", fit: "fill", speed: 0.5, dimming: 0.2,
                  still: 7, desktop: .still, lockScreen: .animated, playbackPolicy: playbackPolicy),
            .init(id: "bad", title: "Bad", kind: "video", file: "Media/bad.mov", fit: "fill", still: 0.2,
                  playbackPolicy: playbackPolicy)
        ], playbackPolicy: playbackPolicy))
        let catalogJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog)) as! [String: Any]
        let savedPolicy = catalogJSON["playbackPolicy"] as! [String: Any]
        let savedItems = catalogJSON["items"] as! [[String: Any]]
        precondition(savedPolicy["pauseOnBattery"] as? Bool == true)
        precondition(savedPolicy["pauseOnLowPower"] as? Bool == true)
        precondition(savedPolicy["lowPowerThreshold"] as? Int == 100)
        precondition(savedPolicy["pauseOnFullscreen"] as? Bool == false)
        precondition(savedItems.allSatisfy { ($0["playbackPolicy"] as? [String: Any])?["lowPowerThreshold"] as? Int == 100 })
        let legacyCatalog = try JSONDecoder().decode(ProviderCatalog.self, from: Data(#"{"version":1,"items":[{"id":"legacy","title":"Legacy","kind":"image","file":"Media/legacy.png","fit":"fill","speed":1,"dimming":0,"desktop":"animated","lockScreen":"animated"}]}"#.utf8))
        precondition(legacyCatalog.playbackPolicy == nil && legacyCatalog.items.first?.playbackPolicy == nil)
        try disk.save(state)
        let saved = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: disk.catalog))
        precondition(saved == catalog)
        let manifest = try Data(contentsOf: disk.manifest)
        disk.thumbnails = ["clip": "data:image/jpeg;base64,Y2xpcA==", "aurora": "data:image/jpeg;base64,c2NlbmU=",
                           "hidden-pic": "hidden", "removed": "removed"]
        try disk.saveCatalog(state)
        var withThumbnails = catalog
        withThumbnails.items[0].thumbnail = disk.thumbnails["clip"]
        withThumbnails.items[2].thumbnail = disk.thumbnails["aurora"]
        let published = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: disk.catalog))
        let unchangedManifest = try Data(contentsOf: disk.manifest)
        precondition(published == withThumbnails)
        precondition(unchangedManifest == manifest, "Thumbnail publication rewrote library data")
        try disk.save(state)
        let resaved = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: disk.catalog))
        precondition(resaved == withThumbnails)
        try Data("broken".utf8).write(to: disk.manifest)
        do { _ = try disk.load(); preconditionFailure("Corrupt library accepted") } catch LibraryError.invalidLibrary {}
        let preserved = try JSONDecoder().decode(ProviderCatalog.self, from: Data(contentsOf: disk.catalog))
        precondition(preserved == withThumbnails)
    }
    static func surfaceAssignmentTests(disk: LibraryDisk) throws {
        let start = Date(timeIntervalSinceReferenceDate: 42)
        let oldData = Data(#"{"wallpaperID":"ocean","playlistID":"ambient","index":1,"changedAt":42,"history":["aurora","missing"]}"#.utf8)
        let legacy = try JSONDecoder().decode(DisplayAssignment.self, from: oldData)
        precondition(legacy.desktop == SurfaceAssignment(wallpaperID: "ocean", playlistID: "ambient", index: 1,
                                                         changedAt: start, history: ["aurora", "missing"]))
        precondition(legacy.lockScreen == nil && !legacy.surfacesLinked && legacy.desktop.mode == .animated)
        var oldLibrary = try JSONSerialization.jsonObject(with: JSONEncoder().encode(LibraryState.initial)) as! [String: Any]
        oldLibrary["displays"] = ["saved-display-UUID": try JSONSerialization.jsonObject(with: oldData)]
        try JSONSerialization.data(withJSONObject: oldLibrary).write(to: disk.manifest)
        let loadedLegacy = try disk.load()
        precondition(loadedLegacy.displays["saved-display-UUID"] == legacy)

        var state = LibraryState.initial
        state.displays["A"] = DisplayAssignment(
            desktop: SurfaceAssignment(wallpaperID: "ocean", playlistID: "ambient", index: 1,
                                       changedAt: start, history: ["aurora"], mode: .still),
            lockScreen: SurfaceAssignment(wallpaperID: "ember", changedAt: start))
        state.setSurfacesLinked(true, display: "A")
        precondition(state.displays["A"]?.lockScreen == state.displays["A"]?.desktop)
        precondition(state.displays["A"]?.lockScreen?.history == ["aurora"])
        state.assign("cosmos", display: "A", surface: .lockScreen, now: start)
        precondition(state.displays["A"]?.desktop.wallpaperID == "cosmos")
        precondition(state.displays["A"]?.desktop.mode == .still && state.displays["A"]?.surfacesLinked == true)
        state.setMode(.animated, display: "A", surface: .lockScreen)
        precondition(state.displays["A"]?.desktop.mode == .animated && state.displays["A"]?.lockScreen?.mode == .animated)
        let linked = state.displays["A"]!
        state.setSurfacesLinked(false, display: "A")
        precondition(state.displays["A"]?.desktop == linked.desktop && state.displays["A"]?.lockScreen == linked.lockScreen)
        state.assign("ember", display: "A", surface: .lockScreen, now: start)
        state.setMode(.still, display: "A", surface: .lockScreen)
        precondition(state.displays["A"]?.desktop == linked.desktop && state.displays["A"]?.lockScreen?.wallpaperID == "ember")
        precondition(state.displays["A"]?.lockScreen?.mode == .still)
        let unchanged = state.displays
        precondition(!state.assign("missing", display: "A"))
        precondition(!state.assign("aurora", display: "A", playlistID: "missing"))
        precondition(state.displays == unchanged)

        state.playlists.append(Playlist(id: "fast", name: "Fast", items: ["missing", "ember", "cosmos"], interval: 60, shuffle: false))
        state.assign("aurora", display: "A", playlistID: "ambient", now: start)
        state.assign("ember", display: "A", surface: .lockScreen, playlistID: "fast", now: start)
        let desktop = state.displays["A"]!.desktop
        precondition(state.advance(display: "A", surface: .lockScreen, now: start.addingTimeInterval(59)) == nil)
        precondition(state.advance(display: "A", surface: .lockScreen, now: start.addingTimeInterval(60))?.id == "cosmos")
        precondition(state.displays["A"]?.desktop == desktop && state.displays["A"]?.lockScreen?.history == ["ember"])
        precondition(state.displays["A"]?.lockScreen?.mode == .still)
        precondition(state.advance(display: "A", surface: .lockScreen, now: start.addingTimeInterval(61), force: true, backwards: true)?.id == "ember")
        let lockScreen = state.displays["A"]!.lockScreen
        state.shuffle = false
        precondition(state.advance(display: "A", now: start.addingTimeInterval(3599)) == nil)
        precondition(state.advance(display: "A", now: start.addingTimeInterval(3600))?.id == "ocean")
        precondition(state.displays["A"]?.lockScreen == lockScreen)
        state.setSurfacesLinked(true, display: "A")
        precondition(state.advance(display: "A", surface: .lockScreen, now: start.addingTimeInterval(301), force: true)?.id == "cosmos")
        precondition(state.displays["A"]?.desktop == state.displays["A"]?.lockScreen)
        precondition(state.displays["A"]?.desktop.history == ["aurora", "ocean"])
        state.shuffle = true

        state.displays["disconnected-UUID"] = DisplayAssignment(
            desktop: SurfaceAssignment(wallpaperID: "ember", changedAt: start, mode: .still),
            lockScreen: SurfaceAssignment(wallpaperID: "aurora", changedAt: start))
        let disconnected = state.displays["disconnected-UUID"]
        state.displays["B"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "ember", changedAt: start))
        precondition(state.synchronizeMirrored(displayIDs: ["B", "A", "C"], preferredSource: "A")?.id == "cosmos")
        precondition(state.displays["A"] == state.displays["B"] && state.displays["B"] == state.displays["C"])
        precondition(state.displays["B"]?.surfacesLinked == true && state.displays["disconnected-UUID"] == disconnected)
        state.shuffle = false
        precondition(state.advanceMirrored(displayIDs: ["A", "B", "C"], surface: .lockScreen,
                                          now: start.addingTimeInterval(302), force: true)?.id == "ember")
        precondition(state.displays["A"] == state.displays["C"] && state.displays["A"]?.desktop == state.displays["A"]?.lockScreen)
        state.shuffle = true
        state.setSurfacesLinked(false, display: "A")
        state.assign("aurora", display: "A", surface: .lockScreen, now: start)
        state.setMode(.still, display: "A", surface: .lockScreen)
        precondition(state.synchronizeMirrored(displayIDs: ["A", "B", "C"], surface: .lockScreen)?.id == "aurora")
        precondition(state.displays["A"] == state.displays["B"] && state.displays["B"] == state.displays["C"])
        precondition(state.displays["B"]?.surfacesLinked == false && state.displays["B"]?.lockScreen?.mode == .still)

        state.stop(display: "A", now: start)
        precondition(state.displays["A"]?.desktop.wallpaperID == nil && state.displays["A"]?.lockScreen?.wallpaperID == "aurora")
        precondition(state.synchronizeMirrored(displayIDs: ["A", "new-display-UUID"], preferredSource: "A") == nil)
        precondition(state.displays["A"] == state.displays["new-display-UUID"])
        let saved = state.displays
        try disk.save(state)
        state = try disk.load()
        precondition(state.displays == saved && state.displays["disconnected-UUID"] == disconnected)
        precondition(state.synchronizeMirrored(displayIDs: ["disconnected-UUID", "reconnected-UUID"], preferredSource: "disconnected-UUID")?.id == "ember")
        precondition(state.displays["reconnected-UUID"] == disconnected)
        state.stop(display: "A", surface: .lockScreen, now: start)
        precondition(state.displays["A"]?.lockScreen?.wallpaperID == nil && state.displays["A"]?.lockScreen?.mode == .still)
        state.assign("ocean", display: "A", surface: .lockScreen, now: start)
        precondition(state.displays["A"]?.lockScreen?.mode == .still)
        state.setSurfacesLinked(true, display: "B")
        state.stop(display: "B", surface: .lockScreen, now: start)
        precondition(state.displays["B"]?.desktop.wallpaperID == nil && state.displays["B"]?.lockScreen?.wallpaperID == nil)
        precondition(state.displays["B"]?.surfacesLinked == true)

        state = .initial
        state.assign("aurora", display: "A", playlistID: "ambient", now: start)
        state.assign("ember", display: "A", surface: .lockScreen, playlistID: "ambient", now: start)
        state.setMode(.still, display: "A", surface: .lockScreen)
        state.removePlaylist("ambient")
        precondition(state.displays["A"]?.desktop.playlistID == nil && state.displays["A"]?.lockScreen?.playlistID == nil)
        precondition(state.displays["A"]?.desktop.wallpaperID == "aurora" && state.displays["A"]?.lockScreen?.wallpaperID == "ember")
        state.remove("aurora")
        precondition(state.displays["A"]?.desktop.wallpaperID == nil && state.displays["A"]?.lockScreen?.wallpaperID == "ember")
        state.remove("ember")
        precondition(state.displays["A"]?.lockScreen?.wallpaperID == nil && state.displays["A"]?.lockScreen?.mode == .still)
        state = .initial
        state.displays["A"] = DisplayAssignment(
            desktop: SurfaceAssignment(wallpaperID: "ocean", playlistID: "ambient", index: 1,
                                       changedAt: start, history: ["aurora", "ember"]),
            lockScreen: SurfaceAssignment(wallpaperID: "cosmos", changedAt: start, history: ["aurora"]))
        state.remove("aurora")
        precondition(state.displays["A"]?.desktop.index == 0 && state.displays["A"]?.desktop.history == ["ember"])
        precondition(state.displays["A"]?.lockScreen?.history == [])
        state.setSurfacesLinked(true, display: "A")
        state.remove("ocean")
        precondition(state.displays["A"]?.desktop.wallpaperID == nil && state.displays["A"]?.lockScreen?.wallpaperID == nil)

        var malformed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        var nested = malformed["desktop"] as! [String: Any]
        nested["mode"] = "unsupported"
        malformed["desktop"] = nested
        do {
            _ = try JSONDecoder().decode(DisplayAssignment.self, from: JSONSerialization.data(withJSONObject: malformed))
            preconditionFailure("Unknown surface mode accepted")
        } catch is DecodingError {}
        state = .initial
        state.displays["A"] = DisplayAssignment(desktop: SurfaceAssignment(playlistID: "ambient", index: -100, changedAt: start))
        precondition(state.advance(display: "A", now: start, force: true, backwards: true)?.id == "ember")
        print("PASS: legacy surface migration, linked/independent assignments and modes, per-surface playlists/history, mirrored pairs, disconnected display restoration, stopping, removal and persistence")
    }
    static func browsingTests(disk: LibraryDisk) throws {
        precondition(normalizedTags(" Nature, , NATURE, natural, BLUE ") == ["nature", "natural", "blue"])
        var old = LibraryState.initial
        for i in old.wallpapers.indices { old.wallpapers[i].metadata = nil }
        old.wallpapers.append(Wallpaper(id: "legacy", title: "Existing import", kind: "video", file: "retained.mov",
                                       videoEdit: VideoEdit(start: 1, end: 3), metadata: SceneMetadata(details: "Original", category: "Custom")))
        old.playlists[0].items.append("legacy")
        old.displays["saved-display"] = DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "legacy", playlistID: "ambient", index: 4,
                                                         changedAt: Date(timeIntervalSince1970: 1000), history: ["ocean", "aurora"]))
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        object.removeValue(forKey: "blockedTags")
        let legacy = try JSONDecoder().decode(LibraryState.self, from: JSONSerialization.data(withJSONObject: object))
        precondition(legacy.blockedTags.isEmpty && legacy.wallpapers == old.wallpapers && legacy.playlists == old.playlists && legacy.displays == old.displays)
        let date = Date(timeIntervalSince1970: 123456)
        var state = LibraryState()
        let video = Wallpaper(id: "video", title: "A video", kind: "video", file: "source.mp4", tags: "Nature, ocean", favorite: true,
                              videoEdit: VideoEdit(start: 2, end: 7), metadata: SceneMetadata(category: "Nature", color: "Blue", motion: "Low"),
                              mediaFacts: MediaFacts(width: 3840, height: 2160, bytes: 1234, sourceDuration: 10), dateAdded: date)
        let image = Wallpaper(id: "image", title: "B image", kind: "image", file: "image.png", tags: "natural, red",
                              metadata: SceneMetadata(category: "Abstract", color: "Red", motion: "High"), mediaFacts: MediaFacts(width: 2560, height: 1080))
        let unknown = Wallpaper(id: "unknown", title: "C unknown", kind: "ocean", tags: " Nature, RED ")
        state.wallpapers = [video, image, unknown]
        state.playlists = [Playlist(id: "ordered", name: "Order", items: ["unknown", "image", "video"])]
        state.displays = ["display": DisplayAssignment(desktop: SurfaceAssignment(wallpaperID: "video", playlistID: "ordered", index: 2, history: ["image"]))]
        var filter = LibraryFilter()
        precondition(state.browsing(section: "all", sort: "recent").first?.id == "video")
        filter.source = "builtin"
        precondition(filter.activeCount == 1)
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["unknown"])
        filter.source = "imported"
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["video", "image"])
        precondition(state.browsing(section: "all", query: "image", filter: filter).map(\.id) == ["image"])
        state.wallpapers.reverse()
        precondition(state.browsing(section: "all").map(\.id) == ["video", "image", "unknown"])
        precondition(state.browsing(section: "favorites", filter: filter).map(\.id) == ["video"])
        state.wallpapers.reverse()
        filter = LibraryFilter()
        filter.tags = ["nature"]
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["video", "unknown"])
        filter.colors = ["Blue", "Unknown"]
        filter.categories = ["nature", "Unknown"]
        filter.motions = ["Low", "Unknown"]
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["video", "unknown"])
        filter.resolutions = ["4K+"]
        filter.aspects = ["Standard"]
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["video"])
        precondition(state.browsing(section: "all", query: "missing", filter: filter).isEmpty)
        filter.kind = "still"
        precondition(state.browsing(section: "all", filter: filter).isEmpty)
        filter = LibraryFilter()
        precondition(filter.activeCount == 0)
        precondition(state.browsing(section: "all", filter: filter).count == 3)
        precondition(state.browsing(section: "favorites").map(\.id) == ["video"])
        precondition(state.browsing(section: "imports").map(\.id) == ["video", "image"])
        precondition(state.browsing(section: "playlist:ordered", sort: "favorites").map(\.id) == ["unknown", "image", "video"])
        filter.tags = ["red", "OCEAN"]
        precondition(state.browsing(section: "all", filter: filter).count == 3)
        filter = LibraryFilter()
        filter.resolutions = ["Unknown"]
        filter.aspects = ["Unknown"]
        filter.colors = ["Unknown"]
        filter.motions = ["Unknown"]
        precondition(state.browsing(section: "all", filter: filter).map(\.id) == ["unknown"])
        precondition(video.editedDuration == 5 && image.editedDuration == nil)
        var invalidVideo = video
        invalidVideo.videoEdit?.start = 11
        precondition(invalidVideo.editedDuration == nil)
        for (width, height, resolution, aspect) in [
            (1279, 720, "Below 720p", "Standard"), (1280, 720, "720p", "Standard"),
            (1920, 1080, "1080p", "Standard"), (2560, 1440, "1440p", "Standard"),
            (2160, 3840, "4K+", "Portrait"), (3840, 1080, "1080p", "Ultrawide"),
            (100, 100, "Below 720p", "Square"), (200, 100, "Below 720p", "Ultrawide")
        ] {
            let facts = MediaFacts(width: width, height: height)
            precondition(facts.resolution == resolution && facts.aspect == aspect)
        }
        precondition(MediaFacts(width: -1, height: 100).resolution == "Unknown")
        precondition(MediaFacts().aspect == "Unknown")
        precondition(classifiedColor(red: 1, green: 0, blue: 0) == "Red")
        precondition(classifiedColor(red: 0, green: 0, blue: 1) == "Blue")
        precondition(classifiedColor(red: 0, green: 1, blue: 0) == "Green")
        precondition(classifiedColor(red: 0.5, green: 0.5, blue: 0.5) == "Neutral")
        state.blockedTags = [" NATURE ", "nature", "red"]
        for section in ["discover", "browse", "all", "favorites", "imports", "playlist:ordered"] {
            precondition(state.browsing(section: section).isEmpty)
        }
        let assignments = state.displays, playlists = state.playlists
        try disk.save(state)
        var restored = try disk.load()
        precondition(restored.blockedTags == ["nature", "red"] && restored.wallpapers == state.wallpapers)
        precondition(restored.displays == assignments && restored.playlists == playlists)
        restored.blockedTags = []
        precondition(restored.browsing(section: "playlist:ordered").map(\.id) == ["unknown", "image", "video"])
        precondition(restored.item("video")?.dateAdded == date && restored.item("video")?.mediaFacts?.sourceDuration == 10)
        print("PASS: legacy metadata and blocked tags, media facts roundtrip, filter combinations/Unknown/reset, exact tags, buckets, color classification, playlist order, blocking and unblocking without assignment changes")
    }

}
