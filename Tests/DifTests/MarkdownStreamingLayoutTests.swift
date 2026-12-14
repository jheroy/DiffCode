import AppKit
import SwiftUI
import XCTest
@testable import DifKit

final class MarkdownStreamingLayoutTests: XCTestCase {
    // MARK: - 1. 流式自适应追赶匀流缓冲

    func testRevealBufferCatchUpAndMinimumRatesAndDeltaClamp() {
        var buffer = MarkdownStreamingRevealBuffer(immediateThresholdBytes: 0)
        // Small backlog uses 240 B/s floor (`30 / 0.25 = 120 < 240`).
        let smallTarget = String(repeating: "a", count: 40)
        buffer.update(target: smallTarget, isStreaming: true)
        XCTAssertEqual(buffer.effectiveBytesPerSecond(), 240.0, accuracy: 0.001)

        // Large backlog accelerates proportionally (`1000 / 0.25 = 4000 B/s`).
        let largeTarget = String(repeating: "x ", count: 500) // 1000 bytes
        var fastBuffer = MarkdownStreamingRevealBuffer(immediateThresholdBytes: 0)
        fastBuffer.update(target: largeTarget, isStreaming: true)
        XCTAssertEqual(fastBuffer.effectiveBytesPerSecond(), 4000.0, accuracy: 0.001)

        // Oversized frame delta (`dt > 0.1s`) clamps to `0.016s` (~64 bytes out of 1000, never dumping all at once).
        let afterClampedTick = fastBuffer.advance(dt: 0.8)
        XCTAssertGreaterThan(afterClampedTick.utf8.count, 0)
        XCTAssertLessThan(afterClampedTick.utf8.count, 160)
        XCTAssertTrue(fastBuffer.hasPendingBacklog)
    }

    func testRevealBufferUTF8WordCJKAndImmediateSyncBoundaries() {
        let mixed = "你好世界 hello **markdown** 🚀🎉\nNext line"
        var buffer = MarkdownStreamingRevealBuffer(immediateThresholdBytes: 0)
        buffer.update(target: mixed, isStreaming: true)

        var previousLen = 0
        for _ in 0..<40 {
            let current = buffer.advance(dt: 0.016)
            XCTAssertTrue(mixed.hasPrefix(current))
            XCTAssertGreaterThanOrEqual(current.utf8.count, previousLen)
            previousLen = current.utf8.count
            // Never split UTF-8 scalar or `**` run.
            if current.hasSuffix("*") {
                XCTAssertTrue(current.hasSuffix("**"))
            }
            if !buffer.hasPendingBacklog {
                break
            }
        }
        XCTAssertEqual(buffer.displayedText, mixed)

        // Non-prefix replacement syncs immediately.
        buffer.update(target: "Replaced message content", isStreaming: true)
        XCTAssertEqual(buffer.displayedText, "Replaced message content")
        XCTAssertFalse(buffer.hasPendingBacklog)

        // Non-streaming or reduce-motion reveals immediately with zero delay.
        var instant = MarkdownStreamingRevealBuffer(immediateThresholdBytes: 0)
        instant.update(target: mixed, isStreaming: false)
        XCTAssertEqual(instant.displayedText, mixed)

        var reduced = MarkdownStreamingRevealBuffer(immediateThresholdBytes: 0)
        reduced.update(target: mixed, isStreaming: true, reduceMotion: true)
        XCTAssertEqual(reduced.displayedText, mixed)
    }

    // MARK: - 2. 动态表格流式防闪切与稳宽

    func testStreamingParserWithholdsPrefixAndUnformedTableRowsAndLocksColumns() {
        // 1. Isolated 1~3 char syntax prefixes withheld outside fences.
        XCTAssertEqual(MarkdownDocumentParser.parse("|", isStreaming: true), [])
        XCTAssertEqual(MarkdownDocumentParser.parse("---", isStreaming: true), [])
        XCTAssertEqual(MarkdownDocumentParser.parse("| -", isStreaming: true), [])

        // 2. Unformed header + partial delimiter withheld so raw pipes never flash as paragraph.
        XCTAssertEqual(MarkdownDocumentParser.parse("| ColA | ColB |\n", isStreaming: true), [])
        XCTAssertEqual(MarkdownDocumentParser.parse("| ColA | ColB |\n| --- | ", isStreaming: true), [])

        let withIntro = MarkdownDocumentParser.parse("Intro text\n| ColA | ColB |\n| --- |", isStreaming: true)
        XCTAssertEqual(withIntro, [.paragraph(text: "Intro text")])

        // 3. Mismatched column counts do not prematurely form a table.
        let mismatched = MarkdownDocumentParser.parse("| A | B | C |\n| --- | --- |", isStreaming: true)
        XCTAssertEqual(mismatched, [])

        // 4. Trailing empty cell in streaming delimiter (`| --- | --- | |`) does not revert formed table.
        let trailingPipeDelimiter = MarkdownDocumentParser.parse("| A | B |\n| --- | --- | |", isStreaming: true)
        XCTAssertEqual(trailingPipeDelimiter.count, 1)
        if case let .table(headers, _, _) = trailingPipeDelimiter.first {
            XCTAssertEqual(headers, ["A", "B"])
        } else {
            XCTFail("Expected .table to remain intact during trailing pipe delimiter")
        }

        // 5. Once table forms, column count locks to headers.count; partial non-pipe data line does not spawn temp paragraph.
        let partialNonPipeRow = """
        | Name | Value |
        | :--- | :--- |
        | Alpha | 1 |
        Beta
        """
        let stableBlocks = MarkdownDocumentParser.parse(partialNonPipeRow, isStreaming: true)
        XCTAssertEqual(stableBlocks.count, 1)
        guard case let .table(headers, _, rows) = stableBlocks[0] else {
            return XCTFail("Expected single .table without trailing temp paragraph, got \(stableBlocks)")
        }
        XCTAssertEqual(headers.count, 2)
        XCTAssertEqual(rows, [["Alpha", "1"]])

        // 6. Partial pipe row pads missing cells and ignores extra cells beyond locked columnCount.
        let partialPipeRow = """
        | Name | Value |
        | :--- | :--- |
        | Alpha | 1 |
        | Beta
        """
        let paddedBlocks = MarkdownDocumentParser.parse(partialPipeRow, isStreaming: true)
        if case let .table(_, _, paddedRows) = paddedBlocks.first {
            XCTAssertEqual(paddedRows, [["Alpha", "1"], ["Beta", ""]])
        } else {
            XCTFail("Expected .table")
        }

        // 7. Streaming cursor finalization recovers full non-streaming parse.
        let cursor = MarkdownStreamingParserCursor()
        let fullTable = "| Name | Value |\n| :--- | :--- |\n| Alpha | 1 |"
        _ = cursor.update(with: fullTable, isStreaming: true)
        XCTAssertEqual(cursor.finalizeIfMatching(fullTable), MarkdownDocumentParser.parse(fullTable, isStreaming: false))
    }

    @MainActor
    func testUnclosedLinkEstimationHighWatermarkAndSmoothColumnAllocation() {
        let closedCell = "[说明文档](https://example.com/very/long/path/to/file.swift#L120)"
        let unclosedCell = "[说明文档](https://example.com/very/long/path/to/file.swift#L120"
        let closedWidth = MarkdownTableColumnLayout.estimatedCellWidth(closedCell, fontSize: 13)
        let unclosedWidth = MarkdownTableColumnLayout.estimatedCellWidth(unclosedCell, fontSize: 13)
        XCTAssertEqual(unclosedWidth, closedWidth, accuracy: 0.01)

        // High-watermark desired width memory is monotonic during streaming and resets after completion.
        var memory = MarkdownTableStreamingWidthMemory()
        let w1 = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
            headers: ["Col1", "Col2", "Col3"],
            rows: [["short", "medium text value", "long description text here"]],
            availableWidth: 520,
            fontSize: 13,
            isStreaming: true,
            memory: &memory
        )
        let w2 = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
            headers: ["Col1", "Col2", "Col3"],
            rows: [["short", "longer text value that grows wide", "long description text here"]],
            availableWidth: 520,
            fontSize: 13,
            isStreaming: true,
            memory: &memory
        )
        XCTAssertNotNil(w1)
        XCTAssertNotNil(w2)
        let prevWater = memory.highWaterDesiredWidths
        let w3 = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
            headers: ["Col1", "Col2", "Col3"],
            rows: [["short", "shorter", "long description text here"]],
            availableWidth: 520,
            fontSize: 13,
            isStreaming: true,
            memory: &memory
        )
        XCTAssertNotNil(w3)
        for idx in prevWater.indices {
            XCTAssertGreaterThanOrEqual(memory.highWaterDesiredWidths[idx], prevWater[idx])
        }
        _ = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
            headers: ["Col1", "Col2", "Col3"],
            rows: [["short", "shorter", "long description text here"]],
            availableWidth: 520,
            fontSize: 13,
            isStreaming: false,
            memory: &memory
        )
        XCTAssertTrue(memory.highWaterDesiredWidths.isEmpty)

        // Continuous allocation has no 180pt cliff jump.
        let beforeThreshold = MarkdownTableColumnLayout.allocateColumnWidths(
            desiredWidths: [178, 320, 320],
            availableWidth: 560
        )!
        let afterThreshold = MarkdownTableColumnLayout.allocateColumnWidths(
            desiredWidths: [182, 320, 320],
            availableWidth: 560
        )!
        for i in 0..<3 {
            XCTAssertLessThan(abs(beforeThreshold[i] - afterThreshold[i]), 6.0)
        }
    }

    // MARK: - 3. 动态 Mermaid 流式稳定渲染与 68% 视口限高

    func testMermaidStreamingHalfLineTrimThrottleFallbackAndOrientationLock() throws {
        // Half-line trimming when fence is open.
        XCTAssertEqual(MermaidDiagramParser.streamingInspectSource(for: "flowchart LR", isOpenFence: true), "")
        XCTAssertEqual(
            MermaidDiagramParser.streamingInspectSource(for: "flowchart LR\nA --> B\nC[\"hel", isOpenFence: true),
            "flowchart LR\nA --> B"
        )

        var stabilizer = MermaidStreamingStabilizer(throttleInterval: 0.25)
        // First valid lines draw immediately.
        let r1 = stabilizer.evaluate(
            code: "flowchart LR\nA --> B\nC[\"partial",
            isOpenFence: true,
            isStreaming: true,
            now: 10.0
        )
        XCTAssertNotNil(r1.diagram)
        XCTAssertNil(r1.deferredRefreshDelay)

        // Within 250ms throttle window, incremental update returns cached diagram and requests deferred refresh.
        let r2 = stabilizer.evaluate(
            code: "flowchart LR\nA --> B\nB --> C\n",
            isOpenFence: true,
            isStreaming: true,
            now: 10.05
        )
        XCTAssertEqual(r2.diagram, r1.diagram)
        XCTAssertNotNil(r2.deferredRefreshDelay)

        // After 250ms, even if a newly completed line has an unclosed quote (`.incomplete`), keep cached diagram!
        let r3 = stabilizer.evaluate(
            code: "flowchart LR\nA --> B\nC[\"broken quote\n",
            isOpenFence: true,
            isStreaming: true,
            now: 10.30
        )
        XCTAssertEqual(r3.diagram, r1.diagram)

        // Closing fence immediately parses full code without waiting for throttle.
        let r4 = stabilizer.evaluate(
            code: "flowchart LR\nA --> B\nB --> C",
            isOpenFence: false,
            isStreaming: true,
            now: 10.32
        )
        XCTAssertNotNil(r4.diagram)
        XCTAssertNil(r4.deferredRefreshDelay)

        // Orientation stays locked (`LR`) while fence is open (`allowOrientationFlip: false`), flips once closed.
        let wideLRSource = """
        flowchart LR
            A[Step One With Long Label] --> B[Step Two With Long Label]
            B --> C[Step Three With Long Label]
        """
        let rawLR = try XCTUnwrap(MermaidDiagramParser.parse(wideLRSource))
        let streamingLocked = MermaidDiagramView.responsiveDiagram(
            for: rawLR,
            availableWidth: 420,
            allowOrientationFlip: false
        )
        if case let .flowchart(fc) = streamingLocked {
            XCTAssertEqual(fc.direction, .lr)
        } else {
            XCTFail("Expected flowchart")
        }
        let closedFlipped = MermaidDiagramView.responsiveDiagram(
            for: rawLR,
            availableWidth: 420,
            allowOrientationFlip: true
        )
        if case let .flowchart(fc) = closedFlipped {
            XCTAssertEqual(fc.direction, .td)
        } else {
            XCTFail("Expected flowchart")
        }

        // 68% viewport height cap clamped to 280...680pt and proportional zoom scaling.
        XCTAssertEqual(MermaidDiagramView.clampedInlineMaxHeight(forViewportHeight: 300), 280, accuracy: 0.01)
        XCTAssertEqual(MermaidDiagramView.clampedInlineMaxHeight(forViewportHeight: 700), 476, accuracy: 0.01)
        XCTAssertEqual(MermaidDiagramView.clampedInlineMaxHeight(forViewportHeight: 1200), 680, accuracy: 0.01)

        let maxH = MermaidDiagramView.clampedInlineMaxHeight(forViewportHeight: 700) // 476
        let tallScale = MermaidDiagramView.inlineFitZoomScale(for: CGSize(width: 400, height: 952), maxHeight: maxH)
        XCTAssertEqual(tallScale, 0.5, accuracy: 0.001)
        XCTAssertEqual(MermaidDiagramView.inlineFitZoomScale(for: CGSize(width: 400, height: 300), maxHeight: maxH), 1.0, accuracy: 0.001)
    }

    func testReviewRegressionFixesForTableMermaidAndStreamingGates() {
        // 1. Plain trailing numbers must not be withheld by the first streaming gate, while "1." still is.
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("The answer is:\n42"),
            "The answer is:\n42"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("Steps:\n1."),
            "Steps:"
        )

        // 1b. Ordered list continuation digits & empty inline-prefix items must be withheld to avoid flicker.
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **彻底修好（推荐）**：说明\n2"),
            "1. **彻底修好（推荐）**：说明"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **彻底修好（推荐）**：说明\n\n2"),
            "1. **彻底修好（推荐）**：说明\n"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **彻底修好（推荐）**：说明\n   第二行续行\n2"),
            "1. **彻底修好（推荐）**：说明\n   第二行续行"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **方案一**\n   - 优点 A\n2"),
            "1. **方案一**\n   - 优点 A"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. 标题\n\n   第二段缩进说明\n2"),
            "1. 标题\n\n   第二段缩进说明"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. 步骤一\n   ```sh\n   echo 1\n   ```\n2"),
            "1. 步骤一\n   ```sh\n   echo 1\n   ```"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("9. 第九项\n1"),
            "9. 第九项"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("9. 第九项\n10"),
            "9. 第九项"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **彻底修好（推荐）**：说明\n2. **"),
            "1. **彻底修好（推荐）**：说明"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. **彻底修好（推荐）**：说明\n2. **只"),
            "1. **彻底修好（推荐）**：说明\n2. **只"
        )
        // Non-matching indent, table boundary, or unrelated numbers must NOT be withheld.
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. First\n\nParagraph\n42"),
            "1. First\n\nParagraph\n42"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("- 说明\n  1. 子项\n42"),
            "- 说明\n  1. 子项\n42"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. Item\n| A | B |\n| --- | --- |\n| x | y |\n2"),
            "1. Item\n| A | B |\n| --- | --- |\n| x | y |\n2"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("1. 计算 21 * 2\n\n42"),
            "1. 计算 21 * 2\n\n42"
        )
        XCTAssertEqual(
            MarkdownDocumentParser.streamingVisibleMarkdown("2. 结论\n\n2026"),
            "2. 结论\n\n2026"
        )

        // 1c. Streaming inline emphasis healing edge cases.
        let halfClosedBold = MarkdownInlineRichParser.parse("**彻底修好*", isStreaming: true)
        XCTAssertEqual(halfClosedBold.count, 1)
        XCTAssertEqual(halfClosedBold[0].text, "彻底修好")
        XCTAssertTrue(halfClosedBold[0].style.isBold)

        let halfClosedBoldItalic1 = MarkdownInlineRichParser.parse("***彻底修好*", isStreaming: true)
        XCTAssertEqual(halfClosedBoldItalic1.count, 1)
        XCTAssertEqual(halfClosedBoldItalic1[0].text, "彻底修好")
        XCTAssertTrue(halfClosedBoldItalic1[0].style.isBold && halfClosedBoldItalic1[0].style.isItalic)

        let halfClosedBoldItalic2 = MarkdownInlineRichParser.parse("***彻底修好**", isStreaming: true)
        XCTAssertEqual(halfClosedBoldItalic2.count, 1)
        XCTAssertEqual(halfClosedBoldItalic2[0].text, "彻底修好")
        XCTAssertTrue(halfClosedBoldItalic2[0].style.isBold && halfClosedBoldItalic2[0].style.isItalic)

        let halfClosedStrike = MarkdownInlineRichParser.parse("~~删除线~", isStreaming: true)
        XCTAssertEqual(halfClosedStrike.count, 1)
        XCTAssertEqual(halfClosedStrike[0].text, "删除线")
        XCTAssertTrue(halfClosedStrike[0].style.isStrikethrough)

        let tripleTilde = MarkdownInlineRichParser.parse("~~text~~~", isStreaming: true)
        XCTAssertEqual(tripleTilde.map(\.text).joined(), "~~text~~~")

        let nestedStrikeBold = MarkdownInlineRichParser.parse("~~deleted **bold~", isStreaming: true)
        XCTAssertTrue(nestedStrikeBold.allSatisfy(\.style.isStrikethrough))
        XCTAssertTrue(nestedStrikeBold.contains(where: { $0.text == "bold~" && $0.style.isBold }))

        XCTAssertEqual(MarkdownInlineRichParser.parse("****", isStreaming: true).map(\.text).joined(), "****")
        XCTAssertEqual(MarkdownInlineRichParser.parse("*****", isStreaming: true).map(\.text).joined(), "*****")

        // 1d. Native streaming cursor must not split a loose ordered list on trailing continuation digits.
        let looseCursor = MarkdownStreamingParserCursor()
        let looseDoc = "1. 第一项\n\n2. 第二项"
        for endIdx in looseDoc.indices {
            let prefix = String(looseDoc[...endIdx])
            let updated = looseCursor.update(with: prefix, isStreaming: true)
            let combined = updated.committed + updated.tail
            XCTAssertLessThanOrEqual(combined.count, 1)
            if case let .list(ordered, _, items)? = combined.first {
                XCTAssertTrue(ordered)
                XCTAssertFalse(items.contains(where: { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
            }
        }
        let finalizedLoose = looseCursor.finalizeIfMatching(looseDoc) ?? []
        XCTAssertEqual(finalizedLoose.count, 1)
        if case let .list(ordered, startIndex, items)? = finalizedLoose.first {
            XCTAssertTrue(ordered)
            XCTAssertEqual(startIndex, 1)
            XCTAssertEqual(items.map(\.text), ["第一项", "第二项"])
        } else {
            XCTFail("Expected single continuous ordered list after loose streaming")
        }

        // 2. Trailing unformed pipe header right after a list must be withheld without flashing raw pipes.
        let listThenPipe = MarkdownDocumentParser.parse("- Item 1\n| ColA | ColB |\n", isStreaming: true)
        if case let .list(_, _, items)? = listThenPipe.last {
            XCTAssertEqual(items.count, 1)
            XCTAssertFalse(items[0].text.contains("| ColA"))
        } else {
            XCTFail("Expected list without raw pipe header")
        }

        // 2b. Already-formed nested table inside a list item must NOT be wiped during streaming.
        let listWithFormedTable = MarkdownDocumentParser.parse(
            "- Step 1\n\n  | A | B |\n  | --- | --- |\n  | 1 | 2 |",
            isStreaming: true
        )
        if case let .list(_, _, items)? = listWithFormedTable.last,
           case let .table(headers, _, rows)? = items.last?.children.last {
            XCTAssertEqual(headers, ["A", "B"])
            XCTAssertEqual(rows, [["1", "2"]])
        } else {
            XCTFail("Expected formed nested table inside list to remain intact during streaming")
        }

        // 3. Nested open fence inside blockquote / list propagates openFenceBlockIndices (with and without trailing newline).
        let quotedMermaid = MarkdownDocumentParser.parseDetailed("> ```mermaid\n> flowchart TD\n> A --> B\n", isStreaming: true)
        XCTAssertTrue(quotedMermaid.openFenceBlockIndices.contains(0))
        let listedMermaid = MarkdownDocumentParser.parseDetailed("- Step 1\n  ```mermaid\n  flowchart TD\n  A --> B\n", isStreaming: true)
        XCTAssertTrue(listedMermaid.openFenceBlockIndices.contains(0))

        // 4. Wide tables must not pollute adaptive memory or bypass the 560pt scrollable cap.
        var adaptiveMem = MarkdownTableStreamingWidthMemory()
        var scrollableMem = MarkdownTableStreamingWidthMemory()
        let wideHeaders = ["C1", "C2", "C3", "C4", "C5", "C6"]
        let hugeCell = String(repeating: "longword ", count: 200)
        let wideRows = [[hugeCell, "b", "c", "d", "e", "f"]]
        let adaptiveResult = MarkdownTableColumnLayout.resolveStreamingColumnWidths(
            headers: wideHeaders,
            rows: wideRows,
            availableWidth: 400,
            fontSize: 13,
            isStreaming: true,
            memory: &adaptiveMem
        )
        XCTAssertNil(adaptiveResult)
        XCTAssertTrue(adaptiveMem.highWaterDesiredWidths.isEmpty)
        let scrollableResult = MarkdownTableColumnLayout.resolveScrollableColumnWidths(
            headers: wideHeaders,
            rows: wideRows,
            minTotalWidth: 400,
            fontSize: 13,
            isStreaming: true,
            memory: &scrollableMem
        )
        XCTAssertLessThanOrEqual(scrollableResult[0], 560.0 + 0.01)

        // 5. Same-column-count table with different headers resets high-watermark memory.
        _ = adaptiveMem.merge(desiredWidths: [280, 140], headers: ["OldA", "OldB"], isStreaming: true)
        let switched = adaptiveMem.merge(desiredWidths: [100, 120], headers: ["NewA", "NewB"], isStreaming: true)
        XCTAssertEqual(switched, [100, 120])

        // 6. Non-prefix Mermaid replacement (including transition through empty string `""`) clears previous cached diagram immediately.
        var stabilizer = MermaidStreamingStabilizer(throttleInterval: 0.25)
        let first = stabilizer.evaluate(
            code: "flowchart TD\nA --> B\n",
            isOpenFence: true,
            isStreaming: true,
            now: 1.0
        )
        XCTAssertNotNil(first.diagram)
        let atEmpty = stabilizer.evaluate(
            code: "",
            isOpenFence: true,
            isStreaming: true,
            now: 1.02
        )
        XCTAssertNil(atEmpty.diagram)
        let replaced = stabilizer.evaluate(
            code: "sequenceDiagram\n",
            isOpenFence: true,
            isStreaming: true,
            now: 1.05
        )
        XCTAssertNil(replaced.diagram)
    }

    @MainActor
    func testTableScrollWheelForwardingMermaidInlineFitAndMarkdownPreviewContextMenu() throws {
        // 1. Table scrollWheel forwarding: never bypass outer scroll view when not wrapped in inner horizontal ScrollView.
        XCTAssertFalse(
            MarkdownNativeTableRepresentable.TableCanvasNSView.shouldForwardScrollWheelToOuterResponder(
                hasHorizontalScrollWrapper: false,
                allowsHorizontalScroll: false,
                hasOuterEnclosingScrollView: false,
                enclosesVerticalScroll: true,
                enclosingDocHeight: 1600,
                enclosingVisibleHeight: 600,
                scrollingDeltaX: 0,
                scrollingDeltaY: -12
            )
        )
        XCTAssertTrue(
            MarkdownNativeTableRepresentable.TableCanvasNSView.shouldForwardScrollWheelToOuterResponder(
                hasHorizontalScrollWrapper: true,
                allowsHorizontalScroll: false,
                hasOuterEnclosingScrollView: true,
                enclosesVerticalScroll: false,
                enclosingDocHeight: 220,
                enclosingVisibleHeight: 220,
                scrollingDeltaX: 0,
                scrollingDeltaY: -10
            )
        )
        XCTAssertTrue(
            MarkdownNativeTableRepresentable.TableCanvasNSView.shouldForwardScrollWheelToOuterResponder(
                hasHorizontalScrollWrapper: true,
                allowsHorizontalScroll: true,
                hasOuterEnclosingScrollView: true,
                enclosesVerticalScroll: false,
                enclosingDocHeight: 240,
                enclosingVisibleHeight: 225,
                scrollingDeltaX: 0,
                scrollingDeltaY: -10
            )
        )
        XCTAssertFalse(
            MarkdownNativeTableRepresentable.TableCanvasNSView.shouldForwardScrollWheelToOuterResponder(
                hasHorizontalScrollWrapper: true,
                allowsHorizontalScroll: true,
                hasOuterEnclosingScrollView: true,
                enclosesVerticalScroll: false,
                enclosingDocHeight: 220,
                enclosingVisibleHeight: 220,
                scrollingDeltaX: -14,
                scrollingDeltaY: 0
            )
        )

        // 2. Mermaid inline fit layout accounts for outer padding (20pt) so scaled/near-limit diagrams do not spawn a tiny vertical scrollbar.
        let sampleFlowchart = try XCTUnwrap(MermaidDiagramParser.parse("flowchart TD\nA --> B\nB --> C\nC --> D"))
        let sampleNatural = MermaidDiagramView.preferredContentSize(for: sampleFlowchart, zoomScale: 1.0)
        // Use a `maxInlineHeight` right above `sampleNatural.height` (within the 20pt padding zone):
        // previously `measured + 20 > maxInlineHeight + 1` spawned a 1-20px scrollbar; now it scales cleanly inside `maxInlineHeight - 20`.
        let nearLimitMaxH = sampleNatural.height + 6
        let fitNearLimit = MermaidDiagramView.resolvedInlineFitLayout(
            for: sampleFlowchart,
            naturalSize: sampleNatural,
            maxInlineHeight: nearLimitMaxH,
            innerViewportWidth: 500,
            outerPadding: 10
        )
        XCTAssertLessThan(fitNearLimit.zoomScale, 1.0)
        XCTAssertLessThanOrEqual(fitNearLimit.scaledContentSize.height + 20, nearLimitMaxH + 2.0)
        XCTAssertFalse(fitNearLimit.needsVerticalScroll)
        XCTAssertFalse(fitNearLimit.needsHorizontalScroll)

        let tallFlowchart = try XCTUnwrap(MermaidDiagramParser.parse(
            "flowchart TD\n" + (0..<12).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        ))
        let tallNatural = MermaidDiagramView.preferredContentSize(for: tallFlowchart, zoomScale: 1.0)
        let fitTall = MermaidDiagramView.resolvedInlineFitLayout(
            for: tallFlowchart,
            naturalSize: tallNatural,
            maxInlineHeight: 480,
            innerViewportWidth: 500,
            outerPadding: 10
        )
        XCTAssertLessThan(fitTall.zoomScale, 1.0)
        XCTAssertLessThanOrEqual(fitTall.scaledContentSize.height + 20, 480 + 2.0)
        XCTAssertFalse(fitTall.needsVerticalScroll)

        let extremeSeq = try XCTUnwrap(MermaidDiagramParser.parse(
            "sequenceDiagram\n" + (0..<180).map { "A->>B: Step \($0)" }.joined(separator: "\n")
        ))
        let extremeNatural = MermaidDiagramView.preferredContentSize(for: extremeSeq, zoomScale: 1.0)
        let fitExtreme = MermaidDiagramView.resolvedInlineFitLayout(
            for: extremeSeq,
            naturalSize: extremeNatural,
            maxInlineHeight: 400,
            innerViewportWidth: 500,
            outerPadding: 10
        )
        XCTAssertTrue(fitExtreme.needsVerticalScroll)

        // 3. Markdown preview path info and NSMenu items for in-project and external files.
        let projectRoot = URL(fileURLWithPath: "/tmp/dif-md-preview-proj", isDirectory: true)
        let inProjectReq = DiffRequest(
            root: projectRoot,
            path: "docs/guide.md",
            oldPath: nil,
            kind: nil,
            source: .file
        )
        let inProjectInfo = try XCTUnwrap(
            MarkdownPreviewFilePathInfo.resolve(request: inProjectReq, projectRootURL: projectRoot)
        )
        XCTAssertEqual(inProjectInfo.relativePath, "docs/guide.md")
        XCTAssertEqual(inProjectInfo.absolutePath, "/tmp/dif-md-preview-proj/docs/guide.md")

        let inProjectItems = inProjectInfo.makeNSMenuItems(onRevealInFinder: { _ in }, onCopyPath: { _ in })
        let inProjectTitles = inProjectItems.filter { !$0.isSeparatorItem }.map(\.title)
        XCTAssertEqual(inProjectTitles.count, 3)
        XCTAssertEqual(inProjectTitles[0], L("Reveal in Finder", "在 Finder 中显示"))
        XCTAssertEqual(inProjectTitles[1], L("Copy Relative Path", "复制相对工程路径"))
        XCTAssertEqual(inProjectTitles[2], L("Copy Absolute Path", "复制绝对路径"))

        let outsideReq = DiffRequest(
            root: URL(fileURLWithPath: "/tmp/other-dir", isDirectory: true),
            path: "note.md",
            oldPath: nil,
            kind: nil,
            source: .externalFile(displayPath: "/tmp/other-dir/note.md", workspaceRoot: nil)
        )
        let outsideInfo = try XCTUnwrap(
            MarkdownPreviewFilePathInfo.resolve(request: outsideReq, projectRootURL: projectRoot)
        )
        XCTAssertNil(outsideInfo.relativePath)
        XCTAssertEqual(outsideInfo.absolutePath, "/tmp/other-dir/note.md")
        let outsideTitles = outsideInfo.makeNSMenuItems(onRevealInFinder: { _ in }, onCopyPath: { _ in })
            .filter { !$0.isSeparatorItem }
            .map(\.title)
        XCTAssertEqual(outsideTitles, [
            L("Reveal in Finder", "在 Finder 中显示"),
            L("Copy Absolute Path", "复制绝对路径"),
        ])

        // 4. AppKit text / table / Mermaid views expose document context menu items even without selection.
        let coordinator = AlmaMarkdownSelectionCoordinator()
        coordinator.makeDocumentContextMenuItems = {
            inProjectInfo.makeNSMenuItems(onRevealInFinder: { _ in }, onCopyPath: { _ in })
        }
        let dummyEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1.0
            )
        )

        let textView = AlmaSelectableMarkdownText.SelectableTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        textView.selectionCoordinator = coordinator
        let textMenuTitles = try XCTUnwrap(textView.menu(for: dummyEvent)).items.map(\.title)
        XCTAssertTrue(textMenuTitles.contains(L("Reveal in Finder", "在 Finder 中显示")))
        XCTAssertTrue(textMenuTitles.contains(L("Copy Relative Path", "复制相对工程路径")))
        XCTAssertTrue(textMenuTitles.contains(L("Copy Absolute Path", "复制绝对路径")))

        let tableView = MarkdownNativeTableRepresentable.TableCanvasNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        tableView.selectionCoordinator = coordinator
        let tableMenuTitles = try XCTUnwrap(tableView.menu(for: dummyEvent)).items.map(\.title)
        XCTAssertTrue(tableMenuTitles.contains(L("Reveal in Finder", "在 Finder 中显示")))
        XCTAssertTrue(tableMenuTitles.contains(L("Copy Relative Path", "复制相对工程路径")))
        XCTAssertTrue(tableMenuTitles.contains(L("Copy Absolute Path", "复制绝对路径")))

        let mermaidView = MermaidTextSelectionNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 80))
        mermaidView.update(
            labels: [],
            zoomScale: 1.0,
            canvasSize: CGSize(width: 200, height: 80),
            fontFamily: nil,
            textStyle: .default,
            selectionCoordinator: coordinator
        )
        let mermaidMenuTitles = try XCTUnwrap(mermaidView.menu(for: dummyEvent)).items.map(\.title)
        XCTAssertTrue(mermaidMenuTitles.contains(L("Reveal in Finder", "在 Finder 中显示")))
        XCTAssertTrue(mermaidMenuTitles.contains(L("Copy Relative Path", "复制相对工程路径")))
        XCTAssertTrue(mermaidMenuTitles.contains(L("Copy Absolute Path", "复制绝对路径")))
    }

    func testStreamingSyntaxHealingTrailingTableHoldAndWidthMemoryPreservation() {
        // 1. Multi-char heading and task prefixes wait until concrete content arrives.
        let headingPrefix = MarkdownDocumentParser.parseDetailed("Intro line\n\n####", isStreaming: true)
        XCTAssertEqual(headingPrefix.blocks.count, 1)
        let taskPrefix = MarkdownDocumentParser.parseDetailed("Intro line\n\n- [", isStreaming: true)
        XCTAssertEqual(taskPrefix.blocks.count, 1)

        // 2. Unfinished trailing table row without trailing newline is held until '\n' completes it.
        let partialTable = MarkdownDocumentParser.parseDetailed(
            "| Col A | Col B |\n| --- | --- |\n| r1a | r1b |\n| r2a | ",
            isStreaming: true
        )
        XCTAssertEqual(partialTable.blocks.count, 1)
        if case let .table(_, _, rows) = partialTable.blocks[0] {
            XCTAssertEqual(rows.count, 1)
        } else {
            XCTFail("Expected table block")
        }

        // 3. Inline streaming healer closes trailing bold/code/link tokens cleanly.
        let healed = MarkdownInlineRichParser.healStreamingInline("Hello **bold` and `code and [link](https://example.com")
        XCTAssertTrue(healed.contains("**"))
        XCTAssertFalse(healed.hasSuffix("("))

        // 4. Streaming table width memory preserves high-water mark when preserveOnCompletion is enabled.
        var mem = MarkdownTableStreamingWidthMemory()
        let streamingWidths = mem.merge(desiredWidths: [220, 140], headers: ["Name", "Value"], isStreaming: true)
        XCTAssertEqual(streamingWidths, [220, 140])
        let preserved = mem.merge(
            desiredWidths: [190, 130],
            headers: ["Name", "Value"],
            isStreaming: false,
            preserveOnCompletion: true
        )
        XCTAssertEqual(preserved, [220, 140])
        XCTAssertEqual(mem.highWaterDesiredWidths, [220, 140])

        // 5. buildStreaming + cachedBuildChunked split committed & tail blocks cleanly.
        let longMarkdown = (0..<24).map { "Paragraph \($0) with enough text to test chunked caching." }.joined(separator: "\n\n")
        let blocks = MarkdownBlockCache.shared.blocks(for: longMarkdown)
        let chunkedA = MarkdownCoalescedSegment.cachedBuildChunked(for: longMarkdown, blocks: blocks)
        let chunkedB = MarkdownCoalescedSegment.cachedBuildChunked(for: longMarkdown, blocks: blocks)
        XCTAssertGreaterThan(chunkedA.count, 1)
        XCTAssertEqual(chunkedA.count, chunkedB.count)
        let streamedSegs = MarkdownCoalescedSegment.buildStreaming(
            committed: Array(blocks.prefix(10)),
            tail: Array(blocks.suffix(2))
        )
        XCTAssertFalse(streamedSegs.isEmpty)

        // 6. buildStreaming preserves chunk boundaries when committed grows across the 8-block threshold.
        let sixBlocks = Array(blocks.prefix(6))
        let nineBlocks = Array(blocks.prefix(9))
        let segsAtSix = MarkdownCoalescedSegment.buildStreaming(committed: sixBlocks, tail: [])
        let segsAtNine = MarkdownCoalescedSegment.buildStreaming(committed: nineBlocks, tail: [])
        XCTAssertEqual(segsAtSix.count, 1)
        XCTAssertGreaterThanOrEqual(segsAtNine.count, 2)
        if case let .prose(firstSixFrom6, idx6) = segsAtSix[0],
           case let .prose(firstChunkFrom9, idx9) = segsAtNine[0] {
            XCTAssertEqual(idx6, 0)
            XCTAssertEqual(idx9, 0)
            XCTAssertEqual(firstSixFrom6, Array(firstChunkFrom9.prefix(6)))
        } else {
            XCTFail("Expected chunked prose stability across 8-block threshold")
        }
    }

    @MainActor
    func testVSyncRevealControllerAdvancesMultiLineBurstsWithoutStalling() {
        let controller = MarkdownStreamingRevealController()
        let multiLine = (0..<12).map { "Line \($0): Multi-line streaming prose sample for smooth VSync reveal." }.joined(separator: "\n")
        controller.attach(markdown: "Line 0", isStreaming: true, bypassReveal: false)
        controller.sync(markdown: multiLine, isStreaming: true, bypassReveal: false)

        let initialLen = controller.renderedMarkdown.utf8.count
        var t = ProcessInfo.processInfo.systemUptime
        for _ in 0..<180 {
            t += (1.0 / 120.0)
            let keepGoing = controller.stepVSyncFrame(now: t)
            if !keepGoing { break }
        }
        XCTAssertGreaterThan(controller.renderedMarkdown.utf8.count, initialLen)
        XCTAssertEqual(controller.renderedMarkdown, multiLine)
        controller.detach()
    }

    @MainActor
    func testRevealControllerPreservesMonotonicPrefixWhileEnteringPostStreamDrain() {
        let controller = MarkdownStreamingRevealController()
        let initial = "第一行基础内容。"
        let full = initial + "\n\n" + (0..<8).map { "第\($0)条：补充足够多的中文内容用来触发流式结尾排空过渡。" }.joined(separator: "\n")
        controller.attach(markdown: initial, isStreaming: true, bypassReveal: false)
        controller.sync(markdown: full, isStreaming: true, bypassReveal: false)

        // Before `sync(isStreaming: false)` runs inside SwiftUI `onChange`, querying `displayedMarkdown`
        // with `isStreaming == false` must still hold `renderedMarkdown` instead of snapping to `full` and dropping back.
        XCTAssertTrue(controller.isPendingPostStreamDrain(for: full, isStreaming: false, bypassReveal: false))
        let preTransition = controller.displayedMarkdown(for: full, isStreaming: false, bypassReveal: false)
        XCTAssertEqual(preTransition, controller.renderedMarkdown)
        XCTAssertLessThan(preTransition.utf8.count, full.utf8.count)

        controller.sync(markdown: full, isStreaming: false, bypassReveal: false, allowPostStreamDrain: true)
        XCTAssertTrue(controller.isDraining)
        var prevCount = preTransition.utf8.count
        var t = ProcessInfo.processInfo.systemUptime
        for _ in 0..<40 {
            t += (1.0 / 120.0)
            let keepGoing = controller.stepVSyncFrame(now: t)
            let cur = controller.displayedMarkdown(for: full, isStreaming: false, bypassReveal: false)
            XCTAssertGreaterThanOrEqual(cur.utf8.count, prevCount, "Displayed markdown must remain monotonic across stream completion")
            prevCount = cur.utf8.count
            if !keepGoing { break }
        }
        XCTAssertEqual(controller.displayedMarkdown(for: full, isStreaming: false, bypassReveal: false), full)
        controller.detach()
    }
}
