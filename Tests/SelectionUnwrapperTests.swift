import XCTest
@testable import QuickTerm

final class SelectionUnwrapperTests: XCTestCase {

    // MARK: - Must-Unwrap Cases

    func testAntigravityEarlyWordWrapBeforeLongPath() {
        let viewport = """
          open
          ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app
        """
        let selected = """
          open
          ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 120,
            isRectangular: false
        )

        let result = SelectionUnwrapper.unwrap(selected, snapshot: snapshot, isNativeSelection: true)
        XCTAssertEqual(
            result,
            "  open ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app"
        )
    }

    func testAntigravityPartialSelectionStartingAtCommandName() {
        let viewport = """
          open
          ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app
        """
        let selected = """
        open
          ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 120,
            isRectangular: false
        )

        let result = SelectionUnwrapper.unwrap(selected, snapshot: snapshot, isNativeSelection: true)
        XCTAssertEqual(
            result,
            "open ~/Library/Developer/Xcode/DerivedData/QuickTerm-ercxmbypznjauyahgfohypryvafs/Build/Products/Debug/QuickTerm.app"
        )
    }

    func testAntigravityHyphenWrapAndHexSha256Wrap() {
        // Hyphen wrap at right edge: `... — DMG SHA-\n  256: 23ae6a...`
        let hyphenRow0 = "• Built QuickTerm-1.6.26.dmg and notarized release archive — DMG SHA-"
        let hyphenRow1 = "  256: 23ae6a5909fc76ebcd323088c951e39f4012b1a357565a1e36b6ea554ed08adc"
        let hyphenViewport = "\(hyphenRow0)\n\(hyphenRow1)"
        let hyphenSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: hyphenViewport,
            paneCols: 76,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(hyphenViewport, snapshot: hyphenSnapshot, isNativeSelection: true),
            "• Built QuickTerm-1.6.26.dmg and notarized release archive — DMG SHA-256: 23ae6a5909fc76ebcd323088c951e39f4012b1a357565a1e36b6ea554ed08adc"
        )

        // Mid-hash split across two lines with no punctuation at the boundary.
        let shaRow0 = "  • SHA256: 85e71de5ccd7e37db60d8059f8e211e6be5dd72fa9bdaff226e4d58744197d"
        let shaRow1 = "    af"
        let shaViewport = "\(shaRow0)\n\(shaRow1)"
        let shaSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: shaViewport,
            paneCols: 78,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(shaViewport, snapshot: shaSnapshot, isNativeSelection: true),
            "  • SHA256: 85e71de5ccd7e37db60d8059f8e211e6be5dd72fa9bdaff226e4d58744197daf"
        )
    }

    func testKiroApprovalBoxMidCommandWrapViaOSC52AndShiftDrag() {
        let row0 = #" ┃ shell → cd app/Modules/LogiCore/Controllers; grep -n "attachments\|permission\|is_ss\|isSs\|BizType\|function"#
        let row1 = #" ┃ \|Admin::user\|PortalUser\|can(" SslcAwbProcessRecordController.php | head -120"#
        let viewport = """
         ┃ Inspect attachment and permission handling in AWB controller requires approval
        \(row0)
        \(row1)
         ┃
         ┃ ❯ Allow once
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 120,
            isRectangular: false
        )

        // Path 1: OSC 52 interior selection (kiro-cli strips the left " ┃ " gutter).
        let osc52Selected = [
            #"cd app/Modules/LogiCore/Controllers; grep -n "attachments\|permission\|is_ss\|isSs\|BizType\|function"#,
            #"\|Admin::user\|PortalUser\|can(" SslcAwbProcessRecordController.php | head -120"#
        ].joined(separator: "\n")
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(osc52Selected, snapshot: snapshot, isNativeSelection: false),
            #"cd app/Modules/LogiCore/Controllers; grep -n "attachments\|permission\|is_ss\|isSs\|BizType\|function\|Admin::user\|PortalUser\|can(" SslcAwbProcessRecordController.php | head -120"#
        )

        // Path 2: Native Shift+drag selection (Ghostty includes " ┃ " on row 1).
        let shiftDragSelected = [
            #"cd app/Modules/LogiCore/Controllers; grep -n "attachments\|permission\|is_ss\|isSs\|BizType\|function"#,
            #" ┃ \|Admin::user\|PortalUser\|can(" SslcAwbProcessRecordController.php | head -120"#
        ].joined(separator: "\n")
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(shiftDragSelected, snapshot: snapshot, isNativeSelection: true),
            #"cd app/Modules/LogiCore/Controllers; grep -n "attachments\|permission\|is_ss\|isSs\|BizType\|function\|Admin::user\|PortalUser\|can(" SslcAwbProcessRecordController.php | head -120"#
        )
    }

    func testCJKWrappedParagraphAndPartialMidLineSelection() {
        let fullRow0 = "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改"
        let fullRow1 = "  挂，这和方案的冲突保护有出入。我会继续核对版本选择、历史补跑和真实附件。"
        let viewport = "\(fullRow0)\n\(fullRow1)"
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 122,
            isRectangular: false
        )

        // Full selection across both rows.
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(viewport, snapshot: snapshot, isNativeSelection: true),
            "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改挂，这和方案的冲突保护有出入。我会继续核对版本选择、历史补跑和真实附件。"
        )

        // Partial mouse drag starting mid-Row-0 and ending mid-Row-1.
        let partialSelected = "现有明细导入器会按运单号找到其他提单的明细并改\n  挂，这和方案的冲突保护有出入。"
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(partialSelected, snapshot: snapshot, isNativeSelection: true),
            "现有明细导入器会按运单号找到其他提单的明细并改挂，这和方案的冲突保护有出入。"
        )
    }

    func testEnglishProseWithContractionPreservesWordSpace() {
        let viewport = """
            └ I need to explore the codebase before writing the design doc and DDL in docs/awb. I'm noting a couple of likely
              typos in the requirements (probably meant "attachments" and "agent_id"), and since the design touches Dcat
              admin areas, I should check the dcat-admin-development skill for guidance even though this is just a design
              phase.
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 120,
            isRectangular: false
        )

        let result = SelectionUnwrapper.unwrap(viewport, snapshot: snapshot, isNativeSelection: true)
        XCTAssertEqual(
            result,
            #"    └ I need to explore the codebase before writing the design doc and DDL in docs/awb. I'm noting a couple of likely typos in the requirements (probably meant "attachments" and "agent_id"), and since the design touches Dcat admin areas, I should check the dcat-admin-development skill for guidance even though this is just a design phase."#
        )
    }

    func testLongURLWrappedAcrossThreeLines() {
        let row0 = "  https://github.com/dannyzhu/QuickTerm/releases/download/v1.6.26/QuickTerm-1.6"
        let row1 = "  .26-arm64-universal-notarized-signed-archive-build-42-sha256-verified-releas"
        let row2 = "  e.dmg"
        let viewport = "\(row0)\n\(row1)\n\(row2)"
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 80,
            isRectangular: false
        )

        XCTAssertEqual(
            SelectionUnwrapper.unwrap(viewport, snapshot: snapshot, isNativeSelection: true),
            "  https://github.com/dannyzhu/QuickTerm/releases/download/v1.6.26/QuickTerm-1.6.26-arm64-universal-notarized-signed-archive-build-42-sha256-verified-release.dmg"
        )
    }

    func testScrollbarThumbAndTimestampSafety() {
        // Short line next to a right-edge scrollbar thumb must NOT unwrap.
        let shortWithScrollbar = "  hi" + String(repeating: " ", count: 115) + "┃\n  next line"
        let scrollbarSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: shortWithScrollbar,
            paneCols: 120,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap("  hi\n  next line", snapshot: scrollbarSnapshot, isNativeSelection: true),
            "  hi\n  next line"
        )

        // Right-aligned timestamp (e.g. Grok "9:53 PM") must NOT unwrap.
        let withTimestamp = "  hi" + String(repeating: " ", count: 108) + "9:53 PM\n  next line"
        let timestampSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: withTimestamp,
            paneCols: 120,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(withTimestamp, snapshot: timestampSnapshot, isNativeSelection: true),
            withTimestamp
        )

        // Wrapped CJK line next to a scrollbar thumb still matches OSC 52 selection and unwraps.
        let cjkRow0 = "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改   ┃"
        let cjkRow1 = "  挂，这和方案的冲突保护有出入。" + String(repeating: " ", count: 85) + "┃"
        let cjkViewport = "\(cjkRow0)\n\(cjkRow1)"
        let cjkOSC52 = "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改\n  挂，这和方案的冲突保护有出入。"
        let cjkSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: cjkViewport,
            paneCols: 122,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(cjkOSC52, snapshot: cjkSnapshot, isNativeSelection: false),
            "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改挂，这和方案的冲突保护有出入。"
        )
    }

    // MARK: - Negative Cases (Must Preserve Newlines)

    func testTwoSeparateShortShellCommandsStaySeparate() {
        let text = """
          cd ~/Documents/workspace/quickterm
          xcodebuild -project QuickTerm.xcodeproj -scheme QuickTerm build
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: text,
            paneCols: 120,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(text, snapshot: snapshot, isNativeSelection: true),
            text
        )
    }

    func testMultiLineCodeBlockStaysIntact() {
        let code = """
        func greet(name: String) -> String {
            return "Hello, \\(name)"
        }
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: code,
            paneCols: 120,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(code, snapshot: snapshot, isNativeSelection: true),
            code
        )
    }

    func testBulletNumberedAndTreeListsStaySeparate() {
        let bullets = """
        • First item in the list with enough text to sit comfortably in the pane
        • Second item in the list
        11. other: fallback classification when no previous rule matches the document
        12. track counts of the four primary document types on SslcAwbProcessRecord
          └ Read SslcAwbProcessRecordController.php
          └ Read AwbRecordsImportForm.php
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: bullets,
            paneCols: 80,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(bullets, snapshot: snapshot, isNativeSelection: true),
            bullets
        )
    }

    func testRipgrepLineNumberedOutputStaysSeparate() {
        let rgOutput = """
          115:     public function importAwbRecords($file_path, $disk, $created_by_user_id)
          361:         DB::connection('ss_one_link_db')->transaction(function () use ($awbs) {
          394:             \\App\\Jobs\\ArtisanCommandJob::dispatch($command);
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: rgOutput,
            paneCols: 90,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(rgOutput, snapshot: snapshot, isNativeSelection: true),
            rgOutput
        )
    }

    func testTablesAndBoxBordersStayIntact() {
        let boxTable = """
        ┌──────────────┬──────────────┐
        │ Column A     │ Column B     │
        ├──────────────┼──────────────┤
        │ Value 1      │ Value 2      │
        └──────────────┴──────────────┘
        """
        let boxSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: boxTable,
            paneCols: 40,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(boxTable, snapshot: boxSnapshot, isNativeSelection: true),
            boxTable
        )

        let mdTable = """
        | Key                  | Value                |
        | -------------------- | -------------------- |
        | copy-on-select       | clipboard            |
        """
        let mdSnapshot = SelectionUnwrapper.Snapshot(
            viewportText: mdTable,
            paneCols: 50,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(mdTable, snapshot: mdSnapshot, isNativeSelection: true),
            mdTable
        )
    }

    func testBlankLineParagraphSeparatorsArePreserved() {
        let row0 = "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改"
        let row1 = "  挂，这和方案的冲突保护有出入。"
        let row3 = "  第二段独立内容。"
        let text = "\(row0)\n\(row1)\n\n\(row3)"
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: text,
            paneCols: 122,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(text, snapshot: snapshot, isNativeSelection: true),
            "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改挂，这和方案的冲突保护有出入。\n\n  第二段独立内容。"
        )
    }

    func testRectangularSelectionIsNeverUnwrapped() {
        let row0 = "• 本地 MySQL 核实了 139 封邮件、203 个附件，以及明细运单号的全局唯一约束。现有明细导入器会按运单号找到其他提单的明细并改"
        let row1 = "  挂，这和方案的冲突保护有出入。"
        let text = "\(row0)\n\(row1)"
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: text,
            paneCols: 122,
            isRectangular: true
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(text, snapshot: snapshot, isNativeSelection: true),
            text
        )
    }

    func testUnmatchedOSC52PayloadIsLeftUntouched() {
        // Off-screen Markdown / code copied via /copy OSC 52 does not match visible viewport rows.
        let viewport = "  Copied last response to clipboard.\n  ❯ "
        let osc52Payload = """
        Here is a long summary line that happens to reach around eighty characters in raw markdown
        followed by another line from off-screen export.
        """
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 80,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(osc52Payload, snapshot: snapshot, isNativeSelection: false),
            osc52Payload
        )
    }

    func testSingleLineWithTrailingNewlinePreserved() {
        let single = "  hello world\n"
        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: "  hello world",
            paneCols: 80,
            isRectangular: false
        )
        XCTAssertEqual(
            SelectionUnwrapper.unwrap(single, snapshot: snapshot, isNativeSelection: true),
            single
        )
    }

    func testShellLineContinuationAtRightMarginPreservesNewlineWhileUnwrappingSoftWrap() {
        let viewport = [
            #"    mkdir -p /tmp/quickterm-debug && \"#,
            #"    cp -n ~/.config/quickterm/config.toml /tmp/quickterm-debug/config.toml 2>/dev/null ||"#,
            #"    true && \"#,
            #"    open -n -a /Users/Danny/Documents/workspace/quickterm/build/debug/QuickTerm.app --args \"#,
            #"      --config-file /tmp/quickterm-debug/config.toml \"#,
            #"      --state-file /tmp/quickterm-debug/state.json \"#,
            #"      --control-socket /tmp/quickterm-debug/control.sock \"#,
            #"      --log-file /tmp/quickterm-debug/diagnostics.log"#
        ].joined(separator: "\n")

        let expected = [
            #"    mkdir -p /tmp/quickterm-debug && \"#,
            #"    cp -n ~/.config/quickterm/config.toml /tmp/quickterm-debug/config.toml 2>/dev/null || true && \"#,
            #"    open -n -a /Users/Danny/Documents/workspace/quickterm/build/debug/QuickTerm.app --args \"#,
            #"      --config-file /tmp/quickterm-debug/config.toml \"#,
            #"      --state-file /tmp/quickterm-debug/state.json \"#,
            #"      --control-socket /tmp/quickterm-debug/control.sock \"#,
            #"      --log-file /tmp/quickterm-debug/diagnostics.log"#
        ].joined(separator: "\n")

        let snapshot = SelectionUnwrapper.Snapshot(
            viewportText: viewport,
            paneCols: 94,
            isRectangular: false
        )

        XCTAssertEqual(
            SelectionUnwrapper.unwrap(viewport, snapshot: snapshot, isNativeSelection: true),
            expected
        )
    }
}
