import AppKit

/// Pure value snapshot of one connected display, abstracting `NSScreen` so display matching,
/// displacement tracking and frame restoration can be verified deterministically without
/// physically unplugging monitors.
struct DisplayDescriptor: Equatable {
    var uuid: String?
    var name: String
    var frame: CGRect
    var visibleFrame: CGRect

    init(uuid: String?, name: String, frame: CGRect, visibleFrame: CGRect? = nil) {
        self.uuid = uuid
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame ?? frame
    }

    init(screen: NSScreen) {
        self.uuid = screen.displayUUID?.uuidString
        self.name = screen.localizedName
        self.frame = screen.frame
        self.visibleFrame = screen.visibleFrame
    }

    var displayRef: DisplayRef {
        DisplayRef(uuid: uuid, name: name, frame: frame)
    }
}

/// Snapshot of every currently connected display plus the fallback main display.
struct DisplayTopology: Equatable {
    var displays: [DisplayDescriptor]
    var main: DisplayDescriptor?

    init(displays: [DisplayDescriptor], main: DisplayDescriptor? = nil) {
        self.displays = displays
        self.main = main ?? displays.first
    }

    static func current() -> DisplayTopology {
        let screens = NSScreen.screens
        let descriptors = screens.map(DisplayDescriptor.init(screen:))
        let main = NSScreen.main.map(DisplayDescriptor.init(screen:)) ?? descriptors.first
        return DisplayTopology(displays: descriptors, main: main)
    }

    var uuids: Set<String> {
        Set(displays.compactMap(\.uuid))
    }

    /// Resolve `ref` to the matching index in `displays`:
    /// 1. Exact UUID match always wins (never excluded).
    /// 2. Fallback to a unique `localizedName` match among displays whose UUID is not in
    ///    `excludingUUIDs`. Passing continuing connected UUIDs and UUIDs claimed by other screens
    ///    prevents two identical-model monitors (same name, distinct UUIDs) from impersonating
    ///    each other when one is unplugged.
    func matchIndex(for ref: DisplayRef?, excludingUUIDs: Set<String> = []) -> Int? {
        guard let ref else { return nil }
        if let uuid = ref.uuid,
           let idx = displays.firstIndex(where: { $0.uuid == uuid }) {
            return idx
        }
        if let name = ref.name, !name.isEmpty {
            let indices = displays.indices.filter { i in
                guard displays[i].name == name else { return false }
                if let candidateUUID = displays[i].uuid, excludingUUIDs.contains(candidateUUID) {
                    return false
                }
                return true
            }
            if indices.count == 1 { return indices[0] }
        }
        return nil
    }

    func match(for ref: DisplayRef?, excludingUUIDs: Set<String> = []) -> DisplayDescriptor? {
        matchIndex(for: ref, excludingUUIDs: excludingUUIDs).map { displays[$0] }
    }

    /// The display covering the largest area of `windowFrame`, falling back to `main` (or the
    /// first display) when there is no overlap — matching AppKit's evacuation target.
    func displayContaining(windowFrame: CGRect) -> DisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        var bestIndex = 0
        var bestArea: CGFloat = 0
        for (i, display) in displays.enumerated() {
            let intersection = display.frame.intersection(windowFrame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestIndex = i
            }
        }
        if bestArea > 0 { return displays[bestIndex] }
        return main ?? displays.first
    }
}

/// A screen's intended home display and its non-fullscreen window frame on that display.
struct DisplayPlacement: Equatable {
    var display: DisplayRef
    var frame: CGRect

    /// Map a window `frame` (captured when its display had `sourceDisplayFrame`) onto `target`.
    /// - Same display size: preserve the exact offset from the display's origin (pixel-identical
    ///   when the display reconnects in the same arrangement, and position-preserving if macOS
    ///   rearranged its global origin).
    /// - Changed resolution/scaling: preserve the relative position within the display and clamp
    ///   size to `target.visibleFrame`.
    /// - Missing/empty `sourceDisplayFrame`: constrain directly into `target.visibleFrame`.
    @MainActor
    static func restoredFrame(
        _ frame: CGRect,
        from sourceDisplayFrame: CGRect?,
        into target: DisplayDescriptor
    ) -> CGRect {
        var candidate = frame
        if let source = sourceDisplayFrame, source.width > 0, source.height > 0 {
            if source.size == target.frame.size {
                candidate.origin.x = target.frame.origin.x + (frame.origin.x - source.origin.x)
                candidate.origin.y = target.frame.origin.y + (frame.origin.y - source.origin.y)
            } else {
                candidate.size.width = min(frame.width, target.visibleFrame.width)
                candidate.size.height = min(frame.height, target.visibleFrame.height)
                let rx = source.width > frame.width
                    ? min(max((frame.minX - source.minX) / (source.width - frame.width), 0), 1)
                    : 0.5
                let ry = source.height > frame.height
                    ? min(max((frame.minY - source.minY) / (source.height - frame.height), 0), 1)
                    : 0.5
                candidate.origin.x = target.visibleFrame.minX
                    + rx * max(target.visibleFrame.width - candidate.width, 0)
                candidate.origin.y = target.visibleFrame.minY
                    + ry * max(target.visibleFrame.height - candidate.height, 0)
            }
        }
        return SessionStore.constrain(candidate, into: target.visibleFrame)
    }
}

/// Per-screen display-affinity state machine: distinguishes a screen's intended home display from
/// the fallback display AppKit temporarily evacuates it onto while the home display is unplugged.
struct ScreenPlacementState: Equatable {
    enum ReflowAction: Equatable {
        /// Leave the window frame untouched (native macOS fullscreen, or no display available).
        case none
        /// Non-native fullscreen: update `savedFrame` to `restoreFrame` and fill `fullscreenFrame`
        /// on `targetIndex` in `topology.displays`.
        case applySimpleFullscreen(targetIndex: Int?, restoreFrame: CGRect, fullscreenFrame: CGRect)
        /// Normal window: place `window.frame` at `frame` on `targetIndex` in `topology.displays`.
        case applyWindowFrame(targetIndex: Int?, frame: CGRect)
    }

    /// The display and non-fullscreen frame this screen belongs on.
    private(set) var preferred: DisplayPlacement?
    /// True while `preferred.display` was absent and the window is temporarily parked on a
    /// fallback display, waiting for `preferred.display` to reconnect or for an explicit move.
    private(set) var isDisplaced = false

    /// Explicitly assign this screen to `display` at `frame` (initial placement, explicit menu or
    /// CLI move, or settled home placement).
    mutating func pin(to display: DisplayDescriptor, frame: CGRect) {
        preferred = DisplayPlacement(display: display.displayRef, frame: frame)
        isDisplaced = false
    }

    /// Seed placement state from an archived `WindowState`. If the archived display is not
    /// currently connected (for example, launching on a laptop while the external monitor is
    /// unplugged), preserve the archived display and frame with `isDisplaced = true` so plugging
    /// the monitor in later returns the screen automatically.
    mutating func restore(
        archivedDisplay: DisplayRef?,
        archivedFrame: CGRect?,
        currentDisplay: DisplayDescriptor?,
        currentNonFullscreenFrame: CGRect,
        in topology: DisplayTopology
    ) {
        if let archivedDisplay {
            if let matched = topology.match(for: archivedDisplay) {
                preferred = DisplayPlacement(display: matched.displayRef, frame: currentNonFullscreenFrame)
                isDisplaced = false
            } else {
                preferred = DisplayPlacement(
                    display: archivedDisplay,
                    frame: archivedFrame ?? currentNonFullscreenFrame)
                isDisplaced = true
            }
            return
        }
        if let currentDisplay {
            preferred = DisplayPlacement(display: currentDisplay.displayRef, frame: currentNonFullscreenFrame)
            isDisplaced = false
        }
    }

    /// Update `preferred` after a user-initiated window move or resize (`windowDidMove`,
    /// `windowDidEndLiveResize`, or non-live `windowDidResize`), while refusing to clobber
    /// `preferred` during displacement or in-flight display reconfiguration.
    mutating func recordUserGeometryChange(
        currentDisplay: DisplayDescriptor?,
        currentNonFullscreenFrame: CGRect,
        in topology: DisplayTopology,
        excludingUUIDs: Set<String> = [],
        isDisplayReconfigurationInFlight: Bool
    ) {
        guard let currentDisplay, !topology.displays.isEmpty else { return }
        guard let existing = preferred else {
            preferred = DisplayPlacement(display: currentDisplay.displayRef, frame: currentNonFullscreenFrame)
            isDisplaced = false
            return
        }
        // While displaced, resizing/moving on the fallback screen (or AppKit's mid-replug
        // windowDidMove before reflowScreens runs) must never erase the home placement.
        guard !isDisplaced else { return }
        // If the home display is no longer present, this move is AppKit's evacuation.
        guard topology.match(for: existing.display, excludingUUIDs: excludingUUIDs) != nil else {
            isDisplaced = true
            return
        }
        // Display topology is actively changing; wait for the debounced reflow to settle it.
        guard !isDisplayReconfigurationInFlight else { return }
        preferred = DisplayPlacement(display: currentDisplay.displayRef, frame: currentNonFullscreenFrame)
    }

    /// Reconcile this screen against `topology` once a display configuration change has settled.
    @MainActor
    mutating func reflow(
        currentDisplay: DisplayDescriptor?,
        windowFrame: CGRect,
        savedFrame: CGRect?,
        isSimpleFullscreen: Bool,
        isNativeFullscreen: Bool,
        in topology: DisplayTopology,
        excludingUUIDs: Set<String> = []
    ) -> ReflowAction {
        if preferred == nil, let currentDisplay {
            preferred = DisplayPlacement(display: currentDisplay.displayRef, frame: savedFrame ?? windowFrame)
        }
        let matchedIndex = preferred.flatMap { topology.matchIndex(for: $0.display, excludingUUIDs: excludingUUIDs) }

        if let idx = matchedIndex, let pref = preferred {
            let target = topology.displays[idx]
            let needsReturnToHome = isDisplaced || currentDisplay != target
            if needsReturnToHome {
                let restored = DisplayPlacement.restoredFrame(pref.frame, from: pref.display.frame, into: target)
                if isNativeFullscreen {
                    if currentDisplay == target {
                        preferred = DisplayPlacement(display: target.displayRef, frame: restored)
                        isDisplaced = false
                    }
                    return .none
                }
                preferred = DisplayPlacement(display: target.displayRef, frame: restored)
                isDisplaced = false
                if isSimpleFullscreen {
                    return .applySimpleFullscreen(
                        targetIndex: idx, restoreFrame: restored, fullscreenFrame: target.frame)
                }
                return .applyWindowFrame(targetIndex: idx, frame: restored)
            }

            // Already on the home display (e.g. resolution or Dock change without disconnect).
            if isNativeFullscreen { return .none }
            if isSimpleFullscreen {
                let fitted = SessionStore.constrain(savedFrame ?? windowFrame, into: target.visibleFrame)
                preferred = DisplayPlacement(display: target.displayRef, frame: fitted)
                return .applySimpleFullscreen(
                    targetIndex: idx, restoreFrame: fitted, fullscreenFrame: target.frame)
            }
            let fitted = SessionStore.constrain(windowFrame, into: target.visibleFrame)
            preferred = DisplayPlacement(display: target.displayRef, frame: fitted)
            return .applyWindowFrame(targetIndex: idx, frame: fitted)
        }

        // Home display is absent: mark displaced without touching `preferred`, and fit the window
        // onto a connected fallback display so it stays usable while unplugged.
        if preferred != nil { isDisplaced = true }
        if isNativeFullscreen { return .none }
        let fallbackIndex = currentDisplay.flatMap { topology.displays.firstIndex(of: $0) }
            ?? topology.main.flatMap { topology.displays.firstIndex(of: $0) }
        guard let fallback = fallbackIndex.map({ topology.displays[$0] }) ?? currentDisplay ?? topology.main else {
            return .none
        }
        if isSimpleFullscreen {
            let fallbackRestore = SessionStore.constrain(savedFrame ?? windowFrame, into: fallback.visibleFrame)
            return .applySimpleFullscreen(
                targetIndex: fallbackIndex, restoreFrame: fallbackRestore, fullscreenFrame: fallback.frame)
        }
        let fitted = SessionStore.constrain(windowFrame, into: fallback.visibleFrame)
        return .applyWindowFrame(targetIndex: fallbackIndex, frame: fitted)
    }

    /// Display and non-fullscreen frame to write into `state.json`. While displaced, reconfiguring,
    /// or missing its home display, preserve `preferred` so debounced saves or quitting while
    /// unplugged never erase the external display assignment.
    func archivedPlacement(
        liveDisplay: DisplayRef?,
        liveNonFullscreenFrame: CGRect?,
        in topology: DisplayTopology,
        excludingUUIDs: Set<String> = [],
        isDisplayReconfigurationInFlight: Bool
    ) -> (display: DisplayRef?, frame: CGRect?) {
        if let pref = preferred,
           isDisplaced
            || isDisplayReconfigurationInFlight
            || topology.match(for: pref.display, excludingUUIDs: excludingUUIDs) == nil {
            return (pref.display, pref.frame)
        }
        return (liveDisplay ?? preferred?.display, liveNonFullscreenFrame ?? preferred?.frame)
    }
}

/// Remembered scrolling `visibleColumns` setting for one physical display.
struct DisplayColumnPreference: Codable, Equatable {
    var uuid: String?
    var name: String?
    var columns: Int

    init(uuid: String? = nil, name: String? = nil, columns: Int) {
        self.uuid = (uuid?.isEmpty == false) ? uuid : nil
        self.name = (name?.isEmpty == false) ? name : nil
        self.columns = min(max(columns, 1), 6)
    }
}

/// Per-display table of most recently configured scrolling column counts.
/// Lookup prefers exact hardware UUID match, falling back to the most recently updated entry with
/// the same `localizedName` so reconnecting a monitor on a different port preserves its columns.
struct DisplayColumnPreferences: Codable, Equatable {
    static let maxEntries = 32
    static let userDefaultsKey = "quickterm.displayVisibleColumns"

    private(set) var entries: [DisplayColumnPreference]

    init(entries: [DisplayColumnPreference] = []) {
        var normalized: [DisplayColumnPreference] = []
        for entry in entries where entry.uuid != nil || entry.name != nil {
            let clamped = DisplayColumnPreference(
                uuid: entry.uuid, name: entry.name, columns: entry.columns)
            if !normalized.contains(where: { Self.sameSlot($0, clamped) }) {
                normalized.append(clamped)
            }
        }
        self.entries = Array(normalized.prefix(Self.maxEntries))
    }

    var isEmpty: Bool { entries.isEmpty }

    private static func sameSlot(_ a: DisplayColumnPreference, _ b: DisplayColumnPreference) -> Bool {
        if let ua = a.uuid, let ub = b.uuid { return ua == ub }
        if a.uuid == nil, b.uuid == nil, let na = a.name, let nb = b.name { return na == nb }
        return false
    }

    func columns(for display: DisplayRef?) -> Int? {
        guard let display else { return nil }
        if let uuid = display.uuid, !uuid.isEmpty,
           let hit = entries.first(where: { $0.uuid == uuid }) {
            return hit.columns
        }
        if let name = display.name, !name.isEmpty,
           let hit = entries.first(where: { $0.name == name }) {
            return hit.columns
        }
        return nil
    }

    @discardableResult
    mutating func record(columns: Int, for display: DisplayRef?) -> Bool {
        guard let display else { return false }
        let candidate = DisplayColumnPreference(
            uuid: display.uuid, name: display.name, columns: columns)
        guard candidate.uuid != nil || candidate.name != nil else { return false }
        let before = entries
        entries.removeAll { existing in
            if let u = candidate.uuid {
                if existing.uuid == u { return true }
                if existing.uuid == nil, let n = candidate.name, existing.name == n { return true }
                return false
            }
            return existing.uuid == nil && existing.name == candidate.name
        }
        entries.insert(candidate, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        return entries != before
    }

    @discardableResult
    mutating func seedIfUnset(columns: Int, for display: DisplayRef?) -> Bool {
        guard let display, self.columns(for: display) == nil else { return false }
        return record(columns: columns, for: display)
    }

    mutating func mergeArchived(_ archived: [DisplayColumnPreference]) {
        guard !archived.isEmpty else { return }
        var combined = DisplayColumnPreferences(entries: archived)
        for existing in entries
        where combined.columns(for: DisplayRef(uuid: existing.uuid, name: existing.name)) == nil {
            combined.entries.append(existing)
        }
        if combined.entries.count > Self.maxEntries {
            combined.entries = Array(combined.entries.prefix(Self.maxEntries))
        }
        self = combined
    }
}
