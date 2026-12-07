import Foundation

/// Unwraps visual soft-wraps emitted by userspace TUI layout engines (Ink, Ratatui, OpenTUI)
/// when the user copies text from an AI agent pane.
///
/// Terminal emulators like Ghostty already unwrap true terminal soft-wraps (`row.wrap == true`).
/// AI agent TUIs, however, pre-wrap text to `cols - margin` in userspace and write explicit
/// newlines plus continuation indentation or left gutters on every visual row, leaving
/// `row.wrap == false` in the terminal grid. This pure helper reconstructs logical lines while
/// leaving genuine multi-line blocks (code, lists, diffs, tables, blank lines) untouched.
enum SelectionUnwrapper {
    /// Pre-captured viewport metadata taken before Ghostty acquires `renderer_state.mutex`.
    struct Snapshot: Equatable {
        var viewportText: String?
        var paneCols: Int
        var isRectangular: Bool
    }

    private struct ViewportMatch {
        var fullRows: [String]
        var contextRows: [String]
        var effectivePaneCols: Int
        var selectionIncludesLeftGutter: Bool
        var firstRowMissingLeftContext: Bool
    }

    static func unwrap(
        _ rawText: String,
        snapshot: Snapshot?,
        isNativeSelection: Bool
    ) -> String {
        if snapshot?.isRectangular == true { return rawText }
        guard rawText.contains("\n") else { return rawText }

        let usesCRLF = rawText.contains("\r\n")
        let normalized = usesCRLF ? rawText.replacingOccurrences(of: "\r\n", with: "\n") : rawText
        if normalized.contains("\r") { return rawText }

        var splitLines = normalized.components(separatedBy: "\n")
        let hasTrailingNewline = splitLines.last == ""
        if hasTrailingNewline {
            splitLines.removeLast()
        }
        guard splitLines.count >= 2 else { return rawText }

        let paneCols = snapshot?.paneCols ?? 0
        let match: ViewportMatch
        if let viewportText = snapshot?.viewportText, !viewportText.isEmpty,
           let matched = matchViewportRows(
               coreLines: splitLines,
               viewportText: viewportText,
               paneCols: paneCols
           ) {
            match = matched
        } else if !isNativeSelection {
            // OSC 52 writes that do not match visible screen rows (e.g. /copy exporting raw
            // off-screen Markdown or code blocks) are returned untouched.
            return rawText
        } else {
            let trimmed = splitLines.map(trimTrailingASCIIWhitespace)
            match = ViewportMatch(
                fullRows: trimmed,
                contextRows: trimmed,
                effectivePaneCols: paneCols,
                selectionIncludesLeftGutter: true,
                firstRowMissingLeftContext: true
            )
        }

        let maxObservedInSelection = match.fullRows.map(effectiveRowEndCol).max() ?? 0
        let cols = match.effectivePaneCols > 0 ? match.effectivePaneCols : maxObservedInSelection
        guard cols >= 20 else { return rawText }

        let fallbackMinCols = max(20, cols - max(12, cols / 7))

        var outputLines: [String] = [splitLines[0]]
        var changed = false

        for idx in 0..<(splitLines.count - 1) {
            let prevFull = match.fullRows[idx]
            let nextFull = match.fullRows[idx + 1]
            let sharedGutter = detectSharedLeftGutter(prevFull, nextFull)

            let prevStripped = sharedGutter.map { String(prevFull.dropFirst($0.count)) } ?? prevFull
            let nextStripped = sharedGutter.map { String(nextFull.dropFirst($0.count)) } ?? nextFull

            let prevIndent = leadingASCIISpacesCount(prevStripped)
            let nextIndent = leadingASCIISpacesCount(nextStripped)
            let prevContent = prevStripped.dropFirst(prevIndent)
            let nextContent = nextStripped.dropFirst(nextIndent)

            let observedMax = computeObservedMaxWidth(
                contextRows: match.contextRows,
                sharedGutter: sharedGutter,
                maxCols: cols
            )
            let minWrapCols: Int
            if observedMax >= fallbackMinCols + 4 {
                minWrapCols = max(fallbackMinCols, observedMax - 6)
            } else {
                minWrapCols = fallbackMinCols
            }

            let prevEndCol = effectiveRowEndCol(prevFull)
            let prevBodyCol = prevIndent + listOrPromptMarkerWidth(prevContent)
            let nextFirstUnitWidth = firstUnitDisplayWidth(nextContent)

            let unwrapThisBoundary = shouldUnwrapBoundary(
                pairIndex: idx,
                prevFull: prevFull,
                nextFull: nextFull,
                prevContent: prevContent,
                nextContent: nextContent,
                prevIndent: prevIndent,
                prevBodyCol: prevBodyCol,
                nextIndent: nextIndent,
                prevEndCol: prevEndCol,
                nextFirstUnitWidth: nextFirstUnitWidth,
                minWrapCols: minWrapCols,
                cols: cols,
                firstRowMissingLeftContext: match.firstRowMissingLeftContext
            )

            if unwrapThisBoundary {
                changed = true
                let currentAccumulated = trimTrailingASCIIWhitespace(outputLines[outputLines.count - 1])
                let nextSelected = stripContinuationPrefix(
                    from: splitLines[idx + 1],
                    sharedGutter: match.selectionIncludesLeftGutter ? sharedGutter : nil,
                    maxIndentToStrip: nextIndent
                )
                let separator = chooseJoinSeparator(
                    prevContent: prevContent,
                    nextContent: nextContent,
                    prevEndCol: prevEndCol,
                    prevBodyCol: prevBodyCol + (sharedGutter.map(displayWidth) ?? 0),
                    minWrapCols: minWrapCols,
                    observedMax: observedMax
                )
                outputLines[outputLines.count - 1] = currentAccumulated + separator + nextSelected
            } else {
                outputLines.append(splitLines[idx + 1])
            }
        }

        guard changed else { return rawText }

        let lineEnding = usesCRLF ? "\r\n" : "\n"
        var result = outputLines.joined(separator: lineEnding)
        if hasTrailingNewline {
            result += lineEnding
        }
        return result
    }

    // MARK: - Display Width

    static func displayWidth(_ text: String) -> Int {
        displayWidth(text[...])
    }

    static func displayWidth(_ text: Substring) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            width += scalarDisplayWidth(scalar)
        }
        return width
    }

    static func scalarDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v <= 0x1F || (v >= 0x7F && v <= 0x9F) {
            return 0
        }
        // Combining marks, zero-width spaces, joiners, and variation selectors.
        if (v >= 0x0300 && v <= 0x036F)
            || (v >= 0x1AB0 && v <= 0x1AFF)
            || (v >= 0x1DC0 && v <= 0x1DFF)
            || (v >= 0x200B && v <= 0x200F)
            || (v >= 0x20D0 && v <= 0x20FF)
            || (v >= 0xFE00 && v <= 0xFE0F)
            || (v >= 0xFE20 && v <= 0xFE2F)
            || v == 0xFEFF
            || (v >= 0xE0100 && v <= 0xE01EF) {
            return 0
        }
        if isWideScalar(scalar) {
            return 2
        }
        return 1
    }

    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x1100 && v <= 0x115F)
            || v == 0x2329 || v == 0x232A
            || (v >= 0x2E80 && v <= 0x303E)
            || (v >= 0x3040 && v <= 0x33BF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x4E00 && v <= 0xA4CF)
            || (v >= 0xA960 && v <= 0xA97C)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF01 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || (v >= 0x1F300 && v <= 0x1FAFF)
            || (v >= 0x20000 && v <= 0x3FFFD)
    }

    private static func isCJKOrFullwidthPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x3000 && v <= 0x303F)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF01 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || v == 0x2014 // em dash
            || v == 0x2026 // horizontal ellipsis
    }

    // MARK: - Viewport Row Cleaning & Matching

    private static func trimTrailingASCIIWhitespace(_ text: String) -> String {
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch == " " || ch == "\t" {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func isScrollbarScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x2502 || v == 0x2503 || (v >= 0x2580 && v <= 0x259F)
    }

    private static func isVerticalGutterBar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return v == 0x2502 // light vertical
            || v == 0x2503 // heavy vertical
            || v == 0x250A // light quadruple dash vertical
            || v == 0x254E // light double dash vertical
            || (v >= 0x2588 && v <= 0x258F) // full to left one-eighth block
    }

    /// Trims trailing spaces and strips an isolated TUI scrollbar glyph at the far right edge.
    private static func cleanFullRow(_ row: String, paneCols: Int) -> String {
        let trimmed = trimTrailingASCIIWhitespace(row)
        guard !trimmed.isEmpty else { return trimmed }

        let rowWidth = displayWidth(trimmed)
        let scrollbarThreshold = paneCols > 0 ? max(20, paneCols - 3) : 20
        guard rowWidth >= scrollbarThreshold else { return trimmed }

        let scalars = trimmed.unicodeScalars
        guard let lastScalar = scalars.last, isScrollbarScalar(lastScalar) else {
            return trimmed
        }

        let beforeLast = scalars.index(before: scalars.endIndex)
        var spaceCount = 0
        var idx = beforeLast
        while idx > scalars.startIndex {
            let prev = scalars.index(before: idx)
            if scalars[prev] == " " {
                spaceCount += 1
                idx = prev
            } else {
                break
            }
        }

        // Only strip when separated from the row content by at least two spaces.
        if spaceCount >= 2 {
            return String(scalars[..<idx])
        }
        return trimmed
    }

    /// Returns the content end column, excluding any right-aligned UI badge/timestamp separated
    /// by at least 6 consecutive spaces at the end of the row.
    private static func effectiveRowEndCol(_ cleanRow: String) -> Int {
        let trimmed = trimTrailingASCIIWhitespace(cleanRow)
        guard !trimmed.isEmpty else { return 0 }

        // Look for `<left><6+ spaces><rightBadge>` where rightBadge has 1..12 columns.
        if let gapRange = lastLongSpaceGap(in: trimmed, minSpaces: 6) {
            let rightPart = trimmed[gapRange.upperBound...]
            let leftPart = trimmed[..<gapRange.lowerBound]
            if !leftPart.isEmpty,
               !rightPart.isEmpty,
               displayWidth(rightPart) <= 12 {
                return displayWidth(leftPart)
            }
        }

        return displayWidth(trimmed)
    }

    private static func lastLongSpaceGap(in text: String, minSpaces: Int) -> Range<String.Index>? {
        var idx = text.endIndex
        // Walk back over the trailing right-aligned badge (non-space tokens, allowing at most
        // one internal space such as "9:53 PM").
        var rightSpaces = 0
        var badgeStart = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if text[prev] == " " {
                // Count consecutive spaces here.
                var runStart = prev
                var count = 1
                while runStart > text.startIndex {
                    let before = text.index(before: runStart)
                    if text[before] == " " {
                        count += 1
                        runStart = before
                    } else {
                        break
                    }
                }
                if count >= minSpaces {
                    return runStart..<idx
                }
                rightSpaces += 1
                if rightSpaces > 1 {
                    return nil
                }
                idx = runStart
                badgeStart = idx
            } else {
                idx = prev
                badgeStart = idx
                if displayWidth(text[badgeStart...]) > 14 {
                    return nil
                }
            }
        }
        return nil
    }

    private static func matchViewportRows(
        coreLines: [String],
        viewportText: String,
        paneCols: Int
    ) -> ViewportMatch? {
        let k = coreLines.count
        let rawViewport = viewportText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        guard rawViewport.count >= k else { return nil }

        let rawTrimmed = rawViewport.map(trimTrailingASCIIWhitespace)
        let cleanedViewport = rawViewport.map { cleanFullRow($0, paneCols: paneCols) }
        let selectedTrimmed = coreLines.map(trimTrailingASCIIWhitespace)

        // Pass 1: Direct match (native Ghostty selection or full-width OSC 52 selection).
        for start in stride(from: rawViewport.count - k, through: 0, by: -1) {
            if matchesSlice(
                selectedTrimmed: selectedTrimmed,
                cleanedSlice: cleanedViewport[start..<(start + k)],
                rawSlice: rawTrimmed[start..<(start + k)]
            ) {
                return ViewportMatch(
                    fullRows: Array(cleanedViewport[start..<(start + k)]),
                    contextRows: cleanedViewport,
                    effectivePaneCols: paneCols,
                    selectionIncludesLeftGutter: true,
                    firstRowMissingLeftContext: false
                )
            }
        }

        // Pass 2: Box-interior match (OSC 52 selection inside a left-bordered or padded box).
        for start in stride(from: rawViewport.count - k, through: 0, by: -1) {
            let slice = Array(cleanedViewport[start..<(start + k)])
            let rawSlice = Array(rawTrimmed[start..<(start + k)])
            for candidateGutter in candidateBoxGutters(for: slice) {
                let gutterWidth = displayWidth(candidateGutter)
                guard gutterWidth > 0 else { continue }
                let strippedCleaned = slice.map { stripPrefix($0, prefix: candidateGutter) }
                let strippedRaw = rawSlice.map { stripPrefix($0, prefix: candidateGutter) }
                if matchesSlice(
                    selectedTrimmed: selectedTrimmed,
                    cleanedSlice: strippedCleaned[...],
                    rawSlice: strippedRaw[...]
                ) {
                    let contextStripped = cleanedViewport.compactMap { row -> String? in
                        guard row.hasPrefix(candidateGutter) else { return nil }
                        return String(row.dropFirst(candidateGutter.count))
                    }
                    return ViewportMatch(
                        fullRows: strippedCleaned,
                        contextRows: contextStripped.isEmpty ? strippedCleaned : contextStripped,
                        effectivePaneCols: paneCols > 0 ? max(1, paneCols - gutterWidth) : 0,
                        selectionIncludesLeftGutter: false,
                        firstRowMissingLeftContext: false
                    )
                }
            }
        }

        return nil
    }

    private static func matchesSlice(
        selectedTrimmed: [String],
        cleanedSlice: ArraySlice<String>,
        rawSlice: ArraySlice<String>
    ) -> Bool {
        let k = selectedTrimmed.count
        guard cleanedSlice.count == k, rawSlice.count == k else { return false }

        let firstClean = cleanedSlice[cleanedSlice.startIndex]
        let firstRaw = rawSlice[rawSlice.startIndex]
        let s0 = selectedTrimmed[0]
        guard !s0.isEmpty else { return false }
        guard firstClean.hasSuffix(s0) || firstRaw.hasSuffix(s0) else { return false }

        if k > 2 {
            for m in 1..<(k - 1) {
                let cleanRow = cleanedSlice[cleanedSlice.startIndex + m]
                let rawRow = rawSlice[rawSlice.startIndex + m]
                let sm = selectedTrimmed[m]
                if cleanRow != sm && rawRow != sm {
                    return false
                }
            }
        }

        let lastClean = cleanedSlice[cleanedSlice.index(before: cleanedSlice.endIndex)]
        let lastRaw = rawSlice[rawSlice.index(before: rawSlice.endIndex)]
        let sLast = selectedTrimmed[k - 1]
        if !sLast.isEmpty {
            guard lastClean.hasPrefix(sLast) || lastRaw.hasPrefix(sLast) else { return false }
        } else {
            guard lastClean.isEmpty || lastRaw.isEmpty else { return false }
        }

        return true
    }

    private static func candidateBoxGutters(for slice: [String]) -> [String] {
        guard let first = slice.first, !first.isEmpty else { return [] }
        var candidates: [String] = []

        // 1. Vertical bar gutter (`optional spaces + single vertical bar + spaces`, width <= 12).
        if let barGutter = extractLeftVerticalGutter(from: first),
           displayWidth(barGutter) <= 12,
           slice.allSatisfy({ $0.hasPrefix(barGutter) }) {
            candidates.append(barGutter)
        }

        // 2. Pure leading-space box margin shared by all rows in the slice (width 1..12).
        let commonSpaces = slice.map { leadingASCIISpacesCount($0) }.min() ?? 0
        if commonSpaces > 0 {
            let maxMargin = min(commonSpaces, 12)
            for width in stride(from: maxMargin, through: 1, by: -1) {
                let prefix = String(repeating: " ", count: width)
                if !candidates.contains(prefix) {
                    candidates.append(prefix)
                }
            }
        }

        return candidates
    }

    private static func stripPrefix(_ text: String, prefix: String) -> String {
        guard text.hasPrefix(prefix) else { return text }
        return String(text.dropFirst(prefix.count))
    }

    // MARK: - Left Gutter & Indentation Helpers

    private static func extractLeftVerticalGutter(from row: String) -> String? {
        let scalars = row.unicodeScalars
        var idx = scalars.startIndex
        var width = 0

        while idx < scalars.endIndex, scalars[idx] == " " {
            width += 1
            if width > 8 { return nil }
            idx = scalars.index(after: idx)
        }
        guard idx < scalars.endIndex, isVerticalGutterBar(scalars[idx]) else {
            return nil
        }
        idx = scalars.index(after: idx)
        width += 1

        var trailingSpaces = 0
        while idx < scalars.endIndex, scalars[idx] == " " {
            trailingSpaces += 1
            width += 1
            if width > 12 { break }
            idx = scalars.index(after: idx)
        }
        guard trailingSpaces >= 1 else { return nil }
        return String(scalars[..<idx])
    }

    private static func detectSharedLeftGutter(_ prevFull: String, _ nextFull: String) -> String? {
        guard let gutter = extractLeftVerticalGutter(from: prevFull),
              nextFull.hasPrefix(gutter) else {
            return nil
        }
        // Reject if either line looks like a multi-column table or right-bordered box.
        if looksLikeTableOrRightBorder(prevFull) || looksLikeTableOrRightBorder(nextFull) {
            return nil
        }
        return gutter
    }

    private static func looksLikeTableOrRightBorder(_ row: String) -> Bool {
        let trimmed = trimTrailingASCIIWhitespace(row)
        guard let last = trimmed.unicodeScalars.last else { return false }
        if isVerticalGutterBar(last) {
            return true
        }
        var barCount = 0
        for scalar in trimmed.unicodeScalars {
            if isVerticalGutterBar(scalar) {
                barCount += 1
                if barCount >= 2 { return true }
            }
        }
        return false
    }

    private static func leadingASCIISpacesCount(_ text: String) -> Int {
        var count = 0
        for ch in text {
            if ch == " " {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    private static func listOrPromptMarkerWidth(_ content: Substring) -> Int {
        guard let firstScalar = content.unicodeScalars.first else { return 0 }

        // Single-glyph bullets / tree markers / prompts followed by spaces.
        if isBulletOrPromptLeadScalar(firstScalar) {
            let afterFirst = content.unicodeScalars.index(after: content.unicodeScalars.startIndex)
            var idx = afterFirst
            var spaces = 0
            while idx < content.unicodeScalars.endIndex, content.unicodeScalars[idx] == " " {
                spaces += 1
                idx = content.unicodeScalars.index(after: idx)
            }
            if spaces >= 1 {
                return scalarDisplayWidth(firstScalar) + spaces
            }
        }

        // Numbered list item: `^\d{1,3}[.)]\s+`
        if let numberedWidth = matchNumberedListPrefixWidth(content) {
            return numberedWidth
        }

        // Tool prefix such as `shell -> ` using right arrow (U+2192): `<word> \u{2192} `
        if let arrowRange = content.range(of: " \u{2192} ") {
            let label = content[..<arrowRange.lowerBound]
            if !label.isEmpty,
               label.count <= 16,
               label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) {
                return displayWidth(content[..<arrowRange.upperBound])
            }
        }

        return 0
    }

    private static func isBulletOrPromptLeadScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2022, // bullet
             0x25E6, // white bullet
             0x25AA, // black small square
             0x25CF, // black circle
             0x25CB, // white circle
             0x25C6, // black diamond
             0x25C7, // white diamond
             0x2514, // box drawings light up and right (tree child)
             0x23BF, // dentistry symbol light vertical and bottom right
             0x276F, // heavy right-pointing angle quotation mark ornament
             0x203A, // single right-pointing angle quotation mark
             0x00BB, // right-pointing double angle quotation mark
             0x2193, // downwards arrow
             0x2191, // upwards arrow
             0x2192, // rightwards arrow
             0x2713, // check mark
             0x2717, // ballot x
             0x2718, // heavy ballot x
             0x25B8, // black right-pointing small triangle
             0x25BE, // black down-pointing small triangle
             0x002D, // -
             0x002A, // *
             0x002B, // +
             0x003E, // >
             0x0024, // $
             0x0025: // %
            return true
        default:
            return false
        }
    }

    private static func matchNumberedListPrefixWidth(_ content: Substring) -> Int? {
        let scalars = content.unicodeScalars
        var idx = scalars.startIndex
        var digits = 0
        while idx < scalars.endIndex, scalars[idx].value >= 0x30 && scalars[idx].value <= 0x39 {
            digits += 1
            if digits > 3 { return nil }
            idx = scalars.index(after: idx)
        }
        guard digits >= 1, idx < scalars.endIndex else { return nil }
        let punct = scalars[idx]
        guard punct == "." || punct == ")" else { return nil }
        idx = scalars.index(after: idx)
        var spaces = 0
        while idx < scalars.endIndex, scalars[idx] == " " {
            spaces += 1
            idx = scalars.index(after: idx)
        }
        guard spaces >= 1 else { return nil }
        return digits + 1 + spaces
    }

    // MARK: - Structural & Boundary Checks

    private static func computeObservedMaxWidth(
        contextRows: [String],
        sharedGutter: String?,
        maxCols: Int
    ) -> Int {
        var maxWidth = 0
        for row in contextRows {
            if let gutter = sharedGutter, !row.hasPrefix(gutter) {
                continue
            }
            if containsBoxOrRuleBorder(row) {
                continue
            }
            let w = effectiveRowEndCol(row)
            if w <= maxCols && w > maxWidth {
                maxWidth = w
            }
        }
        return maxWidth
    }

    private static func containsBoxOrRuleBorder(_ row: String) -> Bool {
        let scalars = row.unicodeScalars
        var idx = scalars.startIndex
        while idx < scalars.endIndex {
            let v = scalars[idx].value
            switch v {
            case 0x250C, 0x252C, 0x2510, // top corners/tees
                 0x251C, 0x253C, 0x2524, // middle tees/cross
                 0x2534, 0x2518,         // bottom tee/right corner
                 0x256D, 0x256E, 0x256F, 0x2570, // rounded corners
                 0x2500, 0x2501, 0x2550, 0x2504, 0x2508: // horizontal rules
                return true
            case 0x2514: // light up-and-right: border if followed immediately by horizontal line
                let next = scalars.index(after: idx)
                if next < scalars.endIndex {
                    let nv = scalars[next].value
                    if nv == 0x2500 || nv == 0x2501 || nv == 0x2550 {
                        return true
                    }
                }
            default:
                break
            }
            idx = scalars.index(after: idx)
        }
        return false
    }

    private static func isFenceOrRuleLine(_ content: Substring) -> Bool {
        if content.hasPrefix("```") || content.hasPrefix("~~~") || content.hasPrefix("@@ ") {
            return true
        }
        if content.count >= 3 {
            let allDash = content.allSatisfy { $0 == "-" || $0 == " " }
            let allEq = content.allSatisfy { $0 == "=" || $0 == " " }
            if (allDash && content.contains("-")) || (allEq && content.contains("=")) {
                return true
            }
        }
        return false
    }

    private static func isMarkdownTablePair(_ prevFull: String, _ nextFull: String) -> Bool {
        let p = trimTrailingASCIIWhitespace(prevFull).drop(while: { $0 == " " })
        let n = trimTrailingASCIIWhitespace(nextFull).drop(while: { $0 == " " })
        if (p.hasPrefix("|") && p.hasSuffix("|")) || (n.hasPrefix("|") && n.hasSuffix("|")) {
            return true
        }
        let pPipes = p.filter { $0 == "|" }.count
        let nPipes = n.filter { $0 == "|" }.count
        if pPipes >= 2 && nPipes >= 2 && p.contains(" | ") && n.contains(" | ") {
            return true
        }
        return false
    }

    private static func startsWithStructuralMarker(
        _ nextContent: Substring,
        prevEndsWithHyphen: Bool
    ) -> Bool {
        guard let firstScalar = nextContent.unicodeScalars.first else { return false }

        // Tree branches always start a new structural item.
        if firstScalar.value == 0x2514 || firstScalar.value == 0x23BF || firstScalar.value == 0x251C {
            return true
        }

        // Prompt chevron U+276F always starts a new menu/prompt item.
        if firstScalar.value == 0x276F {
            return true
        }

        // Bullets / step icons followed by a space.
        if isBulletOrPromptLeadScalar(firstScalar) {
            let afterFirst = nextContent.unicodeScalars.index(after: nextContent.unicodeScalars.startIndex)
            if afterFirst < nextContent.unicodeScalars.endIndex,
               nextContent.unicodeScalars[afterFirst] == " " {
                return true
            }
        }

        // Markdown heading: `^#{1,6}\s`
        if firstScalar == "#" {
            var idx = nextContent.unicodeScalars.startIndex
            var hashes = 0
            while idx < nextContent.unicodeScalars.endIndex, nextContent.unicodeScalars[idx] == "#" {
                hashes += 1
                idx = nextContent.unicodeScalars.index(after: idx)
            }
            if (1...6).contains(hashes),
               idx < nextContent.unicodeScalars.endIndex,
               nextContent.unicodeScalars[idx] == " " {
                return true
            }
        }

        // Numbered list item: `^\d{1,3}[.)]\s+`
        if matchNumberedListPrefixWidth(nextContent) != nil {
            return true
        }

        // Line-numbered grep/code/diff rows:
        // `^\d{1,6}\s+[+-│|]`, `^\d{1,6}\s{2,}`, or `^\d{1,6}:(\s|$)` (when prev does not end with `-`).
        if matchesLineNumberedPrefix(nextContent, allowColonRule: !prevEndsWithHyphen) {
            return true
        }

        return false
    }

    private static func matchesLineNumberedPrefix(
        _ content: Substring,
        allowColonRule: Bool
    ) -> Bool {
        let scalars = content.unicodeScalars
        var idx = scalars.startIndex
        var digits = 0
        while idx < scalars.endIndex, scalars[idx].value >= 0x30 && scalars[idx].value <= 0x39 {
            digits += 1
            if digits > 6 { return false }
            idx = scalars.index(after: idx)
        }
        guard digits >= 1, idx < scalars.endIndex else { return false }

        let next = scalars[idx]
        if allowColonRule, next == ":" {
            let afterColon = scalars.index(after: idx)
            if afterColon == scalars.endIndex || scalars[afterColon] == " " || scalars[afterColon] == "\t" {
                return true
            }
            return false
        }

        if next == " " {
            var spaceCount = 0
            var scan = idx
            while scan < scalars.endIndex, scalars[scan] == " " {
                spaceCount += 1
                scan = scalars.index(after: scan)
            }
            if spaceCount >= 2 {
                return true
            }
            if scan < scalars.endIndex {
                let marker = scalars[scan]
                if marker == "+" || marker == "-" || marker == "|" || isVerticalGutterBar(marker) {
                    return true
                }
            }
        }

        return false
    }

    private static let codeStatementStarters: [String] = [
        "return ", "return;", "if ", "if(", "else", "for ", "for(",
        "while ", "while(", "switch ", "let ", "var ", "const ",
        "func ", "def ", "class ", "struct ", "enum ",
        "public ", "private ", "protected ", "import ", "$", "\\"
    ]

    private static func startsWithCodeStatementStarter(_ content: Substring) -> Bool {
        for starter in codeStatementStarters {
            if content.hasPrefix(starter) {
                return true
            }
        }
        return false
    }

    /// Explicit shell / Makefile / C-macro line continuation (`<whitespace>\` at end of line).
    /// Userspace TUI soft-wrappers never synthesize a trailing ` \`, whereas multi-line shell
    /// commands reaching the right margin must keep their newline after `\`.
    private static func endsWithLineContinuationBackslash(_ content: Substring) -> Bool {
        guard content.last == "\\" else { return false }
        let withoutLast = content.dropLast()
        guard let before = withoutLast.last else { return false }
        return before == " " || before == "\t"
    }

    private static func firstWhitespaceToken(_ content: Substring) -> Substring {
        if let spaceIdx = content.firstIndex(where: { $0 == " " || $0 == "\t" }) {
            return content[..<spaceIdx]
        }
        return content
    }

    private static func lastWhitespaceToken(_ content: Substring) -> Substring {
        if let spaceIdx = content.lastIndex(where: { $0 == " " || $0 == "\t" }) {
            return content[content.index(after: spaceIdx)...]
        }
        return content
    }

    private static func firstUnitDisplayWidth(_ content: Substring) -> Int {
        guard let firstScalar = content.unicodeScalars.first else { return 0 }
        if isWideScalar(firstScalar) {
            return 2
        }
        return displayWidth(firstWhitespaceToken(content))
    }

    private static func shouldUnwrapBoundary(
        pairIndex: Int,
        prevFull: String,
        nextFull: String,
        prevContent: Substring,
        nextContent: Substring,
        prevIndent: Int,
        prevBodyCol: Int,
        nextIndent: Int,
        prevEndCol: Int,
        nextFirstUnitWidth: Int,
        minWrapCols: Int,
        cols: Int,
        firstRowMissingLeftContext: Bool
    ) -> Bool {
        // 1. Preserve blank lines.
        guard !prevContent.isEmpty, !nextContent.isEmpty else { return false }

        // 2. Reject box/table borders, fences, horizontal rules, and Markdown tables.
        if containsBoxOrRuleBorder(prevFull) || containsBoxOrRuleBorder(nextFull) {
            return false
        }
        if isFenceOrRuleLine(prevContent) || isFenceOrRuleLine(nextContent) {
            return false
        }
        if isMarkdownTablePair(prevFull, nextFull) {
            return false
        }

        // 3. Reject structural starts on the next line.
        if startsWithStructuralMarker(nextContent, prevEndsWithHyphen: prevContent.hasSuffix("-")) {
            return false
        }

        // 4. Reject obvious code block / comment / shell line-continuation boundaries.
        if endsWithLineContinuationBackslash(prevContent) {
            return false
        }
        if prevContent.hasSuffix("{") || prevContent.hasSuffix("}") || prevContent.hasSuffix("*/") {
            return false
        }
        if (prevContent.hasPrefix("//") || prevContent.hasPrefix("/*"))
            && (nextContent.hasPrefix("*") || nextContent.hasPrefix("//")) {
            return false
        }
        if prevContent.hasSuffix(";") {
            let indentMatches = (nextIndent == prevIndent || nextIndent == prevBodyCol)
            if !indentMatches || startsWithCodeStatementStarter(nextContent) {
                return false
            }
        }

        // 5. Continuation indentation compatibility.
        let hasLeftContext = (pairIndex > 0 || !firstRowMissingLeftContext)
        if hasLeftContext {
            let maxAllowedIndent = max(prevIndent, prevBodyCol) + (prevBodyCol > prevIndent ? 2 : 2)
            if nextIndent > maxAllowedIndent {
                return false
            }
            if prevIndent >= 4 && nextIndent > 0 && nextIndent < prevIndent {
                return false
            }
            if prevIndent > 2 && nextIndent == 0 {
                return false
            }
        }

        // 6. Width overflow check: did Row i reach the wrap margin or break early before a wide token?
        if pairIndex == 0 && firstRowMissingLeftContext {
            return prevEndCol >= minWrapCols || (prevEndCol + 1 + nextFirstUnitWidth) >= max(20, cols - 4)
        }

        let reachedRightWrapZone = prevEndCol >= minWrapCols
        let wrappedBeforeWideToken = (prevEndCol + 1 + nextFirstUnitWidth) >= minWrapCols
        return reachedRightWrapZone || wrappedBeforeWideToken
    }

    // MARK: - Continuation Prefix Stripping & Join Separator

    private static func stripContinuationPrefix(
        from rawLine: String,
        sharedGutter: String?,
        maxIndentToStrip: Int
    ) -> String {
        var remaining = rawLine[...]
        if let gutter = sharedGutter, remaining.hasPrefix(gutter) {
            remaining = remaining.dropFirst(gutter.count)
        }
        var stripped = 0
        while stripped < maxIndentToStrip, let first = remaining.first, first == " " {
            remaining = remaining.dropFirst()
            stripped += 1
        }
        return String(remaining)
    }

    private static func chooseJoinSeparator(
        prevContent: Substring,
        nextContent: Substring,
        prevEndCol: Int,
        prevBodyCol: Int,
        minWrapCols: Int,
        observedMax: Int
    ) -> String {
        guard let lastScalar = prevContent.unicodeScalars.last,
              let firstScalar = nextContent.unicodeScalars.first else {
            return ""
        }

        // Case A: Early word-wrap (Row i left >= 2 spare columns because nextFirstToken overflowed).
        if prevEndCol + 2 < minWrapCols {
            if lastScalar == "-", isASCIIAlphanumeric(firstScalar) {
                return ""
            }
            return " "
        }

        // Case B: Right-edge wrap (Row i filled up to the wrap margin).
        // 1. Wide CJK / fullwidth boundaries.
        if (isWideScalar(lastScalar) && isWideScalar(firstScalar))
            || isCJKOrFullwidthPunctuation(lastScalar)
            || isCJKOrFullwidthPunctuation(firstScalar) {
            return ""
        }

        let lastTok = lastWhitespaceToken(prevContent)
        let firstTok = firstWhitespaceToken(nextContent)

        // 2. Unambiguous token-glue ending on prevContent.
        if isTrailingGlueScalar(lastScalar) {
            return ""
        }

        // 3. Period / colon continuation (version numbers, file extensions, scopes, ports, URLs).
        if lastScalar == "." {
            if isASCIIDigit(firstScalar) || isASCIILowercase(firstScalar) || firstScalar == "/" {
                return ""
            }
        }
        if lastScalar == ":" {
            if firstScalar == ":" || firstScalar == "/" || isASCIIDigit(firstScalar) {
                return ""
            }
        }

        // 4. Unambiguous mid-token start on nextContent.
        if isLeadingGlueScalar(firstScalar) {
            return ""
        }
        if firstScalar == "|" {
            // `|Admin` (no space after `|`) is a mid-token continuation, whereas `| head` is a pipe.
            let afterPipe = nextContent.unicodeScalars.index(after: nextContent.unicodeScalars.startIndex)
            if afterPipe < nextContent.unicodeScalars.endIndex,
               nextContent.unicodeScalars[afterPipe] != " " {
                return ""
            }
        }

        // 5. Hex / hash / UUID continuation split mid-token.
        if lastTok.count >= 16,
           isHexOrHyphenToken(lastTok),
           (isASCIIHexDigit(firstScalar) || firstScalar == "-") {
            return ""
        }

        // 6. Overlong single token hard-wrapped at the right margin (URL, path, base64, identifier).
        let availableLineWidth = max(16, minWrapCols - prevBodyCol)
        if displayWidth(lastTok) >= availableLineWidth - 2 {
            return ""
        }

        let tightRightEdge = max(minWrapCols, observedMax - 1)
        if prevEndCol >= tightRightEdge,
           looksLikeTechnicalToken(lastTok),
           !firstTok.hasPrefix("-"),
           looksLikeTechnicalContinuation(firstTok) {
            return ""
        }

        return " "
    }

    private static func isTrailingGlueScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "/", "\\", "-", "_", "=", "~", "@", "$", "&", "?", "#", "(", "[", "<", "`":
            return true
        default:
            return false
        }
    }

    private static func isLeadingGlueScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\\", "/", "_", "=", ":", ".", ",", ";", ")", "]", ">", "?", "&":
            return true
        default:
            return false
        }
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x30 && scalar.value <= 0x39
    }

    private static func isASCIILowercase(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x61 && scalar.value <= 0x7A
    }

    private static func isASCIIUppercase(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x41 && scalar.value <= 0x5A
    }

    private static func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIDigit(scalar) || isASCIILowercase(scalar) || isASCIIUppercase(scalar)
    }

    private static func isASCIIHexDigit(_ scalar: Unicode.Scalar) -> Bool {
        isASCIIDigit(scalar)
            || (scalar.value >= 0x61 && scalar.value <= 0x66)
            || (scalar.value >= 0x41 && scalar.value <= 0x46)
    }

    private static func isHexOrHyphenToken(_ token: Substring) -> Bool {
        var hexCount = 0
        for scalar in token.unicodeScalars {
            if isASCIIHexDigit(scalar) {
                hexCount += 1
            } else if scalar != "-" {
                return false
            }
        }
        return hexCount >= 16
    }

    private static func looksLikeTechnicalToken(_ token: Substring) -> Bool {
        token.contains("/") || token.contains("\\") || token.contains("_")
            || token.contains("::") || token.contains("->")
    }

    private static func looksLikeTechnicalContinuation(_ token: Substring) -> Bool {
        if token.contains("/") || token.contains(".") || token.contains("_")
            || token.contains("::") || token.contains("->") {
            return true
        }
        var hasDigit = false
        var hasLower = false
        var hasInternalUpper = false
        for (offset, scalar) in token.unicodeScalars.enumerated() {
            if isASCIIDigit(scalar) { hasDigit = true }
            if isASCIILowercase(scalar) { hasLower = true }
            if offset > 0 && isASCIIUppercase(scalar) { hasInternalUpper = true }
        }
        return hasDigit || (hasLower && hasInternalUpper)
    }
}
