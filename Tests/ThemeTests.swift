import XCTest
@testable import QuickTerm

final class ThemeTests: XCTestCase {
    func testParseColorsToml() {
        let toml = """
        mode = "dark"
        accent = "#7aa2f7"   # trailing comment
        background = "#1a1b26"
        # whole-line comment
        bright_red = "#ff7a93"
        """
        let parsed = Theme.parseColors(toml: toml)
        XCTAssertFalse(parsed.isLight)
        XCTAssertEqual(parsed.colors["accent"], "#7aa2f7")
        XCTAssertEqual(parsed.colors["background"], "#1a1b26")
        XCTAssertEqual(parsed.colors["bright_red"], "#ff7a93")
        XCTAssertNil(parsed.colors["mode"])
    }

    func testBundledThemesDiscovered() {
        let themes = ThemeManager.discoverThemes()
        XCTAssertGreaterThanOrEqual(themes.count, 20,
                                    "should discover 20+ bundled themes (found \(themes.count))")
        let tokyo = themes.first { $0.name == "tokyo-night" }
        XCTAssertNotNil(tokyo)
        XCTAssertEqual(tokyo?.hex("accent"), "#7aa2f7")
        XCTAssertFalse(tokyo?.isLight ?? true)
        XCTAssertTrue(themes.contains { $0.isLight }, "at least one light theme (mode = light) must ship")
    }

    @MainActor
    func testOverlayExtraFollowsTemplateMapping() throws {
        let manager = ThemeManager()
        guard let tokyo = manager.themes.first(where: { $0.name == "tokyo-night" }) else {
            return XCTFail("tokyo-night theme is missing")
        }
        manager.apply(tokyo)
        let overlay = manager.overlayExtra()
        // The mapping comes from omarchy's ghostty.conf.tpl (the authoritative source for M3).
        XCTAssertTrue(overlay.contains("background = #1a1b26"))
        XCTAssertTrue(overlay.contains("foreground = #a9b1d6"))
        XCTAssertTrue(overlay.contains("cursor-color = #c0caf5"))
        XCTAssertTrue(overlay.contains("palette = 0=#1a1b26"))
        XCTAssertTrue(overlay.contains("palette = 8=#414868"))
        XCTAssertTrue(overlay.contains("palette = 15=#c0caf5"))
    }

    @MainActor
    func testOpacityToggleOverridesBase() {
        let manager = ThemeManager()
        manager.opacityEnabled = false
        XCTAssertTrue(manager.overlayExtra().contains("background-opacity = 1.0"))
        manager.opacityEnabled = true
        XCTAssertFalse(manager.overlayExtra().contains("background-opacity = 1.0"))
    }

    /// Scanning the user's background directory: images only, sorted by name.
    func testDiscoverBackgroundsFiltersAndSorts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("qt-bg-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["b.png", "a.webp", "note.txt", "c.JPG", ".DS_Store"] {
            FileManager.default.createFile(
                atPath: dir.appendingPathComponent(name).path, contents: Data([0]))
        }
        let found = ThemeManager.discoverBackgrounds(in: dir).map(\.lastPathComponent)
        XCTAssertEqual(found, ["a.webp", "b.png", "c.JPG"], "non-images filtered out, rest sorted by name")
        XCTAssertEqual(ThemeManager.discoverBackgrounds(
            in: dir.appendingPathComponent("missing")), [], "a missing directory returns an empty list")
    }

    @MainActor
    func testThemePreviewCancelRestoresThemeAndBackgroundWithoutPersisting() throws {
        let manager = ThemeManager()
        manager.previewReloadDebounce = 0
        guard manager.themes.count >= 2 else {
            return XCTFail("need at least two bundled themes")
        }
        // Pick a theme with multiple wallpapers so we can verify backgroundIndex restoration too.
        let original = manager.themes.first { $0.backgroundURLs.count >= 2 } ?? manager.themes[0]
        let alternate = try XCTUnwrap(manager.themes.first { $0 != original })
        let savedThemeKey = "quickterm.theme"
        let savedBgKey = "quickterm.backgroundIndex"
        let prevSavedTheme = UserDefaults.standard.string(forKey: savedThemeKey)
        let prevSavedBg = UserDefaults.standard.object(forKey: savedBgKey)
        defer {
            if let prevSavedTheme {
                UserDefaults.standard.set(prevSavedTheme, forKey: savedThemeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedThemeKey)
            }
            if let prevSavedBg {
                UserDefaults.standard.set(prevSavedBg, forKey: savedBgKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedBgKey)
            }
        }

        manager.apply(original)
        let originalBg = original.backgroundURLs.count >= 2 ? 1 : 0
        manager.selectBackground(originalBg)
        XCTAssertEqual(UserDefaults.standard.string(forKey: savedThemeKey), original.name)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: savedBgKey), originalBg)

        var reloadCount = 0
        let token = NSObject()
        manager.addOverlayListener(token: token) { reloadCount += 1 }
        defer { manager.removeOverlayListener(token: token) }

        manager.beginThemePreview()
        XCTAssertTrue(manager.isPreviewingTheme)

        manager.preview(alternate)
        XCTAssertEqual(manager.current, alternate)
        XCTAssertEqual(manager.backgroundIndex, 0)
        XCTAssertEqual(reloadCount, 1, "preview should hot-reload the live appearance")
        XCTAssertEqual(UserDefaults.standard.string(forKey: savedThemeKey), original.name,
                       "preview must not overwrite persisted theme")
        XCTAssertEqual(UserDefaults.standard.integer(forKey: savedBgKey), originalBg,
                       "preview must not overwrite persisted background index")

        // Stepping back onto the original theme during preview restores its previous wallpaper.
        manager.preview(original)
        XCTAssertEqual(manager.current, original)
        XCTAssertEqual(manager.backgroundIndex, originalBg)

        // Step away again, then cancel: both theme and original wallpaper index must be restored.
        manager.preview(alternate)
        manager.cancelThemePreview()
        XCTAssertFalse(manager.isPreviewingTheme)
        XCTAssertEqual(manager.current, original)
        XCTAssertEqual(manager.backgroundIndex, originalBg)
        XCTAssertEqual(UserDefaults.standard.string(forKey: savedThemeKey), original.name)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: savedBgKey), originalBg)
    }

    @MainActor
    func testThemePreviewCommitPersistsSelection() throws {
        let manager = ThemeManager()
        manager.previewReloadDebounce = 0
        guard manager.themes.count >= 2 else {
            return XCTFail("need at least two bundled themes")
        }
        let original = manager.themes[0]
        let target = manager.themes[1]
        let savedThemeKey = "quickterm.theme"
        let savedBgKey = "quickterm.backgroundIndex"
        let prevSavedTheme = UserDefaults.standard.string(forKey: savedThemeKey)
        let prevSavedBg = UserDefaults.standard.object(forKey: savedBgKey)
        defer {
            if let prevSavedTheme {
                UserDefaults.standard.set(prevSavedTheme, forKey: savedThemeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedThemeKey)
            }
            if let prevSavedBg {
                UserDefaults.standard.set(prevSavedBg, forKey: savedBgKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedBgKey)
            }
        }

        manager.apply(original)
        manager.beginThemePreview()
        manager.preview(target)
        XCTAssertEqual(UserDefaults.standard.string(forKey: savedThemeKey), original.name)

        manager.commitThemePreview()
        XCTAssertFalse(manager.isPreviewingTheme)
        XCTAssertEqual(manager.current, target)
        XCTAssertEqual(UserDefaults.standard.string(forKey: savedThemeKey), target.name)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: savedBgKey), 0)
    }
}
