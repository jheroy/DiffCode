import AppKit
import XCTest
@testable import DifKit

final class MarkdownRendererTests: XCTestCase {
    func testHeadingsAndThematicBreaks() {
        let md = """
        # Title One
        ## Section Two ##
        ### Subsection
        ###### Deepest

        ---

        Setext Title
        ===

        Setext Subtitle
        ---
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks, [
            .heading(level: 1, text: "Title One"),
            .heading(level: 2, text: "Section Two"),
            .heading(level: 3, text: "Subsection"),
            .heading(level: 6, text: "Deepest"),
            .thematicBreak,
            .heading(level: 1, text: "Setext Title"),
            .heading(level: 2, text: "Setext Subtitle"),
        ])
    }

    func testGFMTableParsingAndAlignments() {
        let md = """
        | File | Status | Lines |
        | :--- | :---: | ---: |
        | `Store.swift` | Added | +42 |
        | `a \\| b` | Modified | -3 |
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case let .table(headers, alignments, rows) = blocks[0] else {
            return XCTFail("Expected .table block, got \(blocks[0])")
        }
        XCTAssertEqual(headers, ["File", "Status", "Lines"])
        XCTAssertEqual(alignments, [.leading, .center, .trailing])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], ["`Store.swift`", "Added", "+42"])
        XCTAssertEqual(rows[1], ["`a \\| b`", "Modified", "-3"])
    }

    func testNestedAndTaskLists() {
        let md = """
        - [ ] First task
        - [x] Done task
          1. Nested ordered one
          2. Nested ordered two
        - Regular bullet
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case let .list(ordered, startIndex, items) = blocks[0] else {
            return XCTFail("Expected .list block")
        }
        XCTAssertFalse(ordered)
        XCTAssertEqual(startIndex, 1)
        XCTAssertEqual(items.count, 3)

        XCTAssertTrue(items[0].isTask)
        XCTAssertFalse(items[0].isChecked)
        XCTAssertEqual(items[0].text, "First task")

        XCTAssertTrue(items[1].isTask)
        XCTAssertTrue(items[1].isChecked)
        XCTAssertEqual(items[1].text, "Done task")
        XCTAssertEqual(items[1].children.count, 1)
        if case let .list(nestedOrdered, nestedStart, nestedItems) = items[1].children[0] {
            XCTAssertTrue(nestedOrdered)
            XCTAssertEqual(nestedStart, 1)
            XCTAssertEqual(nestedItems.map(\.text), ["Nested ordered one", "Nested ordered two"])
        } else {
            XCTFail("Expected nested ordered list")
        }

        XCTAssertFalse(items[2].isTask)
        XCTAssertEqual(items[2].text, "Regular bullet")
    }

    func testBlockquotesWithNestedContent() {
        let md = """
        > ### Note
        >
        > Remember to check `Store.swift`.
        > - Item A
        > - Item B
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case let .blockquote(inner) = blocks[0] else {
            return XCTFail("Expected .blockquote block")
        }
        XCTAssertEqual(inner.count, 3)
        XCTAssertEqual(inner[0], .heading(level: 3, text: "Note"))
        XCTAssertEqual(inner[1], .paragraph(text: "Remember to check `Store.swift`."))
        XCTAssertEqual(inner[2], .list(ordered: false, startIndex: 1, items: [
            MarkdownListItem(text: "Item A"),
            MarkdownListItem(text: "Item B"),
        ]))
    }

    func testFencedCodeBlocksAndLanguageMapping() {
        let md = """
        ```swift
        struct Demo { let value = 1 }
        ```

        ~~~golang
        package main
        ~~~
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks, [
            .codeBlock(lang: "swift", code: "struct Demo { let value = 1 }"),
            .codeBlock(lang: "golang", code: "package main"),
        ])

        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "swift").name, "Swift")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "golang").name, "Go")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "tsx").name, "JavaScript")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "py").name, "Python")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "zsh").name, "Shell")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "dockerfile").name, "Shell")
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: nil).family, .plain)
    }

    func testDiffBlockAndLineClassification() {
        let diffCode = """
        diff --git a/App.swift b/App.swift
        --- a/App.swift
        +++ b/App.swift
        @@ -10,3 +10,4 @@
         let unchanged = 1
        -let removed = 2
        +let added = 3
        """

        let blocks = MarkdownDocumentParser.parse("```diff\n\(diffCode)\n```")
        XCTAssertEqual(blocks, [.diffBlock(code: diffCode)])

        let classified = MarkdownDocumentParser.classifyDiffLines(diffCode)
        XCTAssertEqual(classified.map(\.kind), [
            .fileHeader,
            .fileHeader,
            .fileHeader,
            .hunkHeader,
            .context,
            .removed,
            .added,
        ])
    }

    func testStreamingPrefixSplitStability() {
        let repeatedSection = """
        ## Section Heading

        Paragraph with some detailed explanation of the diff and implementation notes.

        ```swift
        func compute() -> Int { 42 }
        ```

        """
        let stableBody = String(repeating: repeatedSection, count: 40) // > 5,000 chars
        XCTAssertGreaterThan(stableBody.count, 5000)

        let delta1 = stableBody + "Streaming active paragraph token one"
        let delta2 = delta1 + " token two\n\n```swift\nlet unfinished = true"

        let split1 = MarkdownDocumentParser.splitStreamingDocument(delta1)
        let split2 = MarkdownDocumentParser.splitStreamingDocument(delta2)

        XCTAssertFalse(split1.completedPrefix.isEmpty)
        XCTAssertEqual(split1.activeTail, "Streaming active paragraph token one")

        // When a new unclosed code fence starts, completedPrefix expands cleanly to include finished paragraphs
        // without corrupting earlier blocks, and unclosed fence stays isolated in activeTail.
        XCTAssertTrue(split2.activeTail.hasPrefix("```swift"))
        XCTAssertTrue(split2.completedPrefix.hasPrefix(split1.completedPrefix))
        XCTAssertEqual(split2.completedPrefix + split2.activeTail, delta2)

        // Appending more code inside the unclosed fence leaves completedPrefix byte-for-byte identical.
        let delta3 = delta2 + "\nlet more = 2"
        let split3 = MarkdownDocumentParser.splitStreamingDocument(delta3)
        XCTAssertEqual(split3.completedPrefix, split2.completedPrefix)
        XCTAssertEqual(split3.activeTail, "```swift\nlet unfinished = true\nlet more = 2")
    }

    func testRepoPathLinkRewriting() {
        let repoRoot = "/tmp/fake-repo"
        let existing: Set<String> = [
            "/tmp/fake-repo/Sources/Dif/App/Store.swift",
            "/tmp/fake-repo/file.swift",
        ]
        let input = """
        Check `Sources/Dif/App/Store.swift:404` and file.swift:42 or Sources/Dif/App/Store.swift:12:4.
        Skip missing/file.swift:10 and https://example.com/file.swift:42 and [already](diffcode://open?path=file.swift).
        """

        let rewritten = MarkdownDocumentParser.rewriteRepoPathLinks(
            in: input,
            repoRootPath: repoRoot,
            fileExists: { existing.contains($0) }
        )

        XCTAssertTrue(rewritten.contains("[`Sources/Dif/App/Store.swift:404`](diffcode://open?path=/tmp/fake-repo/Sources/Dif/App/Store.swift&line=404&root=/tmp/fake-repo)"))
        XCTAssertTrue(rewritten.contains("[file.swift:42](diffcode://open?path=/tmp/fake-repo/file.swift&line=42&root=/tmp/fake-repo)"))
        XCTAssertTrue(rewritten.contains("[Sources/Dif/App/Store.swift:12:4](diffcode://open?path=/tmp/fake-repo/Sources/Dif/App/Store.swift&line=12&column=4&root=/tmp/fake-repo)"))
        XCTAssertTrue(rewritten.contains("Skip missing/file.swift:10"))
        XCTAssertTrue(rewritten.contains("https://example.com/file.swift:42"))
        XCTAssertTrue(rewritten.contains("[already](diffcode://open?path=file.swift)"))
    }

    // MARK: - Mermaid Parser Tests

    func testMermaidFlowchartQuotedChineseLabelsShapesSubgraphsAndEdges() {
        let source = """
        flowchart LR
            subgraph Core["核心链路 (Core)"]
                A([客户端请求]) --> B{鉴权校验?}
                B -->|通过| C["业务服务 (ucenter)"]
                B -. "失败重试" .-> D[(Redis 缓存)]
                C ==> E((完成))
            end
            C --> F["审计日志"] --> E
        """

        guard case let .flowchart(chart)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed flowchart")
        }

        XCTAssertEqual(chart.direction, .lr)
        XCTAssertEqual(chart.subgraphs.count, 1)
        XCTAssertEqual(chart.subgraphs[0].id, "Core")
        XCTAssertEqual(chart.subgraphs[0].title, "核心链路 (Core)")
        XCTAssertEqual(Set(chart.subgraphs[0].nodeIDs), Set(["A", "B", "C", "D", "E"]))

        let byID = Dictionary(uniqueKeysWithValues: chart.nodes.map { ($0.id, $0) })
        XCTAssertEqual(byID["A"]?.shape, .stadium)
        XCTAssertEqual(byID["A"]?.label, "客户端请求")
        XCTAssertEqual(byID["B"]?.shape, .diamond)
        XCTAssertEqual(byID["B"]?.label, "鉴权校验?")
        XCTAssertEqual(byID["C"]?.shape, .rect)
        XCTAssertEqual(byID["C"]?.label, "业务服务 (ucenter)")
        XCTAssertEqual(byID["D"]?.shape, .database)
        XCTAssertEqual(byID["E"]?.shape, .circle)
        XCTAssertEqual(byID["F"]?.label, "审计日志")

        XCTAssertEqual(chart.edges.count, 6)
        XCTAssertEqual(chart.edges[1], MermaidFlowEdge(from: "B", to: "C", label: "通过", style: .solid, hasArrow: true))
        XCTAssertEqual(chart.edges[2], MermaidFlowEdge(from: "B", to: "D", label: "失败重试", style: .dashed, hasArrow: true))
        XCTAssertEqual(chart.edges[3], MermaidFlowEdge(from: "C", to: "E", label: nil, style: .thick, hasArrow: true))
        XCTAssertEqual(chart.edges[4], MermaidFlowEdge(from: "C", to: "F", label: nil, style: .solid, hasArrow: true))
        XCTAssertEqual(chart.edges[5], MermaidFlowEdge(from: "F", to: "E", label: nil, style: .solid, hasArrow: true))
    }

    func testMermaidSequenceDiagramWithAltElseNotesAndParticipants() {
        let source = """
        sequenceDiagram
            autonumber
            actor User as 用户
            participant API as "Gateway (API)"
            User->>API: 发起登录请求
            Note over User,API: TLS 1.3 加密通道
            alt Token 有效
                API-->>User: 200 OK
            else Token 过期
                API-->>User: 401 Unauthorized
            end
        """

        guard case let .sequence(seq)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed sequence diagram")
        }

        XCTAssertTrue(seq.autonumber)
        XCTAssertEqual(seq.participants.count, 2)
        XCTAssertEqual(seq.participants[0], MermaidSequenceParticipant(id: "User", alias: "用户", isActor: true))
        XCTAssertEqual(seq.participants[1], MermaidSequenceParticipant(id: "API", alias: "Gateway (API)", isActor: false))
        XCTAssertEqual(seq.elements.count, 3)

        XCTAssertEqual(seq.elements[0], .message(from: "User", to: "API", text: "发起登录请求", isDashed: false, hasArrow: true))
        XCTAssertEqual(seq.elements[1], .note(position: .over, participants: ["User", "API"], text: "TLS 1.3 加密通道"))

        guard case let .block(kind, label, sections) = seq.elements[2] else {
            return XCTFail("Expected alt block")
        }
        XCTAssertEqual(kind, .alt)
        XCTAssertEqual(label, "Token 有效")
        XCTAssertEqual(sections.count, 2)
        XCTAssertNil(sections[0].label)
        XCTAssertEqual(sections[0].elements, [.message(from: "API", to: "User", text: "200 OK", isDashed: true, hasArrow: true)])
        XCTAssertEqual(sections[1].label, "Token 过期")
        XCTAssertEqual(sections[1].elements, [.message(from: "API", to: "User", text: "401 Unauthorized", isDashed: true, hasArrow: true)])
    }

    func testMermaidStateDiagramV2() {
        let source = """
        stateDiagram-v2
            direction LR
            [*] --> Idle
            Idle --> Running : start()
            Running --> Done : finish
            Done --> [*]
        """

        guard case let .state(state)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed stateDiagram-v2")
        }

        XCTAssertEqual(state.flowchart.direction, .lr)
        let byID = Dictionary(uniqueKeysWithValues: state.flowchart.nodes.map { ($0.id, $0) })
        XCTAssertEqual(byID["__start__"]?.isStartTerminal, true)
        XCTAssertEqual(byID["__end__"]?.isEndTerminal, true)
        XCTAssertEqual(state.flowchart.edges.count, 4)
        XCTAssertEqual(state.flowchart.edges[1].label, "start()")
    }

    func testMermaidPieChart() {
        let source = """
        pie showData
            title 语言占比
            "Swift" : 65
            "TypeScript" : 25
            "Shell" : 10
        """

        guard case let .pie(pie)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed pie chart")
        }

        XCTAssertTrue(pie.showData)
        XCTAssertEqual(pie.title, "语言占比")
        XCTAssertEqual(pie.slices.count, 3)
        XCTAssertEqual(pie.slices[0], MermaidPieSlice(label: "Swift", value: 65))
        XCTAssertEqual(pie.slices[1], MermaidPieSlice(label: "TypeScript", value: 25))
        XCTAssertEqual(pie.slices[2], MermaidPieSlice(label: "Shell", value: 10))
    }

    func testMermaidIncompleteStreamingAndUnsupportedResilience() {
        // Empty or header-only streaming fence -> incomplete
        XCTAssertEqual(MermaidDiagramParser.inspect(""), .incomplete)
        XCTAssertEqual(MermaidDiagramParser.inspect("flowchart LR"), .incomplete)
        XCTAssertNil(MermaidDiagramParser.parse("sequenceDiagram"))

        // Unclosed quote mid-stream -> incomplete (no flickering partial diagram)
        let partialQuoted = """
        flowchart TD
            A["正在输入
        """
        XCTAssertEqual(MermaidDiagramParser.inspect(partialQuoted), .incomplete)

        // Unclosed subgraph mid-stream -> incomplete
        let partialSubgraph = """
        flowchart TD
            subgraph Core
                A --> B
        """
        XCTAssertEqual(MermaidDiagramParser.inspect(partialSubgraph), .incomplete)

        // Unclosed alt block mid-stream -> incomplete
        let partialSequence = """
        sequenceDiagram
            alt Ok
                A->>B: ping
        """
        XCTAssertEqual(MermaidDiagramParser.inspect(partialSequence), .incomplete)

        // Unsupported diagram type -> .unsupported, not crash
        let gantt = """
        gantt
            title Roadmap
            Task A :a1, 2026-01-01, 3d
        """
        XCTAssertEqual(MermaidDiagramParser.inspect(gantt), .unsupported("gantt"))
        XCTAssertNil(MermaidDiagramParser.parse(gantt))
    }

    @MainActor
    func testSelectableTextViewMouseDownResetsDraggingFlagAndPublishesSelection() async throws {
        let coordinator = AlmaMarkdownSelectionCoordinator()
        let textView = AlmaSelectableMarkdownText.SelectableTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        textView.string = "Hello DiffCode selectable markdown"
        textView.isEditable = false
        textView.selectionCoordinator = coordinator

        // Guard while dragging: selection must not publish until `isDraggingSelection` resets.
        textView.isDraggingSelection = true
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        textView.publishSelectionIfNeeded()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { cont.resume() }
        }
        XCTAssertEqual(coordinator.selectedText, "")

        // Exercise `mouseDown(with:)` (`isSelectable = false` avoids spinning AppKit's modal CFRunLoop
        // in headless CLI runners while still verifying `mouseDown`'s `defer` resets `isDraggingSelection`).
        textView.isSelectable = false
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 8, y: 20),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        ))
        textView.mouseDown(with: downEvent)
        XCTAssertFalse(textView.isDraggingSelection)

        // Now selection updates publish cleanly to the coordinator.
        textView.isSelectable = true
        textView.selectAll(nil)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { cont.resume() }
        }
        XCTAssertEqual(coordinator.selectedText, "Hello DiffCode selectable markdown")
    }
}
