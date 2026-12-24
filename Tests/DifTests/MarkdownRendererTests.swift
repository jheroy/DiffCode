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

        XCTAssertTrue(rewritten.contains("[`Sources/Dif/App/Store.swift:404`](file:///tmp/fake-repo/Sources/Dif/App/Store.swift#L404)"))
        XCTAssertTrue(rewritten.contains("[file.swift:42](file:///tmp/fake-repo/file.swift#L42)"))
        XCTAssertTrue(rewritten.contains("[Sources/Dif/App/Store.swift:12:4](file:///tmp/fake-repo/Sources/Dif/App/Store.swift#L12:4)"))
        XCTAssertTrue(rewritten.contains("Skip missing/file.swift:10"))
        XCTAssertTrue(rewritten.contains("https://example.com/file.swift:42"))
        XCTAssertTrue(rewritten.contains("[already](diffcode://open?path=file.swift)"))

        let hashInput = "See `Sources/Dif/App/Store.swift#L88` and file.swift#L19-L25 and `file.swift:10-14`."
        let hashRewritten = MarkdownDocumentParser.rewriteRepoPathLinks(
            in: hashInput,
            repoRootPath: repoRoot,
            fileExists: { existing.contains($0) }
        )
        XCTAssertTrue(hashRewritten.contains("[`Sources/Dif/App/Store.swift#L88`](file:///tmp/fake-repo/Sources/Dif/App/Store.swift#L88)"))
        XCTAssertTrue(hashRewritten.contains("[file.swift#L19-L25](file:///tmp/fake-repo/file.swift#L19-L25)"))
        XCTAssertTrue(hashRewritten.contains("[`file.swift:10-14`](file:///tmp/fake-repo/file.swift#L10-L14)"))
    }

    func testNormalizeInlineHTMLBreaksPreservesInlineCodeAndLinks() throws {
        let raw = "lockTransferGames<br>[checkTransferRules](file:///tmp/a.go#L20) <br /> `keep<br>tag` & \\<br> & [u](https://example.com/a<br>b)"
        let normalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: raw)
        XCTAssertEqual(
            normalized,
            "lockTransferGames\n[checkTransferRules](file:///tmp/a.go#L20)\n`keep<br>tag` & \\<br> & [u](https://example.com/a<br>b)"
        )

        let cell = "[lockTransferGames](file:///tmp/sql.go#L10)<br>[checkTransferRules](file:///tmp/sql.go#L25)"
        let cellNormalized = MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: cell)
        let attr = try AttributedString(
            markdown: cellNormalized,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
        XCTAssertEqual(String(attr.characters), "lockTransferGames\ncheckTransferRules")
        let links = attr.runs.compactMap { $0[AttributeScopes.FoundationAttributes.LinkAttribute.self]?.absoluteString }
        XCTAssertEqual(links, ["file:///tmp/sql.go#L10", "file:///tmp/sql.go#L25"])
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
        coordinator.clearSelection()
    }

    func testMermaidPreferredContentSizeAcrossDiagramKinds() throws {
        let smallFlow = try XCTUnwrap(MermaidDiagramParser.parse("""
        flowchart LR
            A[In] --> B[Out]
        """))
        let wideFlow = try XCTUnwrap(MermaidDiagramParser.parse("""
        flowchart LR
            A[Alpha] --> B[Beta] --> C[Gamma] --> D[Delta] --> E[Epsilon]
        """))
        let smallSize = MermaidDiagramView.preferredContentSize(for: smallFlow)
        let wideSize = MermaidDiagramView.preferredContentSize(for: wideFlow)
        let zoomedSmallSize = MermaidDiagramView.preferredContentSize(for: smallFlow, zoomScale: 2.0)

        XCTAssertGreaterThan(smallSize.width, 0)
        XCTAssertGreaterThan(smallSize.height, 0)
        XCTAssertGreaterThan(wideSize.width, smallSize.width)
        XCTAssertEqual(zoomedSmallSize.width, smallSize.width * 2, accuracy: 1.0)
        XCTAssertEqual(zoomedSmallSize.height, smallSize.height * 2, accuracy: 1.0)

        let seqShort = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            A->>B: ping
        """))
        let seqWide = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            participant Client
            participant Gateway
            participant Auth
            participant Database
            Client->>Gateway: Authenticate request
            Gateway->>Auth: Verify session token
            Auth->>Database: Query user record
        """))
        let seqShortSize = MermaidDiagramView.preferredContentSize(for: seqShort)
        let seqWideSize = MermaidDiagramView.preferredContentSize(for: seqWide)
        XCTAssertGreaterThan(seqShortSize.width, 0)
        XCTAssertGreaterThan(seqWideSize.width, seqShortSize.width)

        let stateDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        stateDiagram-v2
            [*] --> Idle
            Idle --> Active : start
        """))
        let classDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        classDiagram
            class Store {
                +reload()
            }
        """))
        let erDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        erDiagram
            USER ||--o{ SESSION : owns
        """))
        XCTAssertGreaterThan(MermaidDiagramView.preferredContentSize(for: stateDiagram).width, 0)
        XCTAssertGreaterThan(MermaidDiagramView.preferredContentSize(for: classDiagram).width, 0)
        XCTAssertGreaterThan(MermaidDiagramView.preferredContentSize(for: erDiagram).width, 0)

        let pieNoTitle = try XCTUnwrap(MermaidDiagramParser.parse("""
        pie
            "Swift" : 70
            "Shell" : 30
        """))
        let pieTitled = try XCTUnwrap(MermaidDiagramParser.parse("""
        pie showData
            title Language Breakdown
            "Swift" : 70
            "Shell" : 30
        """))
        let pieNoTitleSize = MermaidDiagramView.preferredContentSize(for: pieNoTitle)
        let pieTitledSize = MermaidDiagramView.preferredContentSize(for: pieTitled)
        XCTAssertGreaterThan(pieNoTitleSize.width, 300)
        XCTAssertGreaterThan(pieTitledSize.height, pieNoTitleSize.height)
    }

    func testMermaidSequenceSelfMessagesAndNotesExpandBoundsWithoutRightClipping() throws {
        let baseDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            participant A as 源GS
            participant B as 目标GS
            A->>B: ping
        """))
        let selfOnLastDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            participant A as 源GS
            participant B as 目标GS
            A->>B: ping
            B->>B: 复核空号；单事务：DELETE 残留 + INSERT 聚合/orders/tradehistory（坐标清零）+ Inbox；占名字
        """))
        let noteOnRightDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            participant A as 源GS
            participant B as 目标GS
            A->>B: ping
            Note right of B: 这是一段很长很长的右侧备注说明文本用于验证画布边界扩展
        """))
        let longInteriorSelfDiagram = try XCTUnwrap(MermaidDiagramParser.parse("""
        sequenceDiagram
            participant C as Client
            participant A as 源GS
            participant U as UCenter
            participant B as 目标GS
            participant P as "LS / CS / SNS"
            C->>A: 点击迁移
            A->>A: 持锁：route=MOVED + CLEANUP_PENDING，置 Moved，转发 Delivery Outbox；锁外摘除 playerMap/roleMap、ArenaManager，Recycle(role,true)，移除城的 TroopController
            B->>B: 复核空号；单事务：DELETE 残留 + INSERT 聚合/orders/tradehistory（坐标清零）+ Inbox；占名字
            B->>P: 后置同步（LS RegisterNotify、SNS 资料与联盟频道、CS 服号），失败重试
        """))

        let baseSize = MermaidDiagramView.preferredContentSize(for: baseDiagram)
        let selfOnLastSize = MermaidDiagramView.preferredContentSize(for: selfOnLastDiagram)
        let noteOnRightSize = MermaidDiagramView.preferredContentSize(for: noteOnRightDiagram)
        let interiorSelfSize = MermaidDiagramView.preferredContentSize(for: longInteriorSelfDiagram)

        XCTAssertGreaterThan(selfOnLastSize.width, baseSize.width + 150)
        XCTAssertGreaterThan(selfOnLastSize.height, baseSize.height)
        XCTAssertGreaterThan(noteOnRightSize.width, baseSize.width + 120)
        XCTAssertGreaterThan(interiorSelfSize.width, 900)
        XCTAssertGreaterThan(interiorSelfSize.height, 300)
    }

    @MainActor
    func testSelectionCoordinatorExclusivityVersionAndClearLifecycle() async throws {
        AlmaActiveSelectionRegistry.shared.activeCoordinator?.clearSelection()

        let c1 = AlmaMarkdownSelectionCoordinator()
        let c2 = AlmaMarkdownSelectionCoordinator()
        let tv1 = AlmaSelectableMarkdownText.SelectableTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        let tv2 = AlmaSelectableMarkdownText.SelectableTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        tv1.string = "First paragraph selection"
        tv2.string = "Second paragraph selection"
        tv1.selectionCoordinator = c1
        tv2.selectionCoordinator = c2

        tv1.setSelectedRange(NSRange(location: 0, length: 5))
        c1.updateSelection(text: "First", localRect: CGRect(x: 0, y: 0, width: 42, height: 16), from: tv1)
        XCTAssertEqual(c1.selectedText, "First")
        XCTAssertEqual(c1.selectionVersion, 1)
        XCTAssertTrue(c1.activeTextView === tv1)
        XCTAssertTrue(AlmaActiveSelectionRegistry.shared.activeCoordinator === c1)

        // Updating selection in the same coordinator bumps version; clearIfActive on a non-active view is ignored.
        c1.updateSelection(text: "First paragraph", localRect: CGRect(x: 0, y: 0, width: 110, height: 16), from: tv1)
        XCTAssertEqual(c1.selectionVersion, 2)
        c1.clearIfActive(tv2)
        XCTAssertEqual(c1.selectedText, "First paragraph")
        XCTAssertEqual(c1.selectionVersion, 2)

        // Activating a second coordinator clears the first one and deselects tv1 immediately.
        tv2.setSelectedRange(NSRange(location: 0, length: 6))
        c2.updateSelection(text: "Second", localRect: CGRect(x: 0, y: 0, width: 52, height: 16), from: tv2)
        XCTAssertEqual(c1.selectedText, "")
        XCTAssertNil(c1.activeTextView)
        XCTAssertEqual(c1.selectionVersion, 3)
        XCTAssertEqual(tv1.selectedRange().length, 0)
        XCTAssertEqual(c2.selectedText, "Second")
        XCTAssertEqual(c2.selectionVersion, 1)
        XCTAssertTrue(AlmaActiveSelectionRegistry.shared.activeCoordinator === c2)

        // Delayed resignFirstResponder clear from an older selectionVersion must not wipe a newer selection.
        _ = tv2.resignFirstResponder()
        c2.updateSelection(text: "Second paragraph", localRect: CGRect(x: 0, y: 0, width: 120, height: 16), from: tv2)
        XCTAssertEqual(c2.selectionVersion, 2)
        try await Task.sleep(for: .milliseconds(240))
        XCTAssertEqual(c2.selectedText, "Second paragraph")
        XCTAssertEqual(c2.selectionVersion, 2)

        // Triggering Ask delivers trimmed snippet, clears selection, and relinquishes registry ownership.
        var askedSnippet: String?
        c2.onAskSelection = { askedSnippet = $0 }
        c2.triggerAsk()
        XCTAssertEqual(askedSnippet, "Second paragraph")
        XCTAssertEqual(c2.selectedText, "")
        XCTAssertNil(c2.activeTextView)
        XCTAssertEqual(c2.selectionVersion, 3)
        XCTAssertNil(AlmaActiveSelectionRegistry.shared.activeCoordinator)

        // Whitespace-only update clears an active selection on that same text view.
        c1.updateSelection(text: "Keep", localRect: CGRect(x: 0, y: 0, width: 32, height: 16), from: tv1)
        XCTAssertEqual(c1.selectedText, "Keep")
        c1.updateSelection(text: "  \n ", localRect: .zero, from: tv1)
        XCTAssertEqual(c1.selectedText, "")
        XCTAssertNil(AlmaActiveSelectionRegistry.shared.activeCoordinator)
    }

    @MainActor
    func testSelectableMarkdownFirstBaselineMatchesTypographicAscender() {
        let plainBaseline = MarkdownAttributedMeasurer.firstBaseline(
            linkedMarkdown: "补齐 waiting_for_input 状态并确保长文本换行后对齐。\n第二行内容",
            rawFallbackText: "补齐 waiting_for_input 状态",
            fontSize: 12.5,
            weight: .regular,
            color: .primary,
            colorScheme: .dark,
            maxWidth: 260
        )
        let inlineCodeLeadBaseline = MarkdownAttributedMeasurer.firstBaseline(
            linkedMarkdown: "`environmentId` 一致性：推送里的 deepLink 需要使用已配对的 ID。",
            rawFallbackText: "`environmentId` 一致性",
            fontSize: 12.5,
            weight: .regular,
            color: .primary,
            colorScheme: .dark,
            maxWidth: 260
        )
        let emptyBaseline = MarkdownAttributedMeasurer.firstBaseline(
            linkedMarkdown: "",
            rawFallbackText: "",
            fontSize: 12.5,
            weight: .regular,
            color: .primary,
            colorScheme: .dark,
            maxWidth: 260
        )

        XCTAssertTrue(plainBaseline.isFinite)
        XCTAssertGreaterThan(plainBaseline, 8)
        XCTAssertLessThan(plainBaseline, 20)

        XCTAssertTrue(inlineCodeLeadBaseline.isFinite)
        XCTAssertGreaterThan(inlineCodeLeadBaseline, 8)
        XCTAssertLessThan(inlineCodeLeadBaseline, 20)

        XCTAssertTrue(emptyBaseline.isFinite)
        XCTAssertGreaterThan(emptyBaseline, 8)
    }

    // MARK: - Mermaid Subgraph Layout Non-Overlap Tests

    private func assertCleanGraphLayout(_ layout: GraphLayoutResult, file: StaticString = #filePath, line: UInt = #line) {
        let canvasRect = CGRect(origin: .zero, size: layout.canvasSize)

        // All nodes pairwise disjoint and inside canvas
        for i in layout.nodes.indices {
            XCTAssertFalse(layout.nodes[i].frame.isEmpty, "Node \(layout.nodes[i].id) has empty frame", file: file, line: line)
            XCTAssertTrue(canvasRect.contains(layout.nodes[i].frame), "Node \(layout.nodes[i].id) clips canvas \(canvasRect)", file: file, line: line)
            for j in (i + 1)..<layout.nodes.count {
                XCTAssertFalse(
                    layout.nodes[i].frame.intersects(layout.nodes[j].frame),
                    "Nodes \(layout.nodes[i].id) and \(layout.nodes[j].id) overlap: \(layout.nodes[i].frame) vs \(layout.nodes[j].frame)",
                    file: file,
                    line: line
                )
            }
        }

        // All subgraphs inside canvas, contain their nodes, and sibling subgraphs don't overlap
        for sg in layout.subgraphs where !sg.frame.isEmpty {
            XCTAssertTrue(canvasRect.contains(sg.frame), "Subgraph \(sg.id) clips canvas \(canvasRect)", file: file, line: line)
            for nodeID in sg.nodeIDs {
                if let idx = layout.nodeIndex[nodeID] {
                    XCTAssertTrue(
                        sg.frame.contains(layout.nodes[idx].frame),
                        "Subgraph \(sg.id) frame \(sg.frame) does not contain member node \(nodeID) \(layout.nodes[idx].frame)",
                        file: file,
                        line: line
                    )
                    XCTAssertGreaterThanOrEqual(
                        layout.nodes[idx].frame.minY - sg.frame.minY,
                        24,
                        "Node \(nodeID) overlaps subgraph \(sg.id) title area",
                        file: file,
                        line: line
                    )
                }
            }
        }

        // Sibling / unrelated subgraphs (no ancestor-descendant relationship) must not intersect
        for i in layout.subgraphs.indices {
            for j in (i + 1)..<layout.subgraphs.count {
                let a = layout.subgraphs[i]
                let b = layout.subgraphs[j]
                guard !a.frame.isEmpty, !b.frame.isEmpty else { continue }
                let aSet = Set(a.nodeIDs)
                let bSet = Set(b.nodeIDs)
                if aSet.isDisjoint(with: bSet) {
                    XCTAssertFalse(
                        a.frame.intersects(b.frame),
                        "Disjoint subgraphs \(a.id) \(a.frame) and \(b.id) \(b.frame) overlap",
                        file: file,
                        line: line
                    )
                }
            }
        }

        // Edge label pills must stay inside canvas, avoid all nodes, and avoid other pills
        let pills: [(Int, CGRect)] = layout.routedEdges.compactMap { e in
            guard let pill = e.pillRect else { return nil }
            return (e.edgeIndex, pill)
        }
        for (edgeIdx, pill) in pills {
            XCTAssertTrue(canvasRect.contains(pill), "Edge pill #\(edgeIdx) \(pill) clips canvas \(canvasRect)", file: file, line: line)
            for node in layout.nodes {
                XCTAssertFalse(
                    pill.intersects(node.frame),
                    "Edge pill #\(edgeIdx) \(pill) overlaps node \(node.id) \(node.frame)",
                    file: file,
                    line: line
                )
            }
        }
        for i in pills.indices {
            for j in (i + 1)..<pills.count {
                XCTAssertFalse(
                    pills[i].1.intersects(pills[j].1),
                    "Edge pills #\(pills[i].0) \(pills[i].1) and #\(pills[j].0) \(pills[j].1) overlap",
                    file: file,
                    line: line
                )
            }
        }
    }

    func testMermaidParallelSubgraphsWithUnevenDepthsDoNotOverlapInLRAndTD() throws {
        let lrSource = """
        flowchart LR
            subgraph Dif["本项目 (Dif · SwiftUI)"]
                D1["内存全量 threads 数组"] --> D2["尾部 6 轮走非懒加载 VStack"] --> D3["每段/每单元格建 NSTextView + 同步测基线"] --> D4["工具卡片/Mermaid/Minimap 同步重算"]
            end
            subgraph T3["t3code (Web · React)"]
                T1["SQLite 窗口快照 (≤10 轮 / ≤500 项 / ≤1MB) + 剥离工具大输出"] --> T2["LegendList 虚拟滚动 + 旧轮中间过程默认折叠"] --> T3N["WASM Markdown/高亮 + 50MB LRU + 复用实例/Quiet Atoms"]
            end
            subgraph Alma["Alma (Electron · React)"]
                A1["SQLite 外置图片瘦身 + ETag 32MB 缓存"] --> A2["react-virtuoso 虚拟滚动 + 静态高度估算"] --> A3["工具卡默认折叠懒挂载 + Shiki 异步高亮 + content-visibility"]
            end
        """

        guard case let .flowchart(lrChart)? = MermaidDiagramParser.parse(lrSource) else {
            return XCTFail("Expected parsed LR flowchart")
        }
        let lrLayout = MermaidGraphLayoutEngine.layoutFlowchart(lrChart, fontSize: 12)
        assertCleanGraphLayout(lrLayout)
        XCTAssertEqual(lrLayout.subgraphs.count, 3)

        var tdChart = lrChart
        tdChart.direction = .td
        let tdLayout = MermaidGraphLayoutEngine.layoutFlowchart(tdChart, fontSize: 12)
        assertCleanGraphLayout(tdLayout)
        XCTAssertEqual(tdLayout.subgraphs.count, 3)
    }

    func testMermaidNestedSequentialAndCrossSubgraphLayoutsDoNotOverlap() throws {
        // 1. Nested subgraphs: Outer wraps Inner1 & Inner2 without overlapping headers
        let nestedSource = """
        flowchart TD
            subgraph Outer["外层系统 (Outer System)"]
                subgraph Inner1["前端链路"]
                    U1[请求] --> U2[鉴权]
                end
                subgraph Inner2["后端链路"]
                    B1[网关] --> B2[存储]
                end
                U2 --> B1
            end
        """
        guard case let .flowchart(nestedChart)? = MermaidDiagramParser.parse(nestedSource) else {
            return XCTFail("Expected nested flowchart")
        }
        let nestedLayout = MermaidGraphLayoutEngine.layoutFlowchart(nestedChart, fontSize: 12)
        assertCleanGraphLayout(nestedLayout)
        let byID = Dictionary(uniqueKeysWithValues: nestedLayout.subgraphs.map { ($0.id, $0) })
        let outerFrame = try XCTUnwrap(byID["Outer"]?.frame)
        let inner1Frame = try XCTUnwrap(byID["Inner1"]?.frame)
        let inner2Frame = try XCTUnwrap(byID["Inner2"]?.frame)
        XCTAssertTrue(outerFrame.contains(inner1Frame))
        XCTAssertTrue(outerFrame.contains(inner2Frame))
        XCTAssertGreaterThanOrEqual(inner1Frame.minY - outerFrame.minY, 24)
        XCTAssertGreaterThanOrEqual(inner2Frame.minY - outerFrame.minY, 24)
        XCTAssertFalse(inner1Frame.intersects(inner2Frame))

        // 2. Cross-subgraph edge reference should not pull node into both sibling subgraphs
        let crossRefSource = """
        flowchart LR
            subgraph S1["阶段一"]
                A[输入] --> B[核心节点]
            end
            subgraph S2["阶段二"]
                B --> C[输出]
            end
        """
        guard case let .flowchart(crossChart)? = MermaidDiagramParser.parse(crossRefSource) else {
            return XCTFail("Expected cross-ref flowchart")
        }
        XCTAssertEqual(crossChart.subgraphs[0].nodeIDs, ["A", "B"])
        XCTAssertEqual(crossChart.subgraphs[1].nodeIDs, ["C"])
        let crossLayout = MermaidGraphLayoutEngine.layoutFlowchart(crossChart, fontSize: 12)
        assertCleanGraphLayout(crossLayout)

        // 3. Ungrouped intermediate node outside subgraph must not overlap subgraph box
        let mixedSource = """
        flowchart LR
            subgraph Core["核心链路 (Core)"]
                A([客户端请求]) --> B{鉴权校验?}
                B --> C[业务服务]
                B --> D[缓存]
                C ==> E((完成))
            end
            C --> F[审计日志] --> E
        """
        guard case let .flowchart(mixedChart)? = MermaidDiagramParser.parse(mixedSource) else {
            return XCTFail("Expected mixed flowchart")
        }
        let mixedLayout = MermaidGraphLayoutEngine.layoutFlowchart(mixedChart, fontSize: 12)
        assertCleanGraphLayout(mixedLayout)
        let fIdx = try XCTUnwrap(mixedLayout.nodeIndex["F"])
        let coreFrame = try XCTUnwrap(mixedLayout.subgraphs.first?.frame)
        XCTAssertFalse(coreFrame.intersects(mixedLayout.nodes[fIdx].frame))
    }

    func testMermaidCompositeStateDiagramLayoutDoesNotOverlap() throws {
        let stateSource = """
        stateDiagram-v2
            direction LR
            [*] --> Active
            state Active {
                state SubA {
                    Idle --> Running
                }
                state SubB {
                    Paused --> Resumed
                }
            }
            Active --> [*]
        """
        guard case let .state(stateDiagram)? = MermaidDiagramParser.parse(stateSource) else {
            return XCTFail("Expected parsed stateDiagram-v2")
        }
        let layout = MermaidGraphLayoutEngine.layoutFlowchart(stateDiagram.flowchart, fontSize: 12)
        assertCleanGraphLayout(layout)
    }

    func testMermaidSkipLayerDiamondParallelEdgesAndLabelsDoNotOverlap() throws {
        let source = """
        flowchart TD
            T[Thread 记录] --> P{"projectID 在当前项目?"}
            P -->|是| M[匹配现有 Project]
            P -->|否| W{"worktreePath / repoRootPath 匹配?"}
            W -->|匹配已打开项目| M
            W -->|未打开但有路径| S["合成 ConnectProjectSummary (稳定 UUIDv5)"]
            W -->|无路径| F[兜底 Workspace 项目]
            M --> R[ConnectProjectFaviconResolver]
            S --> R
            R -->|"1. 本地缓存 / 图标文件"| A["assets.createUrl -> /api/assets/token/icon.png"]
            R -->|"2. 仓库 favicon / AppIcon.icns"| A
            R -->|"3. 无图标"| Z["返回 project-favicon-missing (移动端渲染首字母徽标)"]
        """
        guard case let .flowchart(chart)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed flowchart")
        }
        let layout = MermaidGraphLayoutEngine.layoutFlowchart(chart, fontSize: 12)
        assertCleanGraphLayout(layout)

        // Skip-layer edge P -> M must use 2 detour segments around W diamond
        let skipEdge = try XCTUnwrap(layout.routedEdges.first { $0.from == "P" && $0.to == "M" })
        XCTAssertEqual(skipEdge.segments.count, 2)

        // Parallel edges R -> A must have distinct label pill rects
        let parallelPills = layout.routedEdges
            .filter { $0.from == "R" && $0.to == "A" }
            .compactMap(\.pillRect)
        XCTAssertEqual(parallelPills.count, 2)
        XCTAssertFalse(parallelPills[0].intersects(parallelPills[1]))
    }

    @MainActor
    func testMermaidResponsiveNodeWidthAndWideCardLayout() throws {
        // 1. Pure layout width calculation scales node text maxWidth up on wide documents and bounds narrow panes.
        let wideSingleTD = MermaidGraphLayoutEngine.resolvedNodeTextMaxWidth(
            availableWidth: 920,
            direction: .td,
            shape: .rect,
            layerCount: 3,
            nodesInLayer: 1,
            hasSubgraphs: false,
            hasLabeledEdges: false
        )
        let narrowSingleTD = MermaidGraphLayoutEngine.resolvedNodeTextMaxWidth(
            availableWidth: 360,
            direction: .td,
            shape: .rect,
            layerCount: 3,
            nodesInLayer: 1,
            hasSubgraphs: false,
            hasLabeledEdges: false
        )
        let wideThreeColTD = MermaidGraphLayoutEngine.resolvedNodeTextMaxWidth(
            availableWidth: 920,
            direction: .td,
            shape: .rect,
            layerCount: 3,
            nodesInLayer: 3,
            hasSubgraphs: false,
            hasLabeledEdges: false
        )
        let wideDiamondTD = MermaidGraphLayoutEngine.resolvedNodeTextMaxWidth(
            availableWidth: 920,
            direction: .td,
            shape: .diamond,
            layerCount: 3,
            nodesInLayer: 1,
            hasSubgraphs: false,
            hasLabeledEdges: false
        )
        XCTAssertGreaterThan(wideSingleTD, 480)
        XCTAssertGreaterThan(wideSingleTD, narrowSingleTD)
        XCTAssertGreaterThan(wideSingleTD, wideThreeColTD)
        XCTAssertGreaterThanOrEqual(narrowSingleTD, 168)
        XCTAssertLessThanOrEqual(wideDiamondTD, 360)

        // 2. Long Chinese/technical labels avoid cramped multi-line wrapping on wide documents.
        let source = """
        flowchart TD
            A["1. 源服校验：检查玩家是否处于跨服迁移状态、锁定账号并清理本地内存缓存"] --> B["2. 导出角色快照与订单聚合数据（含背包、装备、邮件与任务进度）"]
            B --> C{"3. 目标服空号复核与幂等锁校验是否通过?"}
            C -->|通过| D["4. 单事务写入目标服 DB 并更新 route=MOVED"]
            C -->|失败| E["5. 回滚源服锁定状态并记录告警日志"]
        """
        guard case let .flowchart(chart)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed TD flowchart")
        }

        let wideLayout = MermaidGraphLayoutEngine.layoutFlowchart(chart, fontSize: 12, availableWidth: 920)
        let narrowLayout = MermaidGraphLayoutEngine.layoutFlowchart(chart, fontSize: 12, availableWidth: 340)
        assertCleanGraphLayout(wideLayout)
        assertCleanGraphLayout(narrowLayout)

        let wideNodeA = try XCTUnwrap(wideLayout.nodes.first { $0.id == "A" })
        let narrowNodeA = try XCTUnwrap(narrowLayout.nodes.first { $0.id == "A" })
        XCTAssertEqual(wideNodeA.wrappedTitleLines.count, 1)
        XCTAssertGreaterThan(narrowNodeA.wrappedTitleLines.count, wideNodeA.wrappedTitleLines.count)
        XCTAssertGreaterThan(wideNodeA.frame.width, narrowNodeA.frame.width)
        XCTAssertLessThanOrEqual(wideLayout.canvasSize.width, 920)

        // 3. Rendered Mermaid card fills wide document column instead of shrinking to a narrow centered box,
        //    and stays strictly bounded inside narrow panes.
        let md = """
        ```mermaid
        \(source)
        ```
        """
        let wideHost = NSHostingView(
            rootView: AlmaMarkdownView(markdown: md, repoRootPath: nil, isStreaming: false)
                .environment(\.almaMarkdownMaxWidth, 920)
                .frame(width: 920, alignment: .leading)
        )
        wideHost.frame = NSRect(x: 0, y: 0, width: 920, height: 1000)
        wideHost.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(wideHost.fittingSize.width, 860)
        XCTAssertLessThanOrEqual(wideHost.fittingSize.width, 920.5)

        let narrowHost = NSHostingView(
            rootView: AlmaMarkdownView(markdown: md, repoRootPath: nil, isStreaming: false)
                .environment(\.almaMarkdownMaxWidth, 380)
                .frame(width: 380, alignment: .leading)
        )
        narrowHost.frame = NSRect(x: 0, y: 0, width: 380, height: 1000)
        narrowHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(narrowHost.fittingSize.width, 380.5)

        // 4. Explicit `<br/>` breaks in single-column TD nodes reflow into fewer lines when roomy,
        //    but stay intact when sibling nodes share the row or space is narrow.
        let brSource = """
        flowchart TD
            P1["第一期：纯数据转移核心<br/>TransferPlayerData(rid, targetSid)<br/>独立新表 + 打包/传输/激活/清理<br/>(不用则对线上零影响)"] --> P2["第二期：回档数据保护<br/>快照存档 + 热备份 + 一键恢复<br/>(复用第一期导入，尽量少丢数据)"]
            P2 --> P3["第三期：可登录可玩最小闭环<br/>登录重定向 + Recycle 补齐<br/>+ 邮件转发 + 名字/竞技场"]
            P3 --> L["左侧分支<br/>第一行说明<br/>第二行说明"]
            P3 --> R["右侧分支<br/>第一行说明<br/>第二行说明"]
            P3 --> LIST["步骤清单<br/>- 检查路由<br/>- 校验数据"]
        """
        guard case let .flowchart(brChart)? = MermaidDiagramParser.parse(brSource) else {
            return XCTFail("Expected parsed flowchart with explicit <br/> breaks")
        }
        let brWide = MermaidGraphLayoutEngine.layoutFlowchart(brChart, fontSize: 12, availableWidth: 960)
        let brNarrow = MermaidGraphLayoutEngine.layoutFlowchart(brChart, fontSize: 12, availableWidth: 360)
        assertCleanGraphLayout(brWide)
        assertCleanGraphLayout(brNarrow)

        let wideP1 = try XCTUnwrap(brWide.nodes.first { $0.id == "P1" })
        let narrowP1 = try XCTUnwrap(brNarrow.nodes.first { $0.id == "P1" })
        let wideP2 = try XCTUnwrap(brWide.nodes.first { $0.id == "P2" })
        let wideP3 = try XCTUnwrap(brWide.nodes.first { $0.id == "P3" })
        let wideLeft = try XCTUnwrap(brWide.nodes.first { $0.id == "L" })
        let wideList = try XCTUnwrap(brWide.nodes.first { $0.id == "LIST" })

        XCTAssertLessThan(wideP1.wrappedTitleLines.count, 4)
        XCTAssertLessThanOrEqual(wideP2.wrappedTitleLines.count, 2)
        XCTAssertLessThanOrEqual(wideP3.wrappedTitleLines.count, 2)
        XCTAssertGreaterThan(wideP1.frame.width, narrowP1.frame.width)
        XCTAssertEqual(wideLeft.wrappedTitleLines.count, 3)
        XCTAssertEqual(wideList.wrappedTitleLines.count, 3)
    }

    func testInlineRichParserSupportsUnderlineLightItalicAndMultiFont() {
        let md = """
        <u>下划线</u> **<u>粗体下划线</u>** <light>细体</light> <thin>极细</thin> \
        <serif>衬线</serif> <mono>等宽</mono> <font face="Georgia">*斜体Georgia*</font> \
        <span style="font-family: 'PingFang SC'; font-weight: 300; font-style: italic; text-decoration: underline">混合</span> \
        <mark>高亮</mark> <kbd>⌘K</kbd> <sup>上标</sup> <sub>下标</sub>
        """
        let runs = MarkdownInlineRichParser.parse(md)

        func run(containing substring: String) -> MarkdownInlineStyledRun? {
            runs.first { $0.text.contains(substring) }
        }

        XCTAssertEqual(run(containing: "下划线")?.style.isUnderline, true)

        let boldUnderline = run(containing: "粗体下划线")
        XCTAssertEqual(boldUnderline?.style.isBold, true)
        XCTAssertEqual(boldUnderline?.style.isUnderline, true)

        XCTAssertEqual(run(containing: "细体")?.style.weightOverride, .light)
        XCTAssertEqual(run(containing: "极细")?.style.weightOverride, .thin)
        XCTAssertEqual(run(containing: "衬线")?.style.familyOverride, .serif)
        XCTAssertEqual(run(containing: "等宽")?.style.familyOverride, .mono)

        let georgiaItalic = run(containing: "斜体Georgia")
        XCTAssertEqual(georgiaItalic?.style.familyOverride, .custom("Georgia"))
        XCTAssertEqual(georgiaItalic?.style.isItalic, true)

        let cssSpan = run(containing: "混合")
        XCTAssertEqual(cssSpan?.style.familyOverride, .custom("PingFang SC"))
        XCTAssertEqual(cssSpan?.style.weightOverride, .light)
        XCTAssertEqual(cssSpan?.style.isItalic, true)
        XCTAssertEqual(cssSpan?.style.isUnderline, true)

        XCTAssertEqual(run(containing: "高亮")?.style.isHighlight, true)
        XCTAssertEqual(run(containing: "⌘K")?.style.isKbd, true)
        XCTAssertEqual(run(containing: "上标")?.style.baselineMode, .superscript)
        XCTAssertEqual(run(containing: "下标")?.style.baselineMode, .subscript)
    }

    func testInlineRichParserProtectsCodeSpansEscapesAndGenerics() {
        let md = "a < b && List<String> and `<u>literal</u>` and \\<u>escaped\\</u>"
        let runs = MarkdownInlineRichParser.parse(md)
        let joined = runs.map(\.text).joined()
        XCTAssertTrue(joined.contains("a < b"))
        XCTAssertTrue(joined.contains("List<String>"))
        XCTAssertTrue(joined.contains("<u>literal</u>"))
        XCTAssertTrue(joined.contains("<u>escaped</u>"))
        XCTAssertFalse(runs.contains { $0.style.isUnderline })
    }

    @MainActor
    func testSelectableMarkdownBuildsAttributedStringWithRichTraitsAndFonts() {
        let typography = MarkdownTypographyStyle(
            bodyFontFamily: "PingFang SC",
            headingFontFamily: "Georgia",
            codeFontFamily: "Menlo",
            baseFontSize: 14,
            bodyWeight: .regular,
            boldWeight: .bold,
            scaleWithUI: false,
            uiScale: 1.0,
            fauxBoldStrength: 8.5
        )
        let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "<u>下划线</u> <light>细体</light> *斜体* <font face=\"Georgia\">衬线</font>",
            rawFallbackText: "fallback",
            fontSize: 14,
            weight: .regular,
            color: .primary,
            isHeading: false,
            typography: typography
        )

        let nsText = attr.string as NSString
        let underlineRange = nsText.range(of: "下划线")
        XCTAssertNotEqual(underlineRange.location, NSNotFound)
        let underlineVal = attr.attribute(.underlineStyle, at: underlineRange.location, effectiveRange: nil) as? Int
        XCTAssertEqual(underlineVal, NSUnderlineStyle.single.rawValue)

        let lightRange = nsText.range(of: "细体")
        let regularFont = attr.attribute(.font, at: underlineRange.location, effectiveRange: nil) as? NSFont
        let lightFont = attr.attribute(.font, at: lightRange.location, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(regularFont)
        XCTAssertNotNil(lightFont)
        if let regularFont, let lightFont {
            let regWeight = (CTFontCopyTraits(regularFont as CTFont)[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
            let lgtWeight = (CTFontCopyTraits(lightFont as CTFont)[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
            XCTAssertLessThan(lgtWeight, regWeight)
        }

        let italicRange = nsText.range(of: "斜体")
        let italicFont = attr.attribute(.font, at: italicRange.location, effectiveRange: nil) as? NSFont
        XCTAssertNotNil(italicFont)
        if let italicFont {
            let ct = italicFont as CTFont
            let hasNativeItalic = CTFontGetSymbolicTraits(ct).contains(.traitItalic)
            let hasObliqueMatrix = CTFontGetMatrix(ct).c > 0.1
            XCTAssertTrue(hasNativeItalic || hasObliqueMatrix)
        }

        let georgiaRange = nsText.range(of: "衬线")
        let georgiaFont = attr.attribute(.font, at: georgiaRange.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(georgiaFont?.familyName, "Georgia")
    }

    @MainActor
    func testMarkdownTypographySlotFallbackAndLineSpacing() {
        var style = MarkdownTypographyStyle(
            bodyFontFamily: "PingFang SC",
            headingFontFamily: "Helvetica Neue",
            codeFontFamily: "Menlo",
            baseFontSize: 13,
            bodyWeight: .regular,
            boldWeight: .bold,
            lineSpacing: 5.5,
            codeLineSpacing: 3.5,
            slotOverrides: [
                .h1: "Georgia",
                .blockquote: "Songti SC",
                .listLevel1: "Charter",
                .tableHeader: "Avenir Next",
                .mermaid: "Georgia",
            ],
            scaleWithUI: false,
            uiScale: 1.0,
            fauxBoldStrength: 8.5
        )

        XCTAssertEqual(style.resolvedFamily(for: .heading(level: 1)), "Georgia")
        XCTAssertEqual(style.resolvedFamily(for: .heading(level: 2)), "Helvetica Neue")
        XCTAssertEqual(style.resolvedFamily(for: .blockquote), "Songti SC")
        XCTAssertEqual(style.resolvedFamily(for: .list(depth: 1, isTask: false)), "Charter")
        // Level 2 falls back to Level 1 when not overridden explicitly.
        XCTAssertEqual(style.resolvedFamily(for: .list(depth: 2, isTask: false)), "Charter")
        style.slotOverrides[.listLevel2] = "Kaiti SC"
        XCTAssertEqual(style.resolvedFamily(for: .list(depth: 2, isTask: false)), "Kaiti SC")
        XCTAssertEqual(style.resolvedFamily(for: .tableHeader), "Avenir Next")
        XCTAssertEqual(style.resolvedFamily(for: .tableBody), "PingFang SC")
        XCTAssertEqual(style.resolvedFamily(for: .code), "Menlo")
        XCTAssertEqual(style.resolvedFamily(for: .mermaid), "Georgia")

        let attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "第一行\n第二行",
            rawFallbackText: "第一行\n第二行",
            fontSize: 13,
            weight: .regular,
            color: .primary,
            role: .blockquote,
            typography: style
        )
        let pStyle = attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let quoteFont = attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(quoteFont?.familyName, "Songti SC")
        XCTAssertEqual(pStyle?.lineSpacing, 0)
        if let quoteFont {
            let expectedMinLineHeight = MarkdownAttributedMeasurer.defaultLineHeight(for: quoteFont) + 5.5
            XCTAssertEqual(pStyle?.minimumLineHeight ?? 0, expectedMinLineHeight, accuracy: 0.01)
        }
        let baselineOffset = attr.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? CGFloat
        XCTAssertEqual(baselineOffset ?? 0, 2.75, accuracy: 0.01)
    }

    @MainActor
    func testMarkdownSlotSizeWeightEmphasisAndBoldUnderlineFallback() {
        var style = MarkdownTypographyStyle(
            bodyFontFamily: "PingFang SC",
            headingFontFamily: "Helvetica Neue",
            codeFontFamily: "Monaco",
            baseFontSize: 13,
            bodyWeight: .regular,
            boldWeight: .bold,
            lineSpacing: 8,
            codeLineSpacing: 2,
            slotOverrides: [:],
            slotStyles: [
                .blockquote: MarkdownSlotStyle(
                    fontFamily: "Georgia",
                    fontSize: 16,
                    fontWeight: .medium,
                    emphasis: .boldItalic
                ),
                .code: MarkdownSlotStyle(
                    fontFamily: "Monaco",
                    fontSize: 14,
                    fontWeight: .regular,
                    emphasis: .bold
                ),
            ],
            scaleWithUI: false,
            uiScale: 1.0,
            fauxBoldStrength: 8.5
        )

        let quoteAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "Quoted text",
            rawFallbackText: "Quoted text",
            fontSize: 12.5,
            weight: .regular,
            color: .primary,
            role: .blockquote,
            typography: style
        )
        let quoteFont = quoteAttr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(quoteFont?.pointSize ?? 0, 16, accuracy: 0.1)
        XCTAssertEqual(quoteFont?.familyName, "Georgia")
        XCTAssertTrue(quoteFont?.fontDescriptor.symbolicTraits.contains(.italic) == true)
        XCTAssertTrue(quoteFont?.fontDescriptor.symbolicTraits.contains(.bold) == true)

        // Code slot uses Monaco (single weight) + bold emphasis -> software faux bold (negative strokeWidth, no fallback underline).
        let codeAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "`token`",
            rawFallbackText: "`token`",
            fontSize: 13,
            weight: .regular,
            color: .primary,
            role: .body,
            typography: style
        )
        let codeFont = codeAttr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(codeFont?.pointSize ?? 0, 14, accuracy: 0.1)
        let strokeWidth = codeAttr.attribute(.strokeWidth, at: 0, effectiveRange: nil) as? Double
        XCTAssertEqual(strokeWidth ?? 0, -8.5, accuracy: 0.01)
        XCTAssertNil(codeAttr.attribute(.underlineStyle, at: 0, effectiveRange: nil))

        // Symmetrical baseline offset should be lineSpacing / 2 = 4.0.
        let baselineOffset = codeAttr.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? CGFloat
        XCTAssertEqual(baselineOffset ?? 0, 4.0, accuracy: 0.01)

        style.slotStyles[.mermaid] = MarkdownSlotStyle(fontFamily: "Georgia", fontSize: 15, fontWeight: .semiBold, emphasis: .italic)
        let mermaidStyle = style.mermaidTextStyle
        XCTAssertEqual(mermaidStyle.fontFamily, "Georgia")
        XCTAssertEqual(mermaidStyle.fontSize, 15)
        XCTAssertTrue(mermaidStyle.isItalic)

        // Body & default heading styles should cascade cleanly when per-level slots aren't overridden.
        style.slotStyles[.body] = MarkdownSlotStyle(fontFamily: "Songti SC", fontSize: 15, fontWeight: .regular, emphasis: .italic)
        style.slotStyles[.headingDefault] = MarkdownSlotStyle(fontFamily: "Kaiti SC", fontSize: 19, fontWeight: .bold, emphasis: .boldItalic)
        style.headingFontFamily = "Kaiti SC"
        let h2Attr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "Title",
            rawFallbackText: "Title",
            fontSize: 17,
            weight: .bold,
            color: .primary,
            isHeading: true,
            role: .heading(level: 2),
            typography: style
        )
        let h2Font = h2Attr.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(h2Font?.pointSize ?? 0, 19, accuracy: 0.1)
        XCTAssertEqual(h2Font?.familyName, "Kaiti SC")
        if let h2Font {
            let ct = h2Font as CTFont
            XCTAssertTrue(CTFontGetSymbolicTraits(ct).contains(.traitItalic) || CTFontGetMatrix(ct).c > 0.1)
        } else {
            XCTFail("Expected NSFont on H2 heading")
        }
    }

    func testMermaidLayoutAcceptsCustomFontFamily() throws {
        let source = """
        flowchart LR
            A[Start Node] --> B[End Node]
        """
        guard case let .flowchart(chart)? = MermaidDiagramParser.parse(source) else {
            return XCTFail("Expected parsed flowchart")
        }
        let textStyle = MermaidTextStyle(fontFamily: "Georgia", fontSize: 14, fontWeight: .semiBold, isBold: true, isItalic: true)
        let layout = MermaidGraphLayoutEngine.layoutFlowchart(chart, fontSize: 12, fontFamily: "Georgia", textStyle: textStyle)
        XCTAssertEqual(layout.nodes.count, 2)
        XCTAssertGreaterThan(layout.canvasSize.width, 0)
        XCTAssertGreaterThan(layout.canvasSize.height, 0)
    }

    func testCJKPunctuationAdjacentDoubleAsteriskBoldRendersProperly() {
        // Exact user-reported case: fullwidth closing parenthesis right before `**` followed by CJK character.
        let reported = "我们可以通过一套**多级确定性归因规则（Reply Threading Resolver）**把扁平消息还原成清晰的论坛父子楼层"
        let reportedRuns = MarkdownInlineRichParser.parse(reported)
        XCTAssertEqual(reportedRuns.map(\.text).joined(), "我们可以通过一套多级确定性归因规则（Reply Threading Resolver）把扁平消息还原成清晰的论坛父子楼层")
        let boldRun = reportedRuns.first { $0.text == "多级确定性归因规则（Reply Threading Resolver）" }
        XCTAssertEqual(boldRun?.style.isBold, true)
        XCTAssertFalse(reportedRuns.contains { $0.text.contains("**") })

        // Additional CJK + punctuation flanking edge cases.
        let extraCases: [(input: String, expectedBold: [String], expectedJoined: String)] = [
            ("在**（测试）**中", ["（测试）"], "在（测试）中"),
            ("这是**「重要」**和**《规范》**文档", ["「重要」", "《规范》"], "这是「重要」和《规范》文档"),
            ("支持**100%**可用", ["100%"], "支持100%可用"),
            ("使用**`code`**片段", ["code"], "使用code片段"),
            ("a**(b)**c", ["(b)"], "a(b)c"),
            ("**[`link`](https://example.com)**测试", ["link"], "link测试"),
            ("测试**a**和**b（c）**结束", ["a", "b（c）"], "测试a和b（c）结束"),
        ]
        for testCase in extraCases {
            let runs = MarkdownInlineRichParser.parse(testCase.input)
            XCTAssertEqual(runs.map(\.text).joined(), testCase.expectedJoined, "Input: \(testCase.input)")
            for snippet in testCase.expectedBold {
                XCTAssertEqual(
                    runs.first(where: { $0.text == snippet })?.style.isBold,
                    true,
                    "Expected '\(snippet)' to be bold in: \(testCase.input)"
                )
            }
        }

        // Bold+italic `***...***` next to CJK punctuation.
        let boldItalicRuns = MarkdownInlineRichParser.parse("测试***粗斜体（说明）***后")
        let biRun = boldItalicRuns.first { $0.text == "粗斜体（说明）" }
        XCTAssertEqual(biRun?.style.isBold, true)
        XCTAssertEqual(biRun?.style.isItalic, true)

        // Negative cases: spaced `**`, code spans, and escaped `\**` must remain literal.
        let spacedRuns = MarkdownInlineRichParser.parse("a ** b ** c")
        XCTAssertEqual(spacedRuns.map(\.text).joined(), "a ** b ** c")
        XCTAssertFalse(spacedRuns.contains { $0.style.isBold })

        let codeSpanRuns = MarkdownInlineRichParser.parse("keep `**literal**` and **bold（1）**ok")
        XCTAssertEqual(codeSpanRuns.first { $0.text == "**literal**" }?.style.isCode, true)
        XCTAssertEqual(codeSpanRuns.first { $0.text == "**literal**" }?.style.isBold, false)
        XCTAssertEqual(codeSpanRuns.first { $0.text == "bold（1）" }?.style.isBold, true)
    }

    func testMarkdownDocumentSourceLocatorFindsRenderedSelectionLines() {
        let source = """
        # Architecture Overview

        我们可以通过一套**多级确定性归因规则（Reply Threading Resolver）**把扁平消息还原成清晰的论坛父子楼层。

        - First bullet item
        - Second bullet with [Docs](https://example.com)

        ```swift
        let answer = 42
        ```
        """

        XCTAssertEqual(
            MarkdownDocumentSourceLocator.lineRange(forSelectedText: "Architecture Overview", in: source),
            1...1
        )
        XCTAssertEqual(
            MarkdownDocumentSourceLocator.lineRange(
                forSelectedText: "多级确定性归因规则（Reply Threading Resolver）",
                in: source
            ),
            3...3
        )
        XCTAssertEqual(
            MarkdownDocumentSourceLocator.lineRange(
                forSelectedText: "First bullet item\nSecond bullet with Docs",
                in: source
            ),
            5...6
        )
        XCTAssertEqual(
            MarkdownDocumentSourceLocator.lineRange(forSelectedText: "let answer = 42", in: source),
            9...9
        )
    }

    @MainActor
    func testMarkdownTextBrightnessSeparatesBodyHeadingBoldAndEmphasisColors() {
        let style = MarkdownTypographyStyle(
            bodyFontFamily: "PingFang SC",
            headingFontFamily: "Georgia",
            codeFontFamily: "Menlo",
            baseFontSize: 13,
            bodyWeight: .regular,
            boldWeight: .bold,
            lineSpacing: 3,
            codeLineSpacing: 2,
            slotOverrides: [:],
            scaleWithUI: false,
            uiScale: 1.0,
            fauxBoldStrength: 5.5,
            bodyBrightness: 60,
            headingBrightness: 95,
            boldBrightness: 85,
            emphasisBrightness: 72
        )

        func srgbLuminance(_ color: NSColor?) -> Double? {
            guard let srgb = color?.usingColorSpace(.sRGB) else { return nil }
            return 0.2126 * Double(srgb.redComponent) + 0.7152 * Double(srgb.greenComponent) + 0.0722 * Double(srgb.blueComponent)
        }

        let paragraphAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "plain **bold** *italic* <mark>marked</mark> <u>under</u> `code` [link](https://example.com)",
            rawFallbackText: "fallback",
            fontSize: 13,
            weight: .regular,
            color: .difText,
            role: .body,
            typography: style,
            colorScheme: .dark
        )
        let nsParagraph = paragraphAttr.string as NSString
        let plainColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "plain").location, effectiveRange: nil) as? NSColor
        let boldColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "bold").location, effectiveRange: nil) as? NSColor
        let italicColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "italic").location, effectiveRange: nil) as? NSColor
        let markedColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "marked").location, effectiveRange: nil) as? NSColor
        let underColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "under").location, effectiveRange: nil) as? NSColor
        let codeColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "code").location, effectiveRange: nil) as? NSColor
        let linkColor = paragraphAttr.attribute(.foregroundColor, at: nsParagraph.range(of: "link").location, effectiveRange: nil) as? NSColor

        let headingAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "**Section Title**",
            rawFallbackText: "Section Title",
            fontSize: 18,
            weight: .bold,
            color: .difText,
            isHeading: true,
            role: .heading(level: 1),
            typography: style,
            colorScheme: .dark
        )
        let headingColor = headingAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor

        let quoteAttr = AlmaSelectableMarkdownText.Coordinator.buildAttributedString(
            linkedMarkdown: "quoted line",
            rawFallbackText: "quoted line",
            fontSize: 13,
            weight: .regular,
            color: .difText,
            role: .blockquote,
            typography: style,
            colorScheme: .dark
        )
        let quoteColor = quoteAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor

        guard let plainLuma = srgbLuminance(plainColor),
              let codeLuma = srgbLuminance(codeColor),
              let emphasisLuma = srgbLuminance(italicColor),
              let markedLuma = srgbLuminance(markedColor),
              let underLuma = srgbLuminance(underColor),
              let quoteLuma = srgbLuminance(quoteColor),
              let boldLuma = srgbLuminance(boldColor),
              let headingLuma = srgbLuminance(headingColor) else {
            return XCTFail("Expected concrete sRGB colors for all roles")
        }

        // Body & inline code follow bodyBrightness (60)
        XCTAssertEqual(plainLuma, codeLuma, accuracy: 0.001)
        // Italic, highlight, underline, and blockquote follow emphasisBrightness (72)
        XCTAssertEqual(emphasisLuma, markedLuma, accuracy: 0.001)
        XCTAssertEqual(emphasisLuma, underLuma, accuracy: 0.001)
        XCTAssertEqual(emphasisLuma, quoteLuma, accuracy: 0.001)
        // Dark mode luminance strictly follows 60 < 72 < 85 < 95
        XCTAssertLessThan(plainLuma, emphasisLuma)
        XCTAssertLessThan(emphasisLuma, boldLuma)
        XCTAssertLessThan(boldLuma, headingLuma)
        // Links preserve accent color
        XCTAssertEqual(linkColor?.hexString, Palette.accent.resolvedAppearanceColor(isDark: true).hexString)

        // Light mode stays dark & crisp: higher brightness yields darker ink (lower luminance).
        let lightPlain = style.resolvedNSColor(for: MarkdownInlineSpanStyle(), blockRole: .body, isHeading: false, baseColor: .difText, colorScheme: .light)
        let lightHeading = style.resolvedNSColor(for: MarkdownInlineSpanStyle(), blockRole: .heading(level: 1), isHeading: true, baseColor: .difText, colorScheme: .light)
        guard let lightPlainLuma = srgbLuminance(lightPlain),
              let lightHeadingLuma = srgbLuminance(lightHeading) else {
            return XCTFail("Expected sRGB light colors")
        }
        XCTAssertGreaterThan(lightPlainLuma, lightHeadingLuma)
        XCTAssertLessThan(lightPlainLuma, 0.35)
    }

    func testSelectionPillLayoutPlacesAboveWhenClearanceSufficient() {
        let placement = AlmaSelectionPillLayout.resolvePlacement(
            anchorRect: CGRect(x: 120, y: 200, width: 180, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            pillSize: CGSize(width: 220, height: 28),
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 110,
            clampToVisibleBounds: true
        )
        XCTAssertEqual(placement, AlmaSelectionPillLayout.Placement(x: 100, y: 166))
    }

    func testSelectionPillLayoutFlipsBelowWhenNearTopEdge() {
        let placement = AlmaSelectionPillLayout.resolvePlacement(
            anchorRect: CGRect(x: 120, y: 8, width: 180, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            pillSize: CGSize(width: 220, height: 28),
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 110,
            clampToVisibleBounds: true
        )
        XCTAssertEqual(placement, AlmaSelectionPillLayout.Placement(x: 100, y: 34))
    }

    func testSelectionPillLayoutHidesWhenScrolledAboveOrUnderComposer() {
        let scrolledAbove = AlmaSelectionPillLayout.resolvePlacement(
            anchorRect: CGRect(x: 80, y: -30, width: 160, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            pillSize: CGSize(width: 220, height: 28),
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 120,
            clampToVisibleBounds: true
        )
        XCTAssertNil(scrolledAbove)

        let underComposer = AlmaSelectionPillLayout.resolvePlacement(
            anchorRect: CGRect(x: 80, y: 590, width: 160, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            pillSize: CGSize(width: 220, height: 28),
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 120,
            clampToVisibleBounds: true
        )
        XCTAssertNil(underComposer)
    }

    func testSelectionBubbleLayoutPlacesBottomArrowAboveAndFlipsTopArrowNearTopEdge() {
        let bubbleSize = CGSize(width: 340, height: 150)

        // Sufficient clearance above -> bubble sits above selection with bottom arrow pointing down.
        let above = AlmaSelectionPillLayout.resolveBubblePlacement(
            anchorRect: CGRect(x: 160, y: 260, width: 180, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            bubbleSize: bubbleSize,
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 110,
            clampToVisibleBounds: true
        )
        XCTAssertEqual(above?.arrowEdge, .bottom)
        XCTAssertEqual(above?.x, 80)
        XCTAssertEqual(above?.y, 106)
        XCTAssertEqual(above?.arrowCenterX, 170)

        // Near top edge -> flips below selection with top arrow pointing up.
        let below = AlmaSelectionPillLayout.resolveBubblePlacement(
            anchorRect: CGRect(x: 20, y: 24, width: 80, height: 20),
            containerSize: CGSize(width: 600, height: 700),
            bubbleSize: bubbleSize,
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 110,
            clampToVisibleBounds: true
        )
        XCTAssertEqual(below?.arrowEdge, .top)
        XCTAssertEqual(below?.x, 8)
        XCTAssertEqual(below?.y, 48)
        // Anchor midX is 60; bubble starts at x = 8, so arrow points at 52pt from leading edge.
        XCTAssertEqual(below?.arrowCenterX, 52)
    }

    func testPopoverBubbleShapeAndMultilineAnnotationEditorDefaults() {
        let rect = CGRect(x: 0, y: 0, width: 340, height: 150)
        let bottomPath = AlmaPopoverBubbleShape(arrowEdge: .bottom, arrowCenterX: 170).path(in: rect)
        let topPath = AlmaPopoverBubbleShape(arrowEdge: .top, arrowCenterX: 60).path(in: rect)
        XCTAssertFalse(bottomPath.isEmpty)
        XCTAssertFalse(topPath.isEmpty)
        XCTAssertLessThanOrEqual(bottomPath.boundingRect.maxY, rect.maxY + 0.5)
        XCTAssertGreaterThanOrEqual(topPath.boundingRect.minY, rect.minY - 0.5)

        let threeLineH = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 3)
        let sixLineH = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 6)
        let oneLineH = AlmaMultilineAnnotationEditor.defaultHeight(forLines: 1)
        XCTAssertGreaterThan(threeLineH, oneLineH * 1.8)
        XCTAssertGreaterThan(sixLineH, threeLineH)

        // Unclamped bubble placement (used by Editor/Diff quick-ask overlay) also flips cleanly.
        let editorBubble = CGSize(width: 420, height: 240)
        let editorAbove = AlmaSelectionPillLayout.resolveBubblePlacement(
            anchorRect: CGRect(x: 120, y: 320, width: 220, height: 24),
            containerSize: CGSize(width: 800, height: 700),
            bubbleSize: editorBubble,
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 0,
            clampToVisibleBounds: false,
            gap: 6
        )
        XCTAssertEqual(editorAbove?.arrowEdge, .bottom)
        XCTAssertEqual(editorAbove?.y, 74)

        let editorBelow = AlmaSelectionPillLayout.resolveBubblePlacement(
            anchorRect: CGRect(x: 120, y: 40, width: 220, height: 24),
            containerSize: CGSize(width: 800, height: 700),
            bubbleSize: editorBubble,
            visibleTopY: 0,
            visibleBottomY: 700,
            bottomExclusionInset: 0,
            clampToVisibleBounds: false,
            gap: 6
        )
        XCTAssertEqual(editorBelow?.arrowEdge, .top)
        XCTAssertEqual(editorBelow?.y, 70)
    }

    @MainActor
    func testSelectionPillHostTracksActiveCoordinatorAndClearsOnSwitch() {
        let host = AlmaSelectionPillHost()
        let coordA = AlmaMarkdownSelectionCoordinator()
        let coordB = AlmaMarkdownSelectionCoordinator()
        coordA.pillHostController = host
        coordB.pillHostController = host

        let tvA = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        tvA.string = "First message selection"
        tvA.setSelectedRange(NSRange(location: 0, length: 5))
        coordA.updateSelection(text: "First", localRect: CGRect(x: 0, y: 0, width: 40, height: 18), from: tvA)
        XCTAssertTrue(host.activeCoordinator === coordA)

        let tvB = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        tvB.string = "Second message selection"
        tvB.setSelectedRange(NSRange(location: 0, length: 6))
        coordB.updateSelection(text: "Second", localRect: CGRect(x: 0, y: 0, width: 50, height: 18), from: tvB)
        XCTAssertTrue(host.activeCoordinator === coordB)
        XCTAssertEqual(coordA.selectedText, "")

        coordB.clearSelection()
        XCTAssertNil(host.activeCoordinator)
    }

    @MainActor
    func testInlineCitationAnnotationPreservesSelectionUntilConfirmOrCancel() async throws {
        let coordinator = AlmaMarkdownSelectionCoordinator()
        let tv = AlmaSelectableMarkdownText.SelectableTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 60))
        tv.string = "Prefix snippet suffix"
        tv.isEditable = false
        tv.selectionCoordinator = coordinator

        var captured: [(String, String?, String?, String?)] = []
        coordinator.onCiteSelection = { snippet, prefix, suffix, comment in
            captured.append((snippet, prefix, suffix, comment))
        }

        tv.setSelectedRange(NSRange(location: 7, length: 7))
        coordinator.updateSelection(text: "snippet", localRect: CGRect(x: 40, y: 0, width: 60, height: 18), from: tv)
        XCTAssertFalse(coordinator.isAnnotatingCitation)

        // Triggering citation annotation keeps selection intact.
        coordinator.triggerAsk()
        XCTAssertTrue(coordinator.isAnnotatingCitation)
        XCTAssertEqual(coordinator.selectedText, "snippet")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 7, length: 7))
        XCTAssertTrue(captured.isEmpty)

        // Resigning first responder (e.g. focusing the inline TextField) must NOT clear selection while annotating.
        _ = tv.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(coordinator.isAnnotatingCitation)
        XCTAssertEqual(coordinator.selectedText, "snippet")
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 7, length: 7))

        // Confirming passes the trimmed comment and clears selection.
        coordinator.submitCitationAnnotation("  explain this  ")
        XCTAssertFalse(coordinator.isAnnotatingCitation)
        XCTAssertEqual(coordinator.selectedText, "")
        XCTAssertEqual(tv.selectedRange().length, 0)
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.0, "snippet")
        XCTAssertEqual(captured.first?.1, "Prefix")
        XCTAssertEqual(captured.first?.2, "suffix")
        XCTAssertEqual(captured.first?.3, "explain this")

        // Canceling (Esc) clears selection without emitting a citation.
        tv.setSelectedRange(NSRange(location: 7, length: 7))
        coordinator.updateSelection(text: "snippet", localRect: CGRect(x: 40, y: 0, width: 60, height: 18), from: tv)
        coordinator.triggerAsk()
        XCTAssertTrue(coordinator.isAnnotatingCitation)
        coordinator.clearSelection()
        XCTAssertFalse(coordinator.isAnnotatingCitation)
        XCTAssertEqual(coordinator.selectedText, "")
        XCTAssertEqual(tv.selectedRange().length, 0)
        XCTAssertEqual(captured.count, 1)

        // Long multiline comment (> 2000 chars with newlines) passes through untruncated.
        let longMultiline = Array(repeating: "第一行中文批注内容\nSecond line detail", count: 80).joined(separator: "\n")
        tv.setSelectedRange(NSRange(location: 7, length: 7))
        coordinator.updateSelection(text: "snippet", localRect: CGRect(x: 40, y: 0, width: 60, height: 18), from: tv)
        coordinator.triggerAsk()
        XCTAssertTrue(coordinator.isAnnotatingCitation)
        coordinator.submitCitationAnnotation(longMultiline)
        XCTAssertEqual(captured.count, 2)
        XCTAssertEqual(captured.last?.3, longMultiline)
    }

    func testFontResolutionCacheMatchesUncachedAndSurvivesClear() {
        SystemFonts.clearCaches()
        let f1 = SystemFonts.resolveCTFont(family: "Helvetica Neue", size: 14, weight: .bold, italic: false)
        let f2 = SystemFonts.resolveCTFont(family: "Helvetica Neue", size: 14, weight: .bold, italic: false)
        XCTAssertEqual(CTFontCopyPostScriptName(f1) as String, CTFontCopyPostScriptName(f2) as String)

        let boldDiff1 = SystemFonts.canRenderBoldDifference(family: "Helvetica Neue", baseWeight: .regular, boldWeight: .bold)
        let boldDiff2 = SystemFonts.canRenderBoldDifference(family: "Helvetica Neue", baseWeight: .regular, boldWeight: .bold)
        XCTAssertEqual(boldDiff1, boldDiff2)
        XCTAssertTrue(boldDiff1)

        let code1 = CodeFont.resolveFont(family: "Menlo", size: 13, weight: .regular, italic: false, ligatures: true)
        let code2 = CodeFont.resolveFont(family: "Menlo", size: 13, weight: .regular, italic: false, ligatures: true)
        XCTAssertEqual(CTFontCopyPostScriptName(code1) as String, CTFontCopyPostScriptName(code2) as String)

        SystemFonts.clearCaches()
        let f3 = SystemFonts.resolveCTFont(family: "Helvetica Neue", size: 14, weight: .bold, italic: false)
        XCTAssertEqual(CTFontCopyPostScriptName(f1) as String, CTFontCopyPostScriptName(f3) as String)
    }

    func testInlineParserFastPathAndMarkupPreservation() {
        let plain = "这是一段没有任何特殊符号的纯中文和英文混合文本 Plain text 12345"
        let plainRuns = MarkdownInlineRichParser.parse(plain)
        XCTAssertEqual(plainRuns.count, 1)
        XCTAssertEqual(plainRuns.first?.text, plain)
        XCTAssertEqual(plainRuns.first?.style, MarkdownInlineSpanStyle())

        let rich = "前文 **加粗（中文）** 与 `code_span` 和 [链接](https://example.com) 以及 <u>下划线</u>"
        let richRuns1 = MarkdownInlineRichParser.parse(rich)
        let richRuns2 = MarkdownInlineRichParser.parse(rich)
        XCTAssertEqual(richRuns1, richRuns2)
        XCTAssertTrue(richRuns1.contains { $0.style.isBold && $0.text.contains("加粗（中文）") })
        XCTAssertTrue(richRuns1.contains { $0.style.isCode && $0.text == "code_span" })
        XCTAssertTrue(richRuns1.contains { $0.style.link?.absoluteString == "https://example.com" })
        XCTAssertTrue(richRuns1.contains { $0.style.isUnderline && $0.text == "下划线" })

        let autoLink = "访问 https://example.com/docs 查看详情"
        let autoRuns = MarkdownInlineRichParser.parse(autoLink)
        XCTAssertTrue(autoRuns.contains { $0.style.link?.absoluteString == "https://example.com/docs" })
    }

    func testInlineTypographyKeyIsolatesUnrelatedSlots() {
        var styleA = MarkdownTypographyStyle(
            bodyFontFamily: "PingFang SC",
            headingFontFamily: "Helvetica Neue",
            codeFontFamily: "Menlo",
            baseFontSize: 14,
            bodyWeight: .regular,
            boldWeight: .bold,
            lineSpacing: 3,
            codeLineSpacing: 2,
            slotOverrides: [:],
            slotStyles: [:],
            scaleWithUI: false,
            uiScale: 1.0
        )
        var styleB = styleA
        styleB.slotStyles[.mermaid] = MarkdownSlotStyle(fontFamily: "Georgia", fontSize: 16, fontWeight: .bold, emphasis: .italic)
        styleB.slotStyles[.h1] = MarkdownSlotStyle(fontFamily: "Georgia", fontSize: 28, fontWeight: .black, emphasis: .bold)

        // Changing unrelated slots (.mermaid, .h1) must NOT invalidate body inline cache keys.
        XCTAssertEqual(
            styleA.inlineSignatureKey(for: .body, isHeading: false),
            styleB.inlineSignatureKey(for: .body, isHeading: false)
        )
        // Changing .h1 MUST invalidate heading(level: 1) key.
        XCTAssertNotEqual(
            styleA.inlineSignatureKey(for: .heading(level: 1), isHeading: true),
            styleB.inlineSignatureKey(for: .heading(level: 1), isHeading: true)
        )
        // Changing .code MUST invalidate body key (since body can contain inline code spans).
        styleA.slotStyles[.code] = MarkdownSlotStyle(fontFamily: "Courier", fontSize: 12, fontWeight: .medium, emphasis: .regular)
        XCTAssertNotEqual(
            styleA.inlineSignatureKey(for: .body, isHeading: false),
            styleB.inlineSignatureKey(for: .body, isHeading: false)
        )
    }

    func testSourceLocatorCachedIndexMatchesHeadingsListsAndMultiLineSelections() {
        let doc = """
        # 第一章 系统架构
        普通段落文本
        - **关键步骤**：点击 [迁移文档](https://example.com/doc) 开始执行
        - 第二步校验 `cross_server_state` 状态
        第五行收尾内容
        """
        XCTAssertEqual(MarkdownDocumentSourceLocator.lineRange(forSelectedText: "第一章 系统架构", in: doc), 1...1)
        XCTAssertEqual(MarkdownDocumentSourceLocator.lineRange(forSelectedText: "关键步骤：点击 迁移文档 开始执行", in: doc), 3...3)
        XCTAssertEqual(
            MarkdownDocumentSourceLocator.lineRange(
                forSelectedText: "关键步骤：点击 迁移文档 开始执行\n第二步校验 cross_server_state 状态",
                in: doc
            ),
            3...4
        )
        // Repeated queries hit cached index and return identical line ranges.
        XCTAssertEqual(MarkdownDocumentSourceLocator.lineRange(forSelectedText: "第五行收尾内容", in: doc), 5...5)
    }

    func testTimelineSegmentGroupCacheDistinguishesMutatedToolOutput() {
        let fixedID = UUID()
        let itemA = AgentTurnItem(
            id: fixedID,
            kind: .toolCall(
                id: "call-1",
                title: "bash",
                kind: "command",
                input: "echo hi",
                output: "short",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 10
            )
        )
        let itemB = AgentTurnItem(
            id: fixedID,
            kind: .toolCall(
                id: "call-1",
                title: "bash",
                kind: "command",
                input: "echo hi",
                output: "much longer output payload",
                status: .outputAvailable,
                segmentKey: nil,
                durationMs: 12
            )
        )
        let segA = AlmaTimelineSegment.group([itemA], isTurnActive: false)
        let segB = AlmaTimelineSegment.group([itemB], isTurnActive: false)
        func firstToolOutput(in segments: [AlmaTimelineSegment]) -> String? {
            for seg in segments {
                switch seg {
                case .item(let item):
                    if case let .toolCall(_, _, _, _, out, _, _, _) = item.kind { return out }
                case .toolGroup(_, let entries):
                    if let out = entries.first?.output { return out }
                case .activityGroup(_, let steps):
                    for step in steps {
                        if case .toolCall(let entry) = step { return entry.output }
                    }
                case .subagentGroup:
                    break
                }
            }
            return nil
        }
        XCTAssertEqual(firstToolOutput(in: segA), "short")
        XCTAssertEqual(firstToolOutput(in: segB), "much longer output payload")
    }

    @MainActor
    func testAnchorBoxBridgeUpdatesBoxWithoutStateBinding() {
        let box = AlmaMarkdownAnchorBox()
        let coordinator = AlmaMarkdownSelectionCoordinator()
        coordinator.externalAnchorBox = box
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        box.view = host
        XCTAssertTrue(coordinator.externalAnchorBox?.view === host)
    }

    func testMarkdownBlockCacheIsCachedReflectsPrewarmState() {
        let unique = "# Cache Check \(UUID().uuidString)\n\nParagraph with **bold**."
        XCTAssertFalse(MarkdownBlockCache.shared.isCached(unique))
        MarkdownBlockCache.shared.prewarm(markdowns: [unique], repoRootPath: nil)
        XCTAssertTrue(MarkdownBlockCache.shared.isCached(unique))
    }

    @MainActor
    func testViewerMarkdownPreviewScrollMemoryCapturesRestoresAndIsolatesFiles() {
        let viewer = ViewerModel()
        let root = URL(fileURLWithPath: "/tmp")
        let reqA = DiffRequest(root: root, path: "diffcode-md-scroll-test-a-\(UUID().uuidString).md", source: .file)
        let reqB = DiffRequest(root: root, path: "diffcode-md-scroll-test-b-\(UUID().uuidString).md", source: .file)
        let keyA = ViewerModel.markdownDocumentKey(for: reqA)
        let keyB = ViewerModel.markdownDocumentKey(for: reqB)

        let savedA = ViewerModel.MarkdownPreviewScrollState(
            offsetY: 1420.5,
            anchorRowIndex: 18,
            anchorRowDeltaY: 14.0
        )
        viewer.recordMarkdownPreviewScroll(savedA, forKey: keyA)

        // Different document never inherits previous document's scroll offset.
        XCTAssertNil(viewer.consumeMarkdownPreviewRestoreTarget(forKey: keyB))
        // Target document restores exact recorded state.
        XCTAssertEqual(viewer.consumeMarkdownPreviewRestoreTarget(forKey: keyA), savedA)

        // Active provider capture feeds worktree snapshot (used on project switch).
        let mdBuf = TextBuffer(lines: ["# Title", "", "Body paragraph"])
        viewer.request = reqA
        viewer.document = DiffDocument(
            left: mdBuf,
            right: mdBuf,
            hunks: [],
            language: LanguageSpec.detect(path: reqA.path),
            content: .text,
            isPlainFile: true
        )
        viewer.isMarkdownRendered = true
        viewer.loadedMarkdownDocumentKey = keyA
        viewer.activeMarkdownScrollProvider = {
            (keyA, ViewerModel.MarkdownPreviewScrollState(offsetY: 2048, anchorRowIndex: 26, anchorRowDeltaY: 6))
        }
        let captured = viewer.captureWorktreeState()
        XCTAssertEqual(captured?.markdownPreviewScroll?.offsetY, 2048)
        XCTAssertEqual(captured?.markdownPreviewScroll?.anchorRowIndex, 26)
        XCTAssertEqual(viewer.consumeMarkdownPreviewRestoreTarget(forKey: keyA)?.offsetY, 2048)

        // Pending worktree restore takes priority when matching the active document.
        viewer.pendingWorktreeRestore = ViewerModel.PendingWorktreeRestore(
            request: reqA,
            scrollOrigin: nil,
            caret: nil,
            focusedHunk: nil,
            expandedFoldSegments: [],
            markdownPreviewScroll: ViewerModel.MarkdownPreviewScrollState(offsetY: 3120, anchorRowIndex: 42, anchorRowDeltaY: 3)
        )
        XCTAssertEqual(viewer.consumeMarkdownPreviewRestoreTarget(forKey: keyA)?.offsetY, 3120)
        XCTAssertNil(viewer.pendingWorktreeRestore)
    }

    @MainActor
    func testMarkdownPreviewHostPoolHitEvictionAndContentInvalidation() {
        let viewer = ViewerModel()
        let pool = MarkdownPreviewHostPool.pool(for: viewer)
        for i in 0..<5 {
            let key = "/tmp/doc-\(i).md"
            let entry = MarkdownPreviewHostPool.Entry(
                documentKey: key,
                markdown: "# Doc \(i)",
                repoRootPath: "/tmp",
                note: nil,
                colorScheme: .dark,
                callbackBox: MarkdownPreviewCallbackBox(),
                clearRelay: MarkdownPreviewSelectionClearRelay(),
                scrollProviderBox: MarkdownPreviewScrollProviderBox(),
                hostingView: NSHostingView(rootView: AnyView(EmptyView()))
            )
            pool.store(entry)
        }
        // Capacity capped at 4: oldest (/tmp/doc-0.md) evicted, newer docs hit.
        XCTAssertEqual(pool.cachedCount, MarkdownPreviewHostPool.maxCachedDocuments)
        XCTAssertNil(pool.matchingEntry(documentKey: "/tmp/doc-0.md", markdown: "# Doc 0", repoRootPath: "/tmp", note: nil, colorScheme: .dark))
        XCTAssertNotNil(pool.matchingEntry(documentKey: "/tmp/doc-4.md", markdown: "# Doc 4", repoRootPath: "/tmp", note: nil, colorScheme: .dark))
        // Editing content or switching colorScheme invalidates the pooled entry.
        XCTAssertNil(pool.matchingEntry(documentKey: "/tmp/doc-4.md", markdown: "# Doc 4 edited", repoRootPath: "/tmp", note: nil, colorScheme: .dark))
        XCTAssertNil(pool.matchingEntry(documentKey: "/tmp/doc-3.md", markdown: "# Doc 3", repoRootPath: "/tmp", note: nil, colorScheme: .light))

        // Typography changes (slot styles / font sizes) must invalidate pooled entries.
        var customTypography = MarkdownTypographyStyle.current()
        customTypography.baseFontSize += 2
        XCTAssertNil(
            pool.matchingEntry(
                documentKey: "/tmp/doc-4.md",
                markdown: "# Doc 4",
                repoRootPath: "/tmp",
                note: nil,
                colorScheme: .dark,
                typography: customTypography
            )
        )

        // Large hidden documents are released when exiting preview via trimHiddenEntries.
        let bigMarkdown = String(repeating: "Line of preview content.\n", count: 6_000)
        let bigEntry = MarkdownPreviewHostPool.Entry(
            documentKey: "/tmp/big.md",
            markdown: bigMarkdown,
            repoRootPath: "/tmp",
            note: nil,
            colorScheme: .dark,
            callbackBox: MarkdownPreviewCallbackBox(),
            clearRelay: MarkdownPreviewSelectionClearRelay(),
            scrollProviderBox: MarkdownPreviewScrollProviderBox(),
            hostingView: NSHostingView(rootView: AnyView(EmptyView()))
        )
        pool.store(bigEntry)
        XCTAssertNotNil(pool.matchingEntry(documentKey: "/tmp/big.md", markdown: bigMarkdown, repoRootPath: "/tmp", note: nil, colorScheme: .dark))
        pool.trimHiddenEntries(excludingKey: nil)
        XCTAssertNil(pool.matchingEntry(documentKey: "/tmp/big.md", markdown: bigMarkdown, repoRootPath: "/tmp", note: nil, colorScheme: .dark))
    }

    @MainActor
    func testMarkdownPreviewScrollMemoryRetainsAllEntriesBeyondSixtyFourAndProviderBoxHooks() {
        let viewer = ViewerModel()
        for i in 0..<80 {
            let key = "/tmp/md-all-\(i).md"
            viewer.recordMarkdownPreviewScroll(
                ViewerModel.MarkdownPreviewScrollState(offsetY: CGFloat(100 + i), anchorRowIndex: i, anchorRowDeltaY: -2),
                forKey: key
            )
        }
        XCTAssertEqual(viewer.markdownPreviewScrollMemory.count, 80)
        XCTAssertEqual(viewer.consumeMarkdownPreviewRestoreTarget(forKey: "/tmp/md-all-0.md")?.offsetY, 100)
        XCTAssertEqual(viewer.consumeMarkdownPreviewRestoreTarget(forKey: "/tmp/md-all-79.md")?.offsetY, 179)

        let box = MarkdownPreviewScrollProviderBox()
        var restoredTarget: ViewerModel.MarkdownPreviewScrollState?
        var hidCount = 0
        box.restore = { restoredTarget = $0 }
        box.prepareForHide = { hidCount += 1 }
        let target = ViewerModel.MarkdownPreviewScrollState(offsetY: 640, anchorRowIndex: 12, anchorRowDeltaY: -4)
        box.restore?(target)
        box.prepareForHide?()
        XCTAssertEqual(restoredTarget, target)
        XCTAssertEqual(hidCount, 1)
    }

    @MainActor
    func testViewerFileViewportMemoryRestoresFilesAcrossProjectsAndRespectsExplicitLine() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("dif-viewport-mem-\(UUID().uuidString)", isDirectory: true)
        let repoA = tempDir.appendingPathComponent("RepoA", isDirectory: true)
        let repoB = tempDir.appendingPathComponent("RepoB", isDirectory: true)
        try fm.createDirectory(at: repoA, withIntermediateDirectories: true)
        try fm.createDirectory(at: repoB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let fileA1 = repoA.appendingPathComponent("A1.swift")
        let fileA2 = repoA.appendingPathComponent("A2.swift")
        let fileB1 = repoB.appendingPathComponent("B1.swift")
        let makeLines: (String) -> String = { prefix in
            (1...240).map { "let \(prefix)_line_\($0) = \($0)" }.joined(separator: "\n")
        }
        try makeLines("a1").write(to: fileA1, atomically: true, encoding: .utf8)
        try makeLines("a2").write(to: fileA2, atomically: true, encoding: .utf8)
        try makeLines("b1").write(to: fileB1, atomically: true, encoding: .utf8)

        let viewer = ViewerModel()
        viewer.settings = .shared
        let container = CodeScrollContainer(frame: NSRect(x: 0, y: 0, width: 900, height: 320))
        container.layoutSubtreeIfNeeded()
        viewer.attach(container)

        let reqA1 = DiffRequest(root: repoA, path: "A1.swift", source: .file)
        let reqA2 = DiffRequest(root: repoA, path: "A2.swift", source: .file)
        let reqB1 = DiffRequest(root: repoB, path: "B1.swift", source: .file)

        // Open A1, scroll deep and place caret
        viewer.open(reqA1)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        container.canvas.placeCaret(line: 140, column: 6)
        let targetOriginA1 = CGPoint(x: 0, y: 1200)
        container.restoreScrollOrigin(targetOriginA1)
        let recordedScrollA1 = container.scrollOrigin

        // Switch to A2 (same project), scroll elsewhere
        viewer.open(reqA2)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        container.canvas.placeCaret(line: 80, column: 2)
        container.restoreScrollOrigin(CGPoint(x: 0, y: 500))
        let recordedScrollA2 = container.scrollOrigin

        // Switch to B1 (different project)
        viewer.open(reqB1)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        container.canvas.placeCaret(line: 190, column: 4)
        container.restoreScrollOrigin(CGPoint(x: 0, y: 1600))
        let recordedScrollB1 = container.scrollOrigin

        // Return to A1 without explicit line -> restores A1's last position & caret
        viewer.open(reqA1)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.scrollOrigin.y, recordedScrollA1.y, accuracy: 2.0)
        XCTAssertEqual(viewer.currentCaretPosition(), TextPosition(row: 140, column: 6))

        // Return to A2 -> restores A2's last position & caret
        viewer.open(reqA2)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.scrollOrigin.y, recordedScrollA2.y, accuracy: 2.0)
        XCTAssertEqual(viewer.currentCaretPosition(), TextPosition(row: 80, column: 2))

        // Return to B1 -> restores B1's last position & caret
        viewer.open(reqB1)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(container.scrollOrigin.y, recordedScrollB1.y, accuracy: 2.0)
        XCTAssertEqual(viewer.currentCaretPosition(), TextPosition(row: 190, column: 4))

        // Explicit line jump overrides remembered viewport position
        viewer.open(reqA1, line: 12, column: 3)
        await viewer.loadTask?.value
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(viewer.currentCaretPosition(), TextPosition(row: 11, column: 3))

        // Diff vs plain file keys stay isolated for the same file path
        let diffReq = DiffRequest(root: repoA, path: "A1.swift", source: .worktree(base: "HEAD"))
        XCTAssertNotEqual(
            ViewerModel.fileViewportKey(for: reqA1),
            ViewerModel.fileViewportKey(for: diffReq)
        )
        XCTAssertNil(ViewerModel.fileViewportKey(for: diffReq, groupHunks: GroupHunkFilter(groupID: UUID(), title: "g", summary: "", includedRawHunks: [0])))
    }

    func testExtractAttributeHandlesTurkishCapitalIWithDotWithoutCrash() {
        let turkishAttrs = #"title="İSTANBUL İZMİR" SRC="https://example.com/img.png" alt='İçerik'"#
        XCTAssertEqual(MarkdownInlineRichParser.extractAttribute("src", from: turkishAttrs), "https://example.com/img.png")
        XCTAssertEqual(MarkdownInlineRichParser.extractAttribute("title", from: turkishAttrs), "İSTANBUL İZMİR")
        XCTAssertEqual(MarkdownInlineRichParser.extractAttribute("alt", from: turkishAttrs), "İçerik")
        XCTAssertNil(MarkdownInlineRichParser.extractAttribute("href", from: turkishAttrs))
    }

    func testDeeplyNestedBlockquotesAndListsDoNotStackOverflow() {
        let deepQuote = String(repeating: "> ", count: 500) + "deeply nested quote text"
        let quoteBlocks = MarkdownDocumentParser.parse(deepQuote)
        XCTAssertFalse(quoteBlocks.isEmpty)

        let deepList = (0..<500).map { i in
            String(repeating: "  ", count: i) + "- item \(i)"
        }.joined(separator: "\n")
        let listBlocks = MarkdownDocumentParser.parse(deepList)
        XCTAssertFalse(listBlocks.isEmpty)
    }

    func testBacktickRunMatchingExponentiationAndCJKBoldPreservation() {
        // Double-backtick code span containing a single backtick and <br> must stay untouched.
        let codeSpanWithBr = "Use ``a`b<br>c`` inline"
        let runs = MarkdownInlineRichParser.parse(codeSpanWithBr)
        XCTAssertTrue(runs.contains { $0.style.isCode && $0.text == "a`b<br>c" })

        // Math/Python exponentiation x**2 + y**2 must NOT turn "2 + y" into bold.
        let mathRuns = MarkdownInlineRichParser.parse("计算公式 x**2 + y**2 即可")
        XCTAssertFalse(mathRuns.contains { $0.style.isBold })
        XCTAssertEqual(mathRuns.map(\.text).joined(), "计算公式 x**2 + y**2 即可")

        // CJK bold cases must remain bold.
        let cjkRuns = MarkdownInlineRichParser.parse("系统支持**100%**可用且**关键（中文）**不变")
        XCTAssertTrue(cjkRuns.contains { $0.style.isBold && $0.text == "100%" })
        XCTAssertTrue(cjkRuns.contains { $0.style.isBold && $0.text == "关键（中文）" })
    }

    func testBoundedLRUCacheEnforcesEntryAndByteLimitsWithMRUPromotion() {
        let cache = BoundedLRUCache<String, String>(
            maxEntries: 3,
            maxBytes: 100,
            registerForMemoryPressure: false
        )
        cache.set("v1", for: "k1", cost: 30)
        cache.set("v2", for: "k2", cost: 30)
        cache.set("v3", for: "k3", cost: 30)
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.totalBytes, 90)

        // Touch k1 so k2 becomes the oldest LRU entry.
        XCTAssertEqual(cache.get("k1"), "v1")
        cache.set("v4", for: "k4", cost: 30)
        XCTAssertNil(cache.get("k2"))
        XCTAssertEqual(cache.get("k1"), "v1")
        XCTAssertEqual(cache.get("k3"), "v3")
        XCTAssertEqual(cache.get("k4"), "v4")
        XCTAssertLessThanOrEqual(cache.totalBytes, 100)

        // Byte-limit eviction.
        cache.set("big", for: "k5", cost: 75)
        XCTAssertLessThanOrEqual(cache.totalBytes, 100)
        XCTAssertEqual(cache.get("k5"), "big")

        // Memory pressure trim.
        cache.trim(toByteFraction: 0)
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalBytes, 0)
    }

    @MainActor
    func testStreamingMarkdownCursorAndIncrementalCodeHighlighterMatchFullParse() {
        let codeLines = (0..<150).map { i in
            if i == 0 { return "struct Bench {" }
            if i == 149 { return "}" }
            return "    let value\(i): Int = \(i) // line \(i)"
        }
        let codeBody = codeLines.joined(separator: "\n")
        let fullDoc = """
        # Streaming Test

        First paragraph with **bold** and `code`.

        - bullet one
        - bullet two

        ```swift
        \(codeBody)
        ```

        Final summary paragraph after code.
        """

        let cursor = MarkdownStreamingParserCursor()
        var index = fullDoc.startIndex
        while index < fullDoc.endIndex {
            let next = fullDoc.index(index, offsetBy: 23, limitedBy: fullDoc.endIndex) ?? fullDoc.endIndex
            _ = cursor.update(with: String(fullDoc[..<next]))
            index = next
        }
        let streamedBlocks = cursor.finalizeIfMatching(fullDoc) ?? (cursor.committedBlocks + cursor.tailBlocks)
        let fullBlocks = MarkdownDocumentParser.parse(fullDoc)
        XCTAssertEqual(streamedBlocks, fullBlocks)

        // Incremental syntax highlight over 150 lines must match full highlightTracking.
        let spec = LanguageSpec.detect(fenceTag: "swift")
        let incremental = MarkdownIncrementalCodeHighlighter()
        for prefixLen in stride(from: 10, through: codeLines.count, by: 7) {
            _ = incremental.updateSpans(lines: Array(codeLines.prefix(prefixLen)), normalizedLang: "swift", spec: spec)
        }
        let finalInc = incremental.updateSpans(lines: codeLines, normalizedLang: "swift", spec: spec)
        let fullSpans = Highlighter.highlight(codeLines, language: spec)
        XCTAssertEqual(finalInc.spans, fullSpans)
    }

    func testMermaidDuplicateSubgraphCyclesPieInfinityAndConcurrentPrewarm() async {
        // Duplicate nested subgraph names must not cause infinite recursion.
        let dupSubgraph = """
        flowchart TD
          subgraph A[Outer]
            subgraph A[Inner]
              n1[Start] --> n2[End]
            end
          end
        """
        XCTAssertNotNil(MermaidDiagramParser.parse(dupSubgraph))
        MermaidDiagramParser.prewarm(source: dupSubgraph, availableWidth: 640)

        // Duplicate nested composite state with scoped [*] must not cycle and isolates inner [*].
        let dupState = """
        stateDiagram-v2
          [*] --> Outer
          state Outer {
            [*] --> Inner
            state Outer {
              [*] --> Leaf
              Leaf --> [*]
            }
          }
          Outer --> [*]
        """
        XCTAssertNotNil(MermaidDiagramParser.parse(dupState))
        MermaidDiagramParser.prewarm(source: dupState, availableWidth: 640)

        // Deep 500-node chain must lay out iteratively without stack overflow.
        let chainEdges = (0..<499).map { "N\($0) --> N\($0 + 1)" }.joined(separator: "\n")
        let chainSource = "flowchart TD\n" + chainEdges
        MermaidDiagramParser.prewarm(source: chainSource, availableWidth: 800)

        // Pie chart with inf/nan values filters invalid slices cleanly; overflowing totals are rejected cleanly without NaN.
        let pieSource = """
        pie title Stability
          "BadInf" : inf
          "BadNaN" : nan
          "Valid" : 42
        """
        if case let .pie(pie)? = MermaidDiagramParser.parse(pieSource) {
            XCTAssertEqual(pie.slices.count, 1)
            XCTAssertTrue(pie.slices.allSatisfy { $0.value.isFinite && $0.value > 0 })
            let total = pie.slices.reduce(0.0) { $0 + $1.value }
            XCTAssertEqual(total, 42.0)
        } else {
            XCTFail("Expected valid pie diagram after filtering inf/nan slices")
        }
        let overflowPieSource = """
        pie title Overflow
          "HugeA" : 1e308
          "HugeB" : 1e308
        """
        XCTAssertNil(MermaidDiagramParser.parse(overflowPieSource))

        // Concurrent off-main-thread prewarming using pure CoreText must succeed without race/crash.
        let samples = [dupSubgraph, dupState, "sequenceDiagram\n  Alice->>Bob: Hello\n  Bob-->>Alice: Hi", pieSource]
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<8 {
                let src = samples[idx % samples.count]
                group.addTask {
                    MermaidDiagramParser.prewarm(source: src, availableWidth: 520 + CGFloat(idx * 20))
                }
            }
        }
    }

    func testSyntaxScanMarkdownRespectsFenceCharAndHashTag() {
        let mdSpec = LanguageSpec.detect(fenceTag: "markdown")
        let lines = [
            "# Valid Heading",
            "#hashtag should not be heading",
            "```swift",
            "~~~",
            "let stillInsideFence = 1",
            "```",
            "after fence",
        ]
        let spans = Highlighter.highlight(lines, language: mdSpec)
        XCTAssertTrue(spans[0].contains { $0.kind == .keyword })
        XCTAssertFalse(spans[1].contains { $0.kind == .keyword })
        // Line 3 (`~~~`) and line 4 (`let stillInsideFence = 1`) must remain inside the backtick fence (`.string`).
        XCTAssertTrue(spans[3].contains { $0.kind == .string })
        XCTAssertTrue(spans[4].contains { $0.kind == .string })
    }

    @MainActor
    func testSelectionSurrogatePairSafetyAndPreviewLineRangeMemoCollisionResistance() {
        let emojiText = "A😀B🚀C" as NSString
        // Splitting right through the high/low surrogate boundary of 😀 (UTF-16 indices 1..2) must produce valid Unicode.
        let prefix = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: emojiText, range: NSRange(location: 0, length: 2))
        let suffix = AlmaMarkdownSelectionCoordinator.safeUTF16Substring(in: emojiText, range: NSRange(location: 2, length: 4))
        XCTAssertFalse(prefix.utf16.contains { (0xD800...0xDFFF).contains($0) && prefix.unicodeScalars.isEmpty })
        XCTAssertEqual(String(prefix), prefix)
        XCTAssertEqual(String(suffix), suffix)

        // MarkdownPreviewLineRangeMemoBox must not collide when two same-length docs share prefix/suffix.
        let memo = MarkdownPreviewLineRangeMemoBox()
        let sharedHead = String(repeating: "head\n", count: 40)
        let sharedTail = String(repeating: "tail\n", count: 40)
        let doc1 = sharedHead + "TARGET_TOKEN\n" + String(repeating: "x\n", count: 10) + sharedTail
        let doc2 = sharedHead + String(repeating: "x\n", count: 10) + "TARGET_TOKEN\n" + sharedTail
        XCTAssertEqual(doc1.utf8.count, doc2.utf8.count)
        let r1 = memo.resolve(selectedText: "TARGET_TOKEN", in: doc1)
        let r2 = memo.resolve(selectedText: "TARGET_TOKEN", in: doc2)
        XCTAssertNotEqual(r1, r2)
    }

    @MainActor
    func testFastHTMLBreakBypassAndScrollableTableWidthsAndFirstBaselineCache() {
        let angleBracketText = "Check <Sid> and Map<String, Int> with A <-> B transitions"
        XCTAssertEqual(MarkdownDocumentParser.normalizeInlineHTMLBreaks(in: angleBracketText), angleBracketText)

        let scrollableCols = MarkdownTableColumnLayout.resolveScrollableColumnWidths(
            headers: ["Col1", "Col2", "Col3", "Col4"],
            rows: [["short", "a much longer description column value", "123", "status"]],
            minTotalWidth: 640,
            fontSize: 13
        )
        XCTAssertEqual(scrollableCols.count, 4)
        XCTAssertGreaterThanOrEqual(scrollableCols.reduce(0, +), 640)

        let b1 = MarkdownAttributedMeasurer.firstBaseline(
            linkedMarkdown: "Short item",
            rawFallbackText: "Short item",
            fontSize: 13,
            weight: .regular,
            color: .difText,
            colorScheme: .dark,
            maxWidth: 800,
            role: .list(depth: 1, isTask: false)
        )
        let b2 = MarkdownAttributedMeasurer.firstBaseline(
            linkedMarkdown: String(repeating: "Long paragraph item text ", count: 60),
            rawFallbackText: String(repeating: "Long paragraph item text ", count: 60),
            fontSize: 13,
            weight: .regular,
            color: .difText,
            colorScheme: .dark,
            maxWidth: 420,
            role: .list(depth: 1, isTask: false)
        )
        XCTAssertEqual(b1, b2, accuracy: 0.01)
    }

    @MainActor
    func testUnifiedMultiBlockSelectionColorMatchesAcrossFirstAndNonFirstResponder() throws {
        let md = "# Heading One\n\nParagraph two with enough text.\n\nParagraph three with more text."
        let view = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false,
            enableMultiBlockSelection: true,
            onAskSelection: { _ in }
        )
        .environment(\.almaMarkdownMaxWidth, 460)
        .frame(width: 460)
        .padding(20)
        .background(Color(nsColor: NSColor(srgbRed: 0.19, green: 0.20, blue: 0.22, alpha: 1)))

        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 520, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        defer { win.close() }

        func collect(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collect(sub) }
            return out
        }

        let tvs = collect(host).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        XCTAssertEqual(tvs.count, 3)
        guard tvs.count == 3 else { return }

        tvs[0].selectAll(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        XCTAssertTrue(win.firstResponder === tvs[0])
        XCTAssertTrue(tvs[0].isUsingUnifiedSelectionAppearance)
        XCTAssertTrue(tvs[1].isUsingUnifiedSelectionAppearance)
        XCTAssertTrue(tvs[2].isUsingUnifiedSelectionAppearance)
        XCTAssertTrue(tvs[1].markdownLayoutManager.isUsingUnifiedSelectionAppearance)
        XCTAssertTrue(tvs[2].markdownLayoutManager.isUsingUnifiedSelectionAppearance)

        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let scale = CGFloat(rep.pixelsHigh) / max(1, host.bounds.height)

        func dominantColor(inWinRect winRect: NSRect) -> String? {
            let minX = max(0, Int(winRect.minX * scale))
            let maxX = min(rep.pixelsWide - 1, Int(winRect.maxX * scale))
            let topY = max(0, Int((host.bounds.height - winRect.maxY) * scale))
            let botY = min(rep.pixelsHigh - 1, Int((host.bounds.height - winRect.minY) * scale))
            guard minX <= maxX, topY <= botY else { return nil }
            var counts: [String: Int] = [:]
            for y in topY...botY {
                for x in minX...maxX {
                    if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        let key = String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
                        counts[key, default: 0] += 1
                    }
                }
            }
            return counts.max(by: { $0.value < $1.value })?.key
        }

        func dominantSelectionBackground(for tv: AlmaSelectableMarkdownText.SelectableTextView) -> String? {
            let selRect = tv.boundingRectForSelectedRange(tv.selectedRange())
            return dominantColor(inWinRect: tv.convert(selRect, to: nil))
        }

        let baseBg = try XCTUnwrap(dominantColor(inWinRect: NSRect(x: 4, y: 4, width: 12, height: 12)))
        let c0 = try XCTUnwrap(dominantSelectionBackground(for: tvs[0]))
        let c1 = try XCTUnwrap(dominantSelectionBackground(for: tvs[1]))
        let c2 = try XCTUnwrap(dominantSelectionBackground(for: tvs[2]))
        XCTAssertEqual(c0, c1)
        XCTAssertEqual(c1, c2)
        XCTAssertNotEqual(c1, baseBg)
    }

    @MainActor
    func testClickThenScrollThenShiftClickSelectsAcrossLazyRows() throws {
        var md = ""
        for i in 1...120 {
            md += "Row \(i): alpha beta gamma delta epsilon zeta.\n\n"
        }
        let view = ScrollView {
            AlmaMarkdownView(
                markdown: md,
                isStreaming: false,
                useLazyLayout: true,
                showsBuiltInSelectionPill: false,
                enableMultiBlockSelection: true,
                onExternalSelectionChanged: { _ in }
            )
            .environment(\.almaMarkdownMaxWidth, 460)
            .frame(width: 460)
            .padding(20)
        }
        .frame(width: 500, height: 360)

        let win = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 520, height: 380),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        defer { win.close() }

        func collect(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collect(sub) }
            return out
        }
        func makeEvent(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
        }

        let initial = collect(host).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        let tv1 = try XCTUnwrap(initial.first)
        let coord = try XCTUnwrap(tv1.selectionCoordinator)
        XCTAssertEqual(tv1.documentRowIndex, 0)

        let anchorBoundary = try XCTUnwrap(tv1.characterBoundaryAnchor(7, trailing: false, in: tv1))
        let clickPt = tv1.convert(anchorBoundary.point, to: nil)
        let up1 = try makeEvent(.leftMouseUp, clickPt)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            NSApp.postEvent(up1, atStart: false)
        }
        tv1.mouseDown(with: try makeEvent(.leftMouseDown, clickPt))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertEqual(coord.selectedText, "")
        XCTAssertTrue(coord.hasShiftAnchor)

        let scrollView = try XCTUnwrap(tv1.enclosingScrollView)
        let docView = try XCTUnwrap(scrollView.documentView)
        let clip = scrollView.contentView
        let docH = docView.bounds.height
        let bottomY = clip.isFlipped ? max(0, docH - clip.bounds.height - 80) : 80
        clip.scroll(to: NSPoint(x: 0, y: bottomY))
        scrollView.reflectScrolledClipView(clip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        // Confirm intermediate lazy rows remain unmounted before Shift+clicking.
        let mounted = collect(host).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
        let mountedRows = Set(mounted.compactMap(\.documentRowIndex))
        XCTAssertTrue(mountedRows.isDisjoint(with: 20..<95))
        let targetTV = try XCTUnwrap(mounted.last)
        let targetRow = targetTV.documentRowIndex ?? -1
        XCTAssertGreaterThan(targetRow, 95)

        let targetBoundary = try XCTUnwrap(targetTV.characterBoundaryAnchor(12, trailing: false, in: targetTV))
        let shiftPt = targetTV.convert(targetBoundary.point, to: nil)
        let up2 = try makeEvent(.leftMouseUp, shiftPt, .shift)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            NSApp.postEvent(up2, atStart: false)
        }
        targetTV.mouseDown(with: try makeEvent(.leftMouseDown, shiftPt, .shift))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let parts = coord.selectedText.components(separatedBy: "\n\n")
        XCTAssertEqual(parts.count, targetRow + 1)
        XCTAssertTrue(coord.hasMultiBlockSelection)
        XCTAssertTrue(parts.first?.contains("alpha beta") == true)
        XCTAssertTrue(parts.last?.hasPrefix("Row \(targetRow + 1):") == true)
    }

    @MainActor
    func testMermaidFlowchartAndSequenceTextSelectionAndCopy() throws {
        func findOverlays(_ v: NSView) -> [MermaidTextSelectionNSView] {
            var out: [MermaidTextSelectionNSView] = []
            if let m = v as? MermaidTextSelectionNSView { out.append(m) }
            for s in v.subviews { out += findOverlays(s) }
            return out
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Flowchart
        let flowDiag = try XCTUnwrap(MermaidDiagramParser.parse(
            "flowchart TD\nA[\"Alpha Node\"] -->|edge label| B[\"Beta Node\"]"
        ))
        let flowWin = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 380, height: 280),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let flowHost = NSHostingView(rootView: MermaidDiagramView(diagram: flowDiag).frame(width: 360, height: 260))
        flowWin.contentView = flowHost
        flowWin.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        defer { flowWin.close() }

        let flowOverlay = try XCTUnwrap(findOverlays(flowHost).first)
        XCTAssertGreaterThanOrEqual(flowOverlay.selectableLabels.count, 3)
        flowOverlay.selectAll(nil)
        XCTAssertTrue(flowOverlay.copySelectedText(to: pb))
        let flowCopied = pb.string(forType: .string) ?? ""
        XCTAssertTrue(flowCopied.contains("Alpha Node"))
        XCTAssertTrue(flowCopied.contains("edge label"))
        XCTAssertTrue(flowCopied.contains("Beta Node"))

        // 2. Sequence diagram
        let seqDiag = try XCTUnwrap(MermaidDiagramParser.parse(
            "sequenceDiagram\ntitle Auth Flow\nClient->>Server: 🚀 Send Token\nServer-->>Client: OK 200"
        ))
        let seqWin = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 420, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let seqHost = NSHostingView(rootView: MermaidDiagramView(diagram: seqDiag, zoomScale: 0.8).frame(width: 400, height: 300))
        seqWin.contentView = seqHost
        seqWin.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        defer { seqWin.close() }

        let seqOverlay = try XCTUnwrap(findOverlays(seqHost).first)
        seqOverlay.selectAll(nil)
        XCTAssertTrue(seqOverlay.copySelectedText(to: pb))
        let seqCopied = pb.string(forType: .string) ?? ""
        XCTAssertTrue(seqCopied.contains("Auth Flow"))
        XCTAssertTrue(seqCopied.contains("🚀 Send Token"))
        XCTAssertTrue(seqCopied.contains("OK 200"))
    }

    @MainActor
    func testCrossWindowExternalSelectionRejectedByCoordinator() {
        let coord = AlmaMarkdownSelectionCoordinator()
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let foreignView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let win1 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let win2 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        win1.contentView = hostView
        win2.contentView = foreignView
        defer { win1.close(); win2.close() }

        coord.documentHostView = hostView
        coord.updateExternalCustomSelection(text: "Foreign sheet text", localRect: CGRect(x: 0, y: 0, width: 40, height: 20), from: foreignView) {}
        XCTAssertEqual(coord.selectedText, "")
        XCTAssertNil(coord.activeExternalCustomAnchorView)
    }

    @MainActor
    func testTableCanvasAcceptsFirstResponderAndCrossBlockCopy() throws {
        let md = "Before.\n\n| ColA | ColB |\n| --- | --- |\n| V1 | V2 |\n\nAfter."
        let view = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false,
            enableMultiBlockSelection: true,
            onAskSelection: { _ in }
        )
        .environment(\.almaMarkdownMaxWidth, 440)
        .frame(width: 440)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        defer { win.close() }

        func collectTVs(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collectTVs(sub) }
            return out
        }
        let tvs = collectTVs(host)
        XCTAssertEqual(tvs.count, 2)
        tvs[0].selectAll(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let coord = try XCTUnwrap(tvs[0].selectionCoordinator)
        XCTAssertTrue(coord.selectedText.contains("V1\tV2"))
    }

    @MainActor
    func testTablePartialCellSelectionSurvivesViewUpdate() throws {
        let md = "| ColA | ColB |\n| --- | --- |\n| Alpha Beta | Gamma |"
        let view = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false,
            enableMultiBlockSelection: true,
            onAskSelection: { _ in }
        )
        .environment(\.almaMarkdownMaxWidth, 440)
        .frame(width: 440)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 480, height: 260), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        defer { win.close() }

        func findTable(_ v: NSView) -> NSView? {
            if String(describing: type(of: v)).contains("TableCanvasNSView") { return v }
            for s in v.subviews { if let found = findTable(s) { return found } }
            return nil
        }
        func collectTVs(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collectTVs(sub) }
            return out
        }

        let tableView = try XCTUnwrap(findTable(host))
        let tvsBefore = collectTVs(tableView)
        XCTAssertTrue(tvsBefore.isEmpty)

        // Click inside "Alpha Beta" cell to mount activeCellTextView, then select only "Alpha".
        let ptInWin = tableView.convert(NSPoint(x: 32, y: tableView.bounds.height - 16), to: nil)
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: ptInWin,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { NSApp.postEvent(up, atStart: false) }
        tableView.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: ptInWin,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        let cellTV = try XCTUnwrap(collectTVs(tableView).first)
        XCTAssertEqual(cellTV.string, "Alpha Beta")
        cellTV.setSelectedRange(NSRange(location: 0, length: 5))
        cellTV.publishSelectionIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let coord = try XCTUnwrap(cellTV.selectionCoordinator)
        XCTAssertEqual(coord.selectedText, "Alpha")

        // Trigger SwiftUI view update (`syncSelectionToTableView`) and verify cell editor stays alive.
        host.rootView = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false,
            enableMultiBlockSelection: true,
            onAskSelection: { _ in }
        )
        .environment(\.almaMarkdownMaxWidth, 440)
        .frame(width: 440)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        XCTAssertTrue(cellTV.window === win)
        XCTAssertEqual(cellTV.selectedRange(), NSRange(location: 0, length: 5))
        XCTAssertEqual(coord.selectedText, "Alpha")
    }

    @MainActor
    func testCustomBackingLayerConfigurationInvalidationAndOversizedFallback() throws {
        _ = NSApplication.shared
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        root.wantsLayer = true
        win.contentView = root
        let expectedScale = win.backingScaleFactor

        // 1. TableCanvasNSView normal size -> plain RGBA8 CALayer + invalidation forwarding
        let tableView = MarkdownNativeTableRepresentable.TableCanvasNSView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        tableView.wantsLayer = true
        root.addSubview(tableView)
        let tableLayer = try XCTUnwrap(tableView.layer)
        XCTAssertTrue(tableView.hasPlainBackingLayer)
        XCTAssertTrue(tableView.prefersPlainBackingLayer)
        XCTAssertTrue(type(of: tableLayer) == CALayer.self)
        XCTAssertEqual(tableLayer.contentsFormat, .RGBA8Uint)
        XCTAssertFalse(tableLayer.isOpaque)
        XCTAssertTrue(tableLayer.needsDisplayOnBoundsChange)
        XCTAssertEqual(tableLayer.contentsScale, expectedScale)
        tableLayer.displayIfNeeded()
        XCTAssertFalse(tableLayer.needsDisplay())
        tableView.needsDisplay = true
        XCTAssertTrue(tableLayer.needsDisplay())
        tableLayer.displayIfNeeded()
        tableView.setNeedsDisplay(NSRect(x: 4, y: 4, width: 40, height: 20))
        XCTAssertTrue(tableLayer.needsDisplay())

        // Crossing size threshold while mounted must keep forwarding repaints to the still-mounted plain CALayer
        tableLayer.displayIfNeeded()
        XCTAssertFalse(tableLayer.needsDisplay())
        tableView.updateBackingLayerPreference(for: CGSize(width: 1200, height: 3000))
        XCTAssertFalse(tableView.prefersPlainBackingLayer)
        XCTAssertTrue(tableView.hasPlainBackingLayer)
        tableView.setNeedsDisplay(NSRect(x: 2, y: 2, width: 30, height: 16))
        XCTAssertTrue(tableLayer.needsDisplay())

        // Oversized table falls back to AppKit tiled backing layer
        let hugeTable = MarkdownNativeTableRepresentable.TableCanvasNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 3000))
        hugeTable.wantsLayer = true
        let hugeTableLayer = try XCTUnwrap(hugeTable.layer)
        XCTAssertFalse(hugeTable.hasPlainBackingLayer)
        XCTAssertFalse(type(of: hugeTableLayer) == CALayer.self)

        // 2. MermaidTextSelectionNSView normal size -> plain RGBA8 CALayer + invalidation forwarding
        let mermaidView = MermaidTextSelectionNSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        mermaidView.wantsLayer = true
        root.addSubview(mermaidView)
        let mermaidLayer = try XCTUnwrap(mermaidView.layer)
        XCTAssertTrue(mermaidView.hasPlainBackingLayer)
        XCTAssertTrue(mermaidView.prefersPlainBackingLayer)
        XCTAssertTrue(type(of: mermaidLayer) == CALayer.self)
        XCTAssertEqual(mermaidLayer.contentsFormat, .RGBA8Uint)
        XCTAssertFalse(mermaidLayer.isOpaque)
        XCTAssertTrue(mermaidLayer.needsDisplayOnBoundsChange)
        XCTAssertEqual(mermaidLayer.contentsScale, expectedScale)
        mermaidLayer.displayIfNeeded()
        mermaidView.needsDisplay = true
        XCTAssertTrue(mermaidLayer.needsDisplay())

        // Crossing zoom threshold while mounted must keep forwarding repaints to the mounted plain CALayer
        mermaidLayer.displayIfNeeded()
        XCTAssertFalse(mermaidLayer.needsDisplay())
        mermaidView.updateBackingLayerPreference(for: CGSize(width: 3000, height: 2200))
        XCTAssertFalse(mermaidView.prefersPlainBackingLayer)
        XCTAssertTrue(mermaidView.hasPlainBackingLayer)
        mermaidView.setNeedsDisplay(NSRect(x: 4, y: 4, width: 24, height: 24))
        XCTAssertTrue(mermaidLayer.needsDisplay())

        // Oversized zoomed Mermaid overlay falls back to tiled backing layer
        let hugeMermaid = MermaidTextSelectionNSView(frame: .zero)
        hugeMermaid.updateBackingLayerPreference(for: CGSize(width: 3000, height: 2200))
        hugeMermaid.wantsLayer = true
        let hugeMermaidLayer = try XCTUnwrap(hugeMermaid.layer)
        XCTAssertFalse(hugeMermaid.hasPlainBackingLayer)
        XCTAssertFalse(type(of: hugeMermaidLayer) == CALayer.self)

        // 3. SelectableTextView stays on native AppKit NSTextView backing layer for optimal layer coalescing
        let tv = AlmaSelectableMarkdownText.Pool.acquireInline()
        tv.frame = NSRect(x: 0, y: 200, width: 320, height: 60)
        tv.textStorage?.setAttributedString(NSAttributedString(
            string: "Hello Retina Markdown",
            attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        ))
        tv.wantsLayer = true
        root.addSubview(tv)
        let tvLayer = try XCTUnwrap(tv.layer)
        XCTAssertFalse(type(of: tvLayer) == CALayer.self)
    }

    @MainActor
    func testStaticViewPoolsRecycleCleanupAndLifecycleEviction() throws {
        _ = NSApplication.shared
        AlmaSelectableMarkdownText.Pool.clear()
        MarkdownNativeTableRepresentable.Pool.clear()

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        root.wantsLayer = true
        win.contentView = root

        // Recycle short inline text view (<= 4096 chars) and verify textStorage + layer.contents are cleared
        let inlineTV = AlmaSelectableMarkdownText.Pool.acquireInline()
        inlineTV.frame = NSRect(x: 0, y: 0, width: 280, height: 48)
        inlineTV.wantsLayer = true
        root.addSubview(inlineTV)
        inlineTV.textStorage?.setAttributedString(NSAttributedString(string: "Short text under 4096 chars"))
        inlineTV.layer?.displayIfNeeded()
        XCTAssertNotNil(inlineTV.layer?.contents)
        inlineTV.removeFromSuperview()
        AlmaSelectableMarkdownText.Pool.releaseInline(inlineTV)
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.inlineCount, 1)
        XCTAssertEqual(inlineTV.textStorage?.length ?? -1, 0)
        XCTAssertNil(inlineTV.layer?.contents)

        let prestyledTV = AlmaSelectableMarkdownText.Pool.acquirePrestyled()
        prestyledTV.frame = NSRect(x: 0, y: 60, width: 280, height: 48)
        prestyledTV.wantsLayer = true
        root.addSubview(prestyledTV)
        prestyledTV.textStorage?.setAttributedString(NSAttributedString(string: "let x = 1"))
        prestyledTV.layer?.displayIfNeeded()
        XCTAssertNotNil(prestyledTV.layer?.contents)
        prestyledTV.removeFromSuperview()
        AlmaSelectableMarkdownText.Pool.releasePrestyled(prestyledTV)
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.prestyledCount, 1)
        XCTAssertEqual(prestyledTV.textStorage?.length ?? -1, 0)
        XCTAssertNil(prestyledTV.layer?.contents)

        let tableView = MarkdownNativeTableRepresentable.Pool.acquire()
        tableView.frame = NSRect(x: 0, y: 120, width: 320, height: 100)
        tableView.wantsLayer = true
        root.addSubview(tableView)
        tableView.needsDisplay = true
        tableView.layer?.displayIfNeeded()
        XCTAssertNotNil(tableView.layer?.contents)
        tableView.removeFromSuperview()
        MarkdownNativeTableRepresentable.Pool.release(tableView)
        XCTAssertEqual(MarkdownNativeTableRepresentable.Pool.count, 1)
        XCTAssertNil(tableView.layer?.contents)

        // Resign active (switching to another window) preserves warm view pools so returning stays instant
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.inlineCount, 1)
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.prestyledCount, 1)
        XCTAssertEqual(MarkdownNativeTableRepresentable.Pool.count, 1)

        // Explicit app hide drains both pools
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.inlineCount, 0)
        XCTAssertEqual(AlmaSelectableMarkdownText.Pool.prestyledCount, 0)
        XCTAssertEqual(MarkdownNativeTableRepresentable.Pool.count, 0)

        // Re-populate and verify RenderCacheRegistry warning/critical memory pressure drains both pools
        for fraction in [0.25, 0.0] {
            AlmaSelectableMarkdownText.Pool.releaseInline(AlmaSelectableMarkdownText.Pool.acquireInline())
            AlmaSelectableMarkdownText.Pool.releasePrestyled(AlmaSelectableMarkdownText.Pool.acquirePrestyled())
            MarkdownNativeTableRepresentable.Pool.release(MarkdownNativeTableRepresentable.Pool.acquire())
            RenderCacheRegistry.shared.trimAll(toFraction: fraction)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            XCTAssertEqual(AlmaSelectableMarkdownText.Pool.inlineCount, 0)
            XCTAssertEqual(AlmaSelectableMarkdownText.Pool.prestyledCount, 0)
            XCTAssertEqual(MarkdownNativeTableRepresentable.Pool.count, 0)
        }
    }

    @MainActor
    func testMarkdownPreviewHostPoolPreservesFourHotSlotsAndTrimsHiddenOnLifecycleAndPressure() {
        XCTAssertEqual(MarkdownPreviewHostPool.maxCachedDocuments, 4)

        let viewer = ViewerModel()
        let pool = MarkdownPreviewHostPool.pool(for: viewer)

        func populateFourSlots(activeKey: String?) {
            pool.removeAll()
            for i in 0..<4 {
                let key = "/tmp/hot-\(i).md"
                let entry = MarkdownPreviewHostPool.Entry(
                    documentKey: key,
                    markdown: "# Hot Doc \(i)",
                    repoRootPath: "/tmp",
                    note: nil,
                    colorScheme: .dark,
                    callbackBox: MarkdownPreviewCallbackBox(),
                    clearRelay: MarkdownPreviewSelectionClearRelay(),
                    scrollProviderBox: MarkdownPreviewScrollProviderBox(),
                    hostingView: NSHostingView(rootView: AnyView(EmptyView()))
                )
                pool.store(entry)
            }
            pool.setActiveDocumentKey(activeKey)
        }

        // Foreground active: full 4-slot hot-switching preserved
        populateFourSlots(activeKey: "/tmp/hot-3.md")
        XCTAssertEqual(pool.cachedCount, 4)

        // didResignActiveNotification preserves all 4 hot slots so returning from another window stays instant
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(pool.cachedCount, 4)

        // didHideNotification trims hidden slots while keeping active document
        populateFourSlots(activeKey: "/tmp/hot-2.md")
        XCTAssertEqual(pool.cachedCount, 4)
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(pool.cachedCount, 1)
        XCTAssertNotNil(pool.matchingEntry(documentKey: "/tmp/hot-2.md", markdown: "# Hot Doc 2", repoRootPath: "/tmp", note: nil, colorScheme: .dark))

        // Memory pressure trims hidden slots while keeping active document
        populateFourSlots(activeKey: "/tmp/hot-1.md")
        XCTAssertEqual(pool.cachedCount, 4)
        pool.handleMemoryPressure()
        XCTAssertEqual(pool.cachedCount, 1)
        XCTAssertNotNil(pool.matchingEntry(documentKey: "/tmp/hot-1.md", markdown: "# Hot Doc 1", repoRootPath: "/tmp", note: nil, colorScheme: .dark))

        // When no document is active, didHide drains all hidden slots
        populateFourSlots(activeKey: nil)
        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(pool.cachedCount, 0)
    }

    func testSubtractingRectsProducesDisjointNonOverlappingRegions() {
        let bounds = NSRect(x: 0, y: 0, width: 200, height: 100)
        let holeA = NSRect(x: 40, y: 20, width: 50, height: 16)
        let holeB = NSRect(x: 120, y: 20, width: 30, height: 16)

        let remaining = AlmaSelectableMarkdownText.SelectableTextView.subtractingRects([holeA, holeB], from: bounds)
        XCTAssertFalse(remaining.isEmpty)

        for piece in remaining {
            XCTAssertTrue(bounds.contains(piece))
            XCTAssertFalse(piece.intersects(holeA) && piece.intersection(holeA).width > 0.01 && piece.intersection(holeA).height > 0.01)
            XCTAssertFalse(piece.intersects(holeB) && piece.intersection(holeB).width > 0.01 && piece.intersection(holeB).height > 0.01)
        }

        let remainingArea = remaining.reduce(0.0) { $0 + Double($1.width * $1.height) }
        let expectedArea = Double(bounds.width * bounds.height - holeA.width * holeA.height - holeB.width * holeB.height)
        XCTAssertEqual(remainingArea, expectedArea, accuracy: 0.5)
    }

    @MainActor
    func testSelectableTextViewLinkCursorRectsExcludeIBeamAndResolveAllLinkKinds() throws {
        let md = "Open [Inline Link](https://example.com) and https://openai.com and [File Link](file:///tmp/demo.md)"
        let view = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false
        )
        .environment(\.almaMarkdownMaxWidth, 420)
        .frame(width: 420)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        defer { win.close() }

        func collectTVs(_ v: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var out: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = v as? AlmaSelectableMarkdownText.SelectableTextView { out.append(tv) }
            for sub in v.subviews { out += collectTVs(sub) }
            return out
        }

        let tv = try XCTUnwrap(collectTVs(host).first)
        let visible = tv.visibleRect.intersection(tv.bounds)
        let assignments = tv.cursorRectAssignments(in: visible)
        let handRects = assignments.filter { $0.cursor === NSCursor.pointingHand }.map(\.rect)
        let iBeamRects = assignments.filter { $0.cursor === NSCursor.iBeam }.map(\.rect)

        XCTAssertGreaterThanOrEqual(handRects.count, 3)
        XCTAssertFalse(iBeamRects.isEmpty)

        // Ensure no `.iBeam` cursor rect overlaps any `.pointingHand` link rect.
        for hand in handRects {
            for beam in iBeamRects {
                let overlap = hand.intersection(beam)
                if !overlap.isNull {
                    XCTAssertTrue(overlap.width <= 0.01 || overlap.height <= 0.01, "iBeam rect \(beam) overlaps link rect \(hand)")
                }
            }
            let mid = NSPoint(x: hand.midX, y: hand.midY)
            XCTAssertTrue(tv.resolvedLinkCursor(at: mid) === NSCursor.pointingHand)
        }

        // Plain prefix ("Open ") should not resolve as a link cursor.
        let plainPt = NSPoint(x: 4, y: handRects[0].midY)
        XCTAssertNil(tv.resolvedLinkCursor(at: plainPt))

        // Should keep dedicated link tracking area with cursorUpdate & mouseMoved active.
        XCTAssertTrue(tv.trackingAreas.contains { $0.options.contains(.cursorUpdate) && $0.options.contains(.mouseMoved) })
    }

    @MainActor
    func testTableCanvasTrackingAreaIncludesCursorUpdateAndResetsCursorRects() throws {
        let md = "| Link | Note |\n| --- | --- |\n| [Open](https://example.com) | plain |"
        let view = AlmaMarkdownView(
            markdown: md,
            isStreaming: false,
            useLazyLayout: false
        )
        .environment(\.almaMarkdownMaxWidth, 420)
        .frame(width: 420)

        let win = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 460, height: 240), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        win.contentView = host
        win.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        defer { win.close() }

        func findTable(_ v: NSView) -> NSView? {
            if String(describing: type(of: v)).contains("TableCanvasNSView") { return v }
            for s in v.subviews { if let found = findTable(s) { return found } }
            return nil
        }

        let tableView = try XCTUnwrap(findTable(host))
        tableView.resetCursorRects()
        XCTAssertTrue(tableView.trackingAreas.contains { $0.options.contains(.cursorUpdate) && $0.options.contains(.mouseMoved) })
    }

    func testCoalescedSegmentBuildChunkedSplitsLongProseAndGiantLists() {
        var md = ""
        for section in 1...20 {
            md += "## Section \(section)\n\n"
            for p in 1...3 {
                md += "Paragraph \(p) of section \(section) with enough prose text to exercise chunk boundaries cleanly.\n\n"
            }
        }
        md += "## Giant Ordered List\n\n"
        for item in 1...40 {
            md += "\(item). List entry number \(item) with sample detail.\n"
        }
        md += "\n```swift\nlet x = 42\n```\n"

        let blocks = MarkdownDocumentParser.parse(md)
        let chunks = MarkdownCoalescedSegment.buildChunked(
            from: blocks,
            maxBlocksPerChunk: 8,
            maxCharsPerChunk: 2_400,
            maxListItemsPerChunk: 12
        )

        // Must split into many bounded chunks instead of one giant prose block.
        XCTAssertGreaterThan(chunks.count, 10)
        // Verify giant 40-item ordered list was sliced into consecutive startIndex chunks (1, 13, 25, 37).
        var orderedStarts: [Int] = []
        for seg in chunks {
            if case let .prose(segBlocks, _) = seg,
               segBlocks.count == 1,
               case let .list(ordered, startIdx, items) = segBlocks[0],
               ordered {
                XCTAssertLessThanOrEqual(items.count, 12)
                orderedStarts.append(startIdx)
            }
        }
        XCTAssertEqual(orderedStarts, [1, 13, 25, 37])
        // Standalone code block remains separate at the end.
        if case .standalone(let lastBlock, _) = chunks.last {
            if case .codeBlock = lastBlock {
                // ok
            } else {
                XCTFail("Expected trailing code block to remain standalone")
            }
        } else {
            XCTFail("Expected trailing standalone segment")
        }
    }

    @MainActor
    func testVirtualMarkdownPreviewControllerRecyclesRestoresScrollAndGatesHitTest() {
        var md = ""
        for idx in 1...40 {
            md += "## Chapter \(idx)\n\n"
            md += "Body paragraph one for chapter \(idx) with [reference link](https://example.com/\(idx)) and details.\n\n"
            md += "Body paragraph two for chapter \(idx) explaining architecture and rendering behavior.\n\n"
            if idx % 5 == 0 {
                md += "```swift\nfunc step\(idx)() -> Int {\n    return \(idx) * 2\n}\n```\n\n"
            }
            if idx % 8 == 0 {
                md += "| Col A | Col B |\n| --- | --- |\n| R1-\(idx) | V1 |\n| R2-\(idx) | V2 |\n\n"
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let viewer = ViewerModel()
        let controller = AlmaVirtualMarkdownPreviewController()
        controller.viewer = viewer
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 860, height: 700)
        window.contentView = controller.scrollView

        controller.applyDocument(
            documentKey: "/tmp/huge-doc.md",
            markdown: md,
            repoRootPath: "/tmp",
            note: "Preview Note",
            colorScheme: .dark,
            typography: MarkdownTypographyStyle.current(),
            viewportSize: CGSize(width: 860, height: 700),
            onOpenURL: { _ in .handled },
            onExternalSelectionChanged: { _ in },
            onViewerAskSelection: { _, _ in },
            onViewerQuoteSelection: { _, _ in },
            makeDocumentContextMenuItems: { [NSMenuItem(title: "Reveal", action: nil, keyEquivalent: "")] }
        )

        XCTAssertGreaterThan(controller.rowCount, 30)
        XCTAssertGreaterThan(controller.mountedCellCount, 0)
        XCTAssertLessThan(controller.mountedCellCount, 28)

        // Scroll deep into the document, verify cell recycling + scroll capture/restore.
        let midY = max(200, controller.layoutModel.totalDocumentHeight * 0.55)
        controller.scrubToTopOffsetY(midY)
        XCTAssertGreaterThan(controller.pooledCellCount, 0)
        XCTAssertLessThan(controller.mountedCellCount, 28)

        let captured = controller.captureCurrentScrollState()
        XCTAssertNotNil(captured)
        XCTAssertGreaterThan(captured?.offsetY ?? 0, 100)

        // Scroll back to top, then restore captured state and verify accurate landing.
        controller.scrubToTopOffsetY(0)
        XCTAssertEqual(controller.scrollView.contentView.bounds.origin.y, 0, accuracy: 1.0)
        if let captured {
            controller.restoreScrollState(captured)
            let restored = controller.captureCurrentScrollState()
            XCTAssertEqual(restored?.anchorRowIndex, captured.anchorRowIndex)
            XCTAssertEqual(restored?.offsetY ?? -1, captured.offsetY, accuracy: 4.0)
        }

        // Active scroll gate suppresses non-click hitTest on documentView; prepareForHide clears it.
        let docView = controller.documentView!
        let probePt = NSPoint(x: 120, y: controller.scrollView.contentView.bounds.origin.y + 120)
        controller.scrollGate.beginContinuousScroll(token: "mdTest")
        XCTAssertNil(docView.hitTest(probePt))
        controller.prepareForHide()
        XCTAssertFalse(controller.scrollGate.isScrollActive)
        XCTAssertNotNil(docView.hitTest(probePt))

        // Full-document plain text resolver works even for offscreen segments.
        XCTAssertNotNil(controller.selectionCoordinator.documentPlainTextResolver?(0))
        XCTAssertNotNil(controller.selectionCoordinator.documentPlainTextResolver?(max(0, controller.selectionCoordinator.documentRowCount - 1)))

        // Auto-open with pre-recorded scroll state BEFORE window attach must reveal and mount immediately once attached to window.
        let coldKey = "/tmp/cold-auto-open.md"
        viewer.recordMarkdownPreviewScroll(
            ViewerModel.MarkdownPreviewScrollState(offsetY: 1_800, anchorRowIndex: 15, anchorRowDeltaY: -6),
            forKey: coldKey
        )
        let coldController = AlmaVirtualMarkdownPreviewController()
        coldController.viewer = viewer
        coldController.scrollView.frame = NSRect(x: 0, y: 0, width: 860, height: 700)
        // Call applyDocument while scrollView.window == nil (just like makeNSView before addSubview).
        coldController.applyDocument(
            documentKey: coldKey,
            markdown: md,
            repoRootPath: "/tmp",
            note: nil,
            colorScheme: .dark,
            typography: MarkdownTypographyStyle.current(),
            viewportSize: CGSize(width: 860, height: 700),
            onOpenURL: { _ in .handled },
            onExternalSelectionChanged: { _ in },
            onViewerAskSelection: { _, _ in },
            onViewerQuoteSelection: { _, _ in },
            makeDocumentContextMenuItems: nil
        )
        let coldWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        coldWindow.contentView = coldController.scrollView
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(coldController.documentView?.alphaValue ?? 0, 1.0, accuracy: 0.01)
        XCTAssertGreaterThan(coldController.mountedCellCount, 0)
        XCTAssertGreaterThan(coldController.scrollView.contentView.bounds.origin.y, 400)
        coldController.dismantle()
        coldWindow.close()

        controller.dismantle()
        window.close()
    }

    @MainActor
    func testTightUsedRectAvoidsContainerWidthExpansion() {
        let samples = [
            "",
            "\n",
            "func f()   \n",
            "    \n",
            "package migration\n\nfunc Migrate() error {\n    return nil\n}",
        ]
        for text in samples {
            for nonContiguous in [false, true] {
                let storage = NSTextStorage(attributedString: NSAttributedString(
                    string: text,
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)]
                ))
                let lm = NSLayoutManager()
                lm.allowsNonContiguousLayout = nonContiguous
                storage.addLayoutManager(lm)
                let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
                tc.lineFragmentPadding = 0
                tc.widthTracksTextView = false
                lm.addTextContainer(tc)
                let tv = NSTextView(frame: .zero, textContainer: tc)
                tv.isHorizontallyResizable = false
                tv.isVerticallyResizable = false

                let tight = lm.almaTightUsedRect(for: tc)
                XCTAssertLessThan(tight.width, 2_000, "Sample \(text.debugDescription) (nonContig=\(nonContiguous)) expanded to \(tight.width)")
                XCTAssertGreaterThanOrEqual(tight.width, 0)
                XCTAssertGreaterThan(tight.height, 0)
            }
        }

        // Finite width containers with short text must also report tight text width rather than container width.
        let finiteStorage = NSTextStorage(attributedString: NSAttributedString(
            string: "hello",
            attributes: [.font: NSFont.systemFont(ofSize: 13)]
        ))
        let finiteLM = NSLayoutManager()
        finiteLM.allowsNonContiguousLayout = true
        finiteStorage.addLayoutManager(finiteLM)
        let finiteTC = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        finiteTC.lineFragmentPadding = 0
        finiteTC.widthTracksTextView = false
        finiteLM.addTextContainer(finiteTC)
        let finiteTV = NSTextView(frame: .zero, textContainer: finiteTC)
        finiteTV.isHorizontallyResizable = false
        finiteTV.isVerticallyResizable = false

        let finiteTight = finiteLM.almaTightUsedRect(for: finiteTC)
        XCTAssertGreaterThan(finiteTight.width, 10)
        XCTAssertLessThan(finiteTight.width, 100)
    }

    @MainActor
    func testVirtualMarkdownPreviewCodeAndDiffBlocksStayWithinVisibleCellBounds() {
        let longLine = String(repeating: "veryLongIdentifierName_", count: 9) + "()"
        let md = """
        ### 3.3 核心搬运函数

        ```go
        package migration

        func Short(ctx context.Context) error {
            return nil
        }
        ```

        ```go
        func TrailingSpaces() {   
            
            return
        }
        ```

        ```go
        func LongLine() string {
            return "\(longLine)"
        }
        ```

        ```diff
        -oldValue := 1
        +newValue := 2
        ```
        """

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let viewer = ViewerModel()
        let controller = AlmaVirtualMarkdownPreviewController()
        controller.viewer = viewer
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 900, height: 800)
        window.contentView = controller.scrollView

        controller.applyDocument(
            documentKey: "/tmp/codeblock-visibility-test.md",
            markdown: md,
            repoRootPath: nil,
            note: nil,
            colorScheme: .dark,
            typography: MarkdownTypographyStyle.current(),
            viewportSize: CGSize(width: 900, height: 800),
            onOpenURL: { _ in .handled },
            onExternalSelectionChanged: { _ in },
            onViewerAskSelection: { _, _ in },
            onViewerQuoteSelection: { _, _ in },
            makeDocumentContextMenuItems: nil
        )
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.12))

        func collectTextViews(in root: NSView) -> [AlmaSelectableMarkdownText.SelectableTextView] {
            var result: [AlmaSelectableMarkdownText.SelectableTextView] = []
            if let tv = root as? AlmaSelectableMarkdownText.SelectableTextView {
                result.append(tv)
            }
            for sub in root.subviews {
                result.append(contentsOf: collectTextViews(in: sub))
            }
            return result
        }

        let docView = controller.documentView!
        let cellHosts = docView.subviews.compactMap { $0 as? AlmaVirtualMarkdownCellHostView }
        XCTAssertGreaterThanOrEqual(cellHosts.count, 5)

        var inspectedCodeTextViews = 0
        for cell in cellHosts {
            for tv in collectTextViews(in: cell) where tv.lastAppliedPrestyledKey != nil {
                inspectedCodeTextViews += 1
                XCTAssertLessThan(tv.bounds.width, 5_000, "Prestyled text view width exploded: \(tv.bounds.width)")
                XCTAssertGreaterThan(tv.bounds.height, 20)
                let rectInCell = tv.convert(tv.bounds, to: cell)
                XCTAssertGreaterThanOrEqual(rectInCell.minX, -0.5, "Code text view shifted off-screen left: \(rectInCell)")
                let visibleIntersection = rectInCell.intersection(cell.bounds)
                XCTAssertFalse(visibleIntersection.isNull)
                XCTAssertGreaterThan(visibleIntersection.width, 100)
            }
        }
        XCTAssertEqual(inspectedCodeTextViews, 4)

        // Verify direct in-place measurement on a pooled prestyled view never reports 10,000,000pt width.
        let pooledTV = AlmaSelectableMarkdownText.Pool.acquirePrestyled()
        let key = MarkdownCodeNSAttributedCache.makeKey(
            kind: 0,
            code: "package main\n\nfunc main() {}",
            lang: "go",
            isDark: true,
            fontSize: 13.5,
            typography: MarkdownTypographyStyle.current()
        )
        pooledTV.textStorage?.setAttributedString(NSAttributedString(
            string: "package main\n\nfunc main() {}",
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)]
        ))
        pooledTV.lastAppliedPrestyledKey = key
        let measured = MarkdownPrestyledSizeCache.shared.measureInPlaceOnView(
            nsView: pooledTV,
            for: key,
            cacheResult: false
        )
        XCTAssertGreaterThan(measured.width, 40)
        XCTAssertLessThan(measured.width, 400)
        AlmaSelectableMarkdownText.Pool.releasePrestyled(pooledTV)

        controller.dismantle()
        window.close()
    }

    @MainActor
    func testVirtualMarkdownPreviewIdlePrewarmMermaidBucketAndFastWrappers() {
        // 1. Fast CoreText wrapText handles CJK, long ASCII identifiers, punctuation, and empty lines cleanly.
        let font = NSFont.systemFont(ofSize: 12) as CTFont
        let wrapped = MermaidGraphLayoutEngine.wrapText(
            "核心链路：Client -> Gateway -> AuthService 校验通过后写入 PostgreSQL + Redis 缓存，并推送异步审计事件。\n\nshort",
            font: font,
            maxWidth: 160
        )
        XCTAssertGreaterThanOrEqual(wrapped.count, 4)
        XCTAssertTrue(wrapped.contains(""))
        XCTAssertEqual(wrapped.last, "short")

        // 2. Coalesced prose cache key normalizes asyncLinkRevision so recycled cells hit the global cache.
        let blocks = MarkdownDocumentParser.parse("段落检查 `Store.swift` 链接缓存归一化。")
        let typo = MarkdownTypographyStyle.current()
        let rev1Key = MarkdownCoalescedProseCache.makeKey(
            blocks: blocks,
            repoRootPath: nil,
            fontSize: typo.baseFontSize,
            typography: typo,
            colorScheme: .dark,
            asyncLinkRevision: 1
        )
        let rev0Key = MarkdownCoalescedProseCache.makeKey(
            blocks: blocks,
            repoRootPath: nil,
            fontSize: typo.baseFontSize,
            typography: typo,
            colorScheme: .dark,
            asyncLinkRevision: 0
        )
        let res = MarkdownCoalescedProseCache.shared.attributedString(
            for: blocks,
            key: rev1Key,
            fontSize: typo.baseFontSize,
            preferCachedLinks: false,
            allowCache: true
        )
        _ = MarkdownCoalescedProseCache.shared.measure(res.attributedString, key: rev1Key, maxWidth: 680, allowCache: true)
        XCTAssertNotNil(MarkdownCoalescedProseCache.shared.cachedSize(key: rev0Key, maxWidth: 680))

        // 3. Single-buffer code & diff attributed builders produce exact strings with syntax attributes.
        let sampleCode = "func greet(name: String) -> String {\n    return \"hi \\(name)\"\n}"
        let (codeAttr, codeKey) = MarkdownCodeNSAttributedCache.buildCodeAttributedString(
            code: sampleCode,
            lang: "swift",
            normalizedLang: "swift",
            isDark: true,
            fontSize: 13.5,
            typography: typo
        )
        XCTAssertEqual(codeAttr.string, sampleCode)
        XCTAssertNotNil(MarkdownCodeNSAttributedCache.shared.get(codeKey))

        let sampleDiff = "-let old = 1\n+let new = 2\n let keep = 3"
        let (diffAttr, diffKey) = MarkdownCodeNSAttributedCache.buildDiffAttributedString(
            code: sampleDiff,
            isDark: true,
            fontSize: 13.5,
            typography: typo
        )
        XCTAssertEqual(diffAttr.string, sampleDiff)
        XCTAssertNotNil(MarkdownCodeNSAttributedCache.shared.get(diffKey))

        // 4. Virtual Markdown preview routes Mermaid to dedicated `.mermaid` bucket, warms pools/Tier-2 caches,
        // and commits below-viewport prose heights during idle prewarm slices.
        var md = ""
        for idx in 1...24 {
            md += "## 章节 \(idx)\n\n"
            md += "这是第 \(idx) 章的中文架构说明文本，用来验证虚拟文档预览的估算高度、空闲分片预热与视口外预测量。\n\n"
            if idx == 12 {
                md += "```mermaid\nflowchart LR\n    A[请求入口] --> B[路由分发] --> C[业务处理]\n```\n\n"
            }
            if idx == 16 {
                let longCode = (1...45).map { "func line\($0)() -> Int { return \($0) }" }.joined(separator: "\n")
                md += "```swift\n\(longCode)\n```\n\n"
            }
            if idx == 20 {
                md += "| 模块 | 职责 | 耗时 |\n| --- | --- | --- |\n| Parser | AST 解析 | 1ms |\n| Layout | 文本排版 | 2ms |\n\n"
            }
        }

        let parsed = MarkdownDocumentParser.parse(md)
        let segs = MarkdownCoalescedSegment.buildChunked(from: parsed)
        let descriptors = AlmaVirtualMarkdownPreviewController.buildRowDescriptors(
            note: nil,
            segments: segs,
            blockSpacing: typo.blockSpacing,
            repoRootPath: nil,
            typography: typo,
            contentWidth: 760
        )
        XCTAssertTrue(descriptors.contains { $0.layoutInput.bucket == .mermaid })
        // 45-line code block estimate must NOT be artificially capped at 560pt.
        if let codeDesc = descriptors.first(where: { $0.layoutInput.bucket == .activity }) {
            XCTAssertGreaterThan(codeDesc.layoutInput.estimatedHeight, 750)
        } else {
            XCTFail("Expected code block descriptor in .activity bucket")
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let viewer = ViewerModel()
        let controller = AlmaVirtualMarkdownPreviewController()
        controller.viewer = viewer
        controller.scrollView.frame = NSRect(x: 0, y: 0, width: 860, height: 640)
        window.contentView = controller.scrollView
        controller.applyDocument(
            documentKey: "/tmp/idle-prewarm-test.md",
            markdown: md,
            repoRootPath: nil,
            note: nil,
            colorScheme: .dark,
            typography: typo,
            viewportSize: CGSize(width: 860, height: 640),
            onOpenURL: { _ in .handled },
            onExternalSelectionChanged: { _ in },
            onViewerAskSelection: { _, _ in },
            onViewerQuoteSelection: { _, _ in },
            makeDocumentContextMenuItems: nil
        )

        let initialMeasuredCount = controller.layoutModel.isMeasured.filter { $0 }.count
        var steps = 0
        while steps < 60 {
            let hasMore = controller.stepIdlePrewarmSliceForTesting(budgetSeconds: 0.02)
            steps += 1
            if !hasMore { break }
        }
        let afterMeasuredCount = controller.layoutModel.isMeasured.filter { $0 }.count
        XCTAssertGreaterThan(controller.pooledCellCount, 0)
        XCTAssertGreaterThan(controller.prewarmedRowCountForTesting, 10)
        XCTAssertGreaterThan(afterMeasuredCount, initialMeasuredCount)

        // Mermaid overlay pool acquire/release works cleanly.
        let overlay = MermaidTextSelectionNSView.Pool.acquire()
        MermaidTextSelectionNSView.Pool.release(overlay)
        XCTAssertGreaterThanOrEqual(MermaidTextSelectionNSView.Pool.count, 1)

        controller.dismantle()
        window.close()
    }

    @MainActor
    func testWebMarkdownRendererPreservesBlocksTypographyAndMermaidSVG() {
        var typo = MarkdownTypographyStyle.current()
        typo.baseFontSize = 15
        typo.lineSpacing = 4
        typo.bodyFontFamily = "PingFang SC"
        typo.headingFontFamily = "Georgia"
        typo.codeFontFamily = "JetBrains Mono"
        typo.slotStyles[.h1] = MarkdownSlotStyle(fontFamily: "Georgia", fontSize: 24, fontWeight: .bold, emphasis: .regular)
        typo.slotStyles[.tableHeader] = MarkdownSlotStyle(fontFamily: nil, fontSize: 13.5, fontWeight: .semiBold, emphasis: .regular)

        let darkCSS = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let lightCSS = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: false, typography: typo, liquidGlassEnabled: false)
        XCTAssertTrue(darkCSS.contains("--md-h1-size: 24.00px"))
        XCTAssertTrue(darkCSS.contains("--md-th-size: 13.50px"))
        XCTAssertTrue(darkCSS.contains("PingFang SC"))
        XCTAssertTrue(darkCSS.contains("JetBrains Mono"))
        XCTAssertTrue(darkCSS.contains(".tok-1{"))
        XCTAssertTrue(darkCSS.contains("--dif-glass-blur: blur(14px)"))
        XCTAssertTrue(lightCSS.contains("color-scheme: light"))
        XCTAssertTrue(lightCSS.contains("--dif-glass-blur: none"))

        let md = """
        # Architecture Overview

        Paragraph with **bold**, *italic*, `inlineCode()`, <mark>highlight</mark>, <kbd>Cmd+K</kbd>, and ![diagram](assets/arch.png).

        - [x] Done task
        - [ ] Open task

        | Col A | Col B |
        | :--- | ---: |
        | Left | 42 |

        ```swift
        let count: Int = 42
        ```

        ```diff
        - oldLine
        + newLine
        ```

        ```mermaid
        flowchart LR
          A[Input] --> B[Output]
        ```
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: "/tmp/repo",
            documentFilePath: "/tmp/repo/README.md",
            isStreaming: false,
            mermaidAvailableWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            wrapEachTopLevelBlockWithIndex: true
        )
        XCTAssertTrue(html.contains("<h1 id=\"architecture-overview\">"))
        XCTAssertTrue(html.contains("md-task-box checked"))
        XCTAssertTrue(html.contains("<div class=\"md-table-card\" data-table-payload=\""))
        XCTAssertTrue(html.contains("<table class=\"md-table\">"))
        XCTAssertTrue(html.contains("data-action=\"copy-table-menu\""))
        XCTAssertTrue(html.contains("data-action=\"copy-mermaid-menu\""))
        XCTAssertTrue(html.contains("dif-asset://local?path=/tmp/repo/assets/arch.png"))
        XCTAssertTrue(html.contains("md-diff-add"))
        XCTAssertTrue(html.contains("md-diff-del"))
        XCTAssertTrue(html.contains("class=\"dif-mermaid-svg\""))
        XCTAssertTrue(html.contains("data-row-index=\"0\""))

        let viewer = ViewerModel()
        let controller = AlmaWebMarkdownPreviewController()
        let box = MarkdownPreviewScrollProviderBox()
        let anchorBox = AlmaMarkdownAnchorBox()
        controller.apply(
            viewer: viewer,
            documentKey: "/tmp/repo/README.md",
            markdown: md,
            repoRootPath: "/tmp/repo",
            documentFilePath: "/tmp/repo/README.md",
            note: "Preview Note",
            colorScheme: .dark,
            typography: typo,
            liquidGlassEnabled: false,
            viewportSize: CGSize(width: 820, height: 600),
            externalSelectionClearToken: 0,
            externalAnchorBox: anchorBox,
            scrollProviderBox: box
        )
        XCTAssertNotNil(box.capture)
        XCTAssertNotNil(box.restore)
        controller.restoreScrollState(ViewerModel.MarkdownPreviewScrollState(offsetY: 120, anchorRowIndex: 2, anchorRowDeltaY: -8))
        controller.prepareForHide()
    }

    @MainActor
    func testWebTimelineAndMarkdownPreviewUnifiedFrostedGlassCSS() {
        let typo = MarkdownTypographyStyle.current()
        let glassDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let glassLight = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: false, typography: typo, liquidGlassEnabled: true)
        let flatDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: false)

        XCTAssertTrue(glassDark.contains("--dif-glass-bg-elevated: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-well-bg: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-chip-bg: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-table-bg: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-quote-bg: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-blur: blur(14px)"))
        XCTAssertTrue(glassDark.contains("--dif-glass-blur-sm: blur(10px)"))
        XCTAssertTrue(glassDark.contains("--dif-glass-shadow: 0 4px 14px"))
        XCTAssertFalse(glassDark.contains("inset 0 1px 0"))
        XCTAssertTrue(glassDark.contains("--dif-glass-activity-hover: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-badge-bg: rgba("))
        XCTAssertTrue(glassDark.contains("--dif-glass-cutout: transparent"))
        XCTAssertTrue(glassLight.contains("--dif-glass-bg-light: rgba("))
        XCTAssertTrue(glassLight.contains("--dif-glass-border: rgba("))

        XCTAssertTrue(flatDark.contains("--dif-glass-bg: var(--dif-panel);"))
        XCTAssertTrue(flatDark.contains("--dif-glass-bg-elevated: var(--dif-elevated);"))
        XCTAssertTrue(flatDark.contains("--dif-glass-quote-bg: transparent;"))
        XCTAssertTrue(flatDark.contains("--dif-glass-blur: none;"))
        XCTAssertTrue(flatDark.contains("--dif-glass-blur-sm: none;"))
        XCTAssertTrue(flatDark.contains("--dif-glass-shadow: none;"))
        XCTAssertTrue(flatDark.contains("--dif-glass-activity-hover: var(--dif-panel);"))
        XCTAssertTrue(flatDark.contains("--dif-glass-badge-bg: var(--dif-window);"))

        let sharedCSS = AlmaWebThemeCSS.sharedMarkdownCSS
        XCTAssertTrue(sharedCSS.contains(".md-table-card {"))
        XCTAssertTrue(sharedCSS.contains(".md-table-actions {"))
        XCTAssertTrue(sharedCSS.contains(".md-table-card:hover .md-table-actions"))
        XCTAssertTrue(sharedCSS.contains("background: var(--dif-glass-table-bg);"))
        XCTAssertTrue(sharedCSS.contains("background: var(--dif-glass-quote-bg);"))
        XCTAssertTrue(sharedCSS.contains("border: 1px solid var(--dif-glass-border);"))
        XCTAssertTrue(sharedCSS.contains("box-shadow: var(--dif-glass-shadow);"))

        let payload = AlmaWebTablePayload(
            headers: ["Col A", "Col B"],
            alignments: [.leading, .trailing],
            rows: [["Left", "42"]]
        )
        XCTAssertEqual(payload.markdownTableAlignments, [.leading, .trailing])
        let roundTripData = try? JSONEncoder().encode(payload)
        XCTAssertNotNil(roundTripData)
        let decoded = roundTripData.flatMap { try? JSONDecoder().decode(AlmaWebTablePayload.self, from: $0) }
        XCTAssertEqual(decoded?.headers, ["Col A", "Col B"])
        XCTAssertEqual(decoded?.rows, [["Left", "42"]])

        let shell = AlmaWebTimelineController.shellHTML(initialTheme: glassDark)
        XCTAssertTrue(shell.contains("background: var(--dif-glass-bg-elevated);"))
        XCTAssertTrue(shell.contains("background: var(--dif-glass-well-bg);"))
        XCTAssertTrue(shell.contains("background: var(--dif-glass-chip-bg);"))
        XCTAssertTrue(shell.contains("background: var(--dif-glass-pill-bg);"))
        XCTAssertTrue(shell.contains(".tl-user-bubble.tl-highlighted"))
        XCTAssertTrue(shell.contains("border-color: var(--dif-accent);"))
    }

    @MainActor
    func testPanelAndTextDisplayStyleHTMLAndDualSurfaceTokens() {
        let typo = MarkdownTypographyStyle.current()
        let glassDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let flatDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: false)

        // Liquid glass surface tokens (neutral thinking card + distinct cool-slate tool fold & muted violet subagents)
        XCTAssertTrue(glassDark.contains("--dif-panel-thinking-bg: rgba(255,255,255,0.065);"))
        XCTAssertTrue(glassDark.contains("--dif-panel-thinking-border: var(--dif-glass-border);"))
        XCTAssertTrue(glassDark.contains("--dif-panel-activity-bg: rgba(43,48,57"))
        XCTAssertTrue(glassDark.contains("--dif-panel-subagent-bg: rgba(52,40,84"))
        XCTAssertTrue(glassDark.contains("--dif-panel-shadow: var(--dif-glass-shadow), var(--dif-panel-rim);"))

        // Pure flat surface tokens
        XCTAssertTrue(flatDark.contains("--dif-panel-thinking-bg: color-mix(in srgb, var(--dif-chip) 60%, var(--dif-panel));"))
        XCTAssertTrue(flatDark.contains("--dif-panel-activity-bg: rgb(38,42,50)"))
        XCTAssertTrue(flatDark.contains("--dif-panel-subagent-bg: rgb(42,33,64)"))
        XCTAssertTrue(flatDark.contains("--dif-panel-shadow: none;"))
        XCTAssertTrue(flatDark.contains("--dif-panel-rim: none;"))

        let turnID = UUID()
        let thinkItem = AgentTurnItem(id: UUID(), kind: .thinking(text: "Checking edge cases", isStreaming: false, durationSeconds: 2.0))
        let toolItem = AgentTurnItem(
            id: UUID(),
            kind: .toolCall(
                id: "call-1",
                title: "bash",
                kind: "execute",
                input: "{\"command\":\"git status\"}",
                output: "clean",
                status: .outputAvailable,
                segmentKey: "execute",
                durationMs: 46
            )
        )
        let subEntry = AlmaTimelineSegment.SubagentEntry(
            itemID: UUID(),
            subagentID: "sub-1",
            title: "Auditor",
            role: "research",
            agentType: nil,
            modelID: "claude-opus-5-5-high",
            status: .completed,
            prompt: "Verify locks",
            resultText: "All locks verified.",
            errorMessage: nil,
            childThreadID: nil,
            childSessionID: nil,
            usage: nil,
            durationMs: 1200
        )

        let segments = AlmaTimelineSegment.group(
            [thinkItem, toolItem],
            isTurnActive: false,
            hasAssistantMarkdownFallback: true,
            toolDisclosureMode: .collapsed
        )
        let blocks = AlmaTimelineSegment.coalesceVisibleBlocks(from: segments)
        XCTAssertEqual(blocks.count, 1)

        let store = AlmaTimelineRowStateStore()
        let panelActRow = AlmaWebTimelineRow(
            rowKey: "pblk-act",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 1,
            kind: .panelBlock(
                turnID: turnID,
                block: blocks[0],
                isTurnActive: false,
                thinkingDurationSeconds: 2.0,
                keepExpandedIDs: [],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let panelActHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            panelActRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(panelActHTML.contains("tl-p-panel tl-p-activity"))
        XCTAssertTrue(panelActHTML.contains("tl-p-badge-stack"))
        XCTAssertTrue(panelActHTML.contains("style=\"--badge-tint:var(--dif-added);"))
        XCTAssertFalse(panelActHTML.contains("style=\"--badge-tint:var(--dif-orange);"))
        XCTAssertTrue(panelActHTML.contains("46ms"))
        XCTAssertTrue(panelActHTML.contains("tl-p-think-pill"))
        XCTAssertTrue(panelActHTML.contains("tl-p-tool-well"))

        // Verify badge tint per status (success=green, error=red, running=orange, cancelled=muted for all tools)
        let mixedSpecs: [(String, String, String, ToolCallStatus, Int?)] = [
            ("c-ok", "bash", "execute", .outputAvailable, 10),
            ("c-err", "bash", "execute", .outputError, 10),
            ("c-run", "bash", "execute", .inputAvailable, nil),
            ("c-can", "bash", "execute", .cancelled, nil),
            ("c-edit-can", "edit", "edit", .cancelled, nil)
        ]
        let now = Date()
        let mixedSteps: [AlmaTimelineSegment.ActivityStep] = mixedSpecs.map { callID, title, kind, status, durationMs in
            .toolCall(AlmaTimelineSegment.ToolCallEntry(itemID: UUID(), callID: callID, title: title, kind: kind, input: nil, output: nil, status: status, segmentKey: kind, durationMs: durationMs, createdAt: now))
        }
        let mixedRow = AlmaWebTimelineRow(
            rowKey: "pblk-mixed",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 3,
            kind: .panelBlock(
                turnID: turnID,
                block: .segment(.activityGroup(id: "ag-mixed", steps: mixedSteps)),
                isTurnActive: false,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let mixedHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            mixedRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(mixedHTML.contains("style=\"--badge-tint:var(--dif-added);z-index:5;\""))
        XCTAssertTrue(mixedHTML.contains("style=\"--badge-tint:var(--dif-removed);z-index:4;\""))
        XCTAssertTrue(mixedHTML.contains("style=\"--badge-tint:var(--dif-orange);z-index:3;\""))
        XCTAssertTrue(mixedHTML.contains("style=\"--badge-tint:var(--dif-text3);z-index:2;\""))
        XCTAssertTrue(mixedHTML.contains("style=\"--badge-tint:var(--dif-text3);z-index:1;\""))

        let subRow = AlmaWebTimelineRow(
            rowKey: "pblk-sub",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 2,
            kind: .panelBlock(
                turnID: turnID,
                block: .segment(.subagentGroup(id: "sg-1", entries: [subEntry])),
                isTurnActive: false,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let panelSubHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            subRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(panelSubHTML.contains("tl-p-sub-pill"))
        XCTAssertTrue(panelSubHTML.contains("tl-p-sub-preview"))
        XCTAssertTrue(panelSubHTML.contains("tl-p-sub-snippet"))

        // Text-focused mode retains .tl-activity-cluster & .tl-sub-snippet
        let flatBlocks = AlmaFlatTurnLayoutBuilder.build(
            from: segments,
            isTurnActive: false,
            followedItemIDs: [],
            hasFallbackMarkdown: true
        )
        let textRow = AlmaWebTimelineRow(
            rowKey: "tblk-act",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 3,
            kind: .block(
                turnID: turnID,
                block: flatBlocks[0],
                isTurnActive: false,
                thinkingDurationSeconds: 2.0,
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let textActHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            textRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .text,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(textActHTML.contains("tl-activity-cluster"))
        XCTAssertTrue(textActHTML.contains("tl-activity-rail"))

        // Panel running bar & unified particle orbs + changed-files status chip colors
        let activeTurn = AgentTurnRecord(
            id: turnID,
            userMessage: "Analyze repo",
            status: .running,
            startedAt: Date().addingTimeInterval(-12)
        )
        let runningBarRow = AlmaWebTimelineRow(
            rowKey: "prun-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 9,
            kind: .panelRunningBar(turn: activeTurn, hasReplyContent: false, showsThinkingFallback: false)
        )
        let runningBarHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            runningBarRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(runningBarHTML.contains("tl-p-running-bar"))
        XCTAssertTrue(runningBarHTML.contains("tl-p-timer-pill"))
        XCTAssertTrue(runningBarHTML.contains("data-orb-mode=\"morph\""))

        let replyFollowBarRow = AlmaWebTimelineRow(
            rowKey: "prun-reply-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 6,
            contentSignature: 10,
            kind: .panelRunningBar(turn: activeTurn, hasReplyContent: true, showsThinkingFallback: false)
        )
        let replyFollowBarHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            replyFollowBarRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(replyFollowBarHTML.contains("data-orb-mode=\"orbits\""))
        XCTAssertFalse(replyFollowBarHTML.contains("正在回复"))
        XCTAssertFalse(replyFollowBarHTML.contains("Responding"))

        let finishedTurn = AgentTurnRecord(
            id: turnID,
            userMessage: "Edit files",
            status: .completed,
            startedAt: Date().addingTimeInterval(-20),
            finishedAt: Date(),
            changedFiles: [
                TurnChangedFile(path: "Sources/A.swift", statusCode: "M", additions: 3, deletions: 1),
                TurnChangedFile(path: "Sources/B.swift", statusCode: "D", additions: 0, deletions: 5),
                TurnChangedFile(path: "Sources/C.swift", statusCode: "A", additions: 8, deletions: 0),
            ]
        )
        let footerRow = AlmaWebTimelineRow(
            rowKey: "ftr-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 10,
            kind: .assistantFooter(turn: finishedTurn, turnNumber: 1, hasReplyContent: true, showInlineTrace: false, isChangedFilesExpanded: true)
        )
        let footerHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            footerRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: store,
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(footerHTML.contains("tl-changed-chip modified"))
        XCTAssertTrue(footerHTML.contains("tl-changed-chip deleted"))
        XCTAssertTrue(footerHTML.contains("tl-changed-chip added"))

        let shell = AlmaWebTimelineController.shellHTML(initialTheme: glassDark)
        XCTAssertFalse(shell.contains("#dif-tl-root.tl-style-panels .tl-user-bubble"))
        XCTAssertFalse(shell.contains("#dif-tl-root.tl-style-panels .tl-changed-chip {"))
        XCTAssertTrue(shell.contains(".tl-changed-chip.modified"))
        XCTAssertTrue(shell.contains(".tl-changed-chip.deleted"))
        XCTAssertTrue(shell.contains(".tl-changed-chip.added"))
        XCTAssertTrue(shell.contains(".tl-p-running-bar"))
        XCTAssertTrue(shell.contains(".tl-p-running-bar.is-pinned"))
        XCTAssertTrue(shell.contains("padding: 3.5px 8px;"))
        XCTAssertTrue(shell.contains("min-height: 22px;"))
        XCTAssertTrue(shell.contains("line-height: 1.15;"))
        XCTAssertTrue(shell.contains("syncRunningBarLayout"))
        XCTAssertTrue(shell.contains("syncContentClipForPinnedBar"))
        XCTAssertTrue(shell.contains("__difIsScrollingToBottom"))
        XCTAssertTrue(shell.contains("stepRunBarFlip"))
        XCTAssertTrue(shell.contains("syncThinkBoxChase"))
        XCTAssertTrue(shell.contains("syncThinkRevealNode"))
        XCTAssertFalse(shell.contains("tl-think-spacer"))
        XCTAssertTrue(shell.contains("tl-think-visible"))
        XCTAssertTrue(shell.contains("syncRunningTimerEngine"))
        XCTAssertTrue(shell.contains("#dif-tl-root.tl-style-panels .tl-subagent-group"))
        XCTAssertTrue(shell.contains("tl-style-panels"))
    }

    @MainActor
    func testActiveToolPanelKeepsNeutralBaseWhileHighlightingOnlyMatchingRows() {
        let typo = MarkdownTypographyStyle.current()
        let glassDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let shell = AlmaWebTimelineController.shellHTML(initialTheme: glassDark)
        XCTAssertTrue(shell.contains(".tl-p-tool-item.running"))
        XCTAssertTrue(shell.contains("box-shadow: inset 2.5px 0 0 color-mix(in srgb, var(--dif-orange) 78%, transparent);"))
        XCTAssertTrue(shell.contains(".tl-p-tool-item.error"))
        XCTAssertTrue(shell.contains("box-shadow: inset 2.5px 0 0 color-mix(in srgb, var(--dif-removed) 78%, transparent);"))

        let turnID = UUID()
        let okEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-ok",
            title: "Read File",
            kind: "read",
            input: "{\"path\":\"README.md\"}",
            output: "ok",
            status: .outputAvailable,
            segmentKey: "read",
            durationMs: 12,
            createdAt: Date()
        )
        let errEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-err",
            title: "Run Command",
            kind: "execute",
            input: "{\"command\":\"false\"}",
            output: "exit 1",
            status: .outputError,
            segmentKey: "execute",
            durationMs: 25,
            createdAt: Date()
        )
        let runEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-run",
            title: "Search",
            kind: "search",
            input: "{\"query\":\"foo\"}",
            output: nil,
            status: .inputAvailable,
            segmentKey: "search",
            durationMs: nil,
            createdAt: Date()
        )

        let row = AlmaWebTimelineRow(
            rowKey: "pblk-active-tools",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 1,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: "active-panel-1", entries: [okEntry, errEntry, runEntry]),
                isTurnActive: true,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let html = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            row,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: AlmaTimelineRowStateStore(),
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(html.contains("<div class=\"tl-p-panel tl-p-tool-panel tone-tool\">"))
        XCTAssertFalse(html.contains("tl-p-tool-panel tone-error"))
        XCTAssertFalse(html.contains("tl-p-tool-panel tone-running"))
        XCTAssertTrue(html.contains("<div class=\"tl-p-tool-item\" data-panel-tool-id=\"ptool-active-panel-1-\(okEntry.id)\">"))
        XCTAssertTrue(html.contains("<div class=\"tl-p-tool-item error\" data-panel-tool-id=\"ptool-active-panel-1-\(errEntry.id)\">"))
        XCTAssertTrue(html.contains("<div class=\"tl-p-tool-item running open\" data-panel-tool-id=\"ptool-active-panel-1-\(runEntry.id)\">"))

        // Panel running shimmer CSS + formatted command output rendering
        let shell = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(shell.contains(".tl-p-tool-item.running .tl-p-tool-title"))
        XCTAssertTrue(shell.contains(".tl-p-tool-well.running .tl-p-tool-title"))
        XCTAssertTrue(shell.contains(".tl-p-shimmer-orange"))
        XCTAssertTrue(shell.contains("animation: tlShimmer"))
        XCTAssertTrue(shell.contains("0% { background-position: 150% 0; }"))
        XCTAssertTrue(shell.contains("100% { background-position: -50% 0; }"))
        XCTAssertTrue(shell.contains("n.style.animationDelay = d1650;"))

        let cmdEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-cmd-fmt",
            title: "swift build",
            kind: "execute",
            input: "swift build",
            output: #"{"exit_code":0,"output":"Duration: 2s\nCommand exited with code 0.\n\nCommand output:\n[1/2] Compiling A.swift\r\n[2/2] Linking\r\n"}"#,
            status: .outputAvailable
        )
        let failedCmdEntry = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-cmd-fail-code",
            title: "swift test",
            kind: "execute",
            input: "swift test",
            output: #"{"exit_code":2,"output":"Command exited with code 2.\n\nCommand output:\nerror: test failed\r\n"}"#,
            status: .outputAvailable
        )
        let cmdRow = AlmaWebTimelineRow(
            rowKey: "pblk-cmd-fmt",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 10,
            contentSignature: 2,
            kind: .panelBlock(
                turnID: turnID,
                block: .activeToolPanel(id: "cmd-panel-1", entries: [cmdEntry, failedCmdEntry]),
                isTurnActive: false,
                thinkingDurationSeconds: nil,
                keepExpandedIDs: [],
                followedItemIDs: [],
                subagentActivities: [:],
                isHighlighted: false
            )
        )
        let cmdHTML = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            cmdRow,
            repoRootPath: nil,
            toolDisclosureMode: .expanded,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: AlmaTimelineRowStateStore(),
            expandedChangedFilesAll: false
        )
        XCTAssertFalse(cmdHTML.contains("&quot;exit_code&quot;"))
        XCTAssertFalse(cmdHTML.contains("Duration: 2s"))
        XCTAssertFalse(cmdHTML.contains("Command output:"))
        XCTAssertTrue(cmdHTML.contains("[1/2] Compiling A.swift\n[2/2] Linking"))
        XCTAssertTrue(cmdHTML.contains("tl-p-err-badge"))
        XCTAssertTrue(cmdHTML.contains("tl-p-err-code"))
        XCTAssertTrue(cmdHTML.contains("error: test failed"))

        // Dot-matrix orb canvas resilience across bottom-chase, programmatic scroll, and DOM patching
        XCTAssertTrue(shell.contains("function paintMissingOrbs("))
        XCTAssertTrue(shell.contains("data-orb-drawn"))
        XCTAssertFalse(shell.contains("if (document.hidden || window.__difIsProgrammaticScrolling || window.__difIsChasingBottom) return;"))
        XCTAssertTrue(shell.contains("if (wasChasing) {\n            syncOrbEngine();\n        }"))
    }

    @MainActor
    func testRunningCommandPanelShowsElapsedTimerOnlyAfterFiveSeconds() {
        let typo = MarkdownTypographyStyle.current()
        let glassDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let shell = AlmaWebTimelineController.shellHTML(initialTheme: glassDark)
        XCTAssertTrue(shell.contains(".tl-p-timer-pill.is-hidden"))
        XCTAssertTrue(shell.contains(".tl-p-timer-pill.is-tool-live"))
        XCTAssertTrue(shell.contains("data-min-elapsed-ms"))
        XCTAssertTrue(shell.contains("elapsedMs > minElapsedMs"))

        let turnID = UUID()
        let shortCmd = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-cmd-short",
            title: "Run short task",
            kind: "execute",
            input: "{\"command\":\"sleep 3\"}",
            output: nil,
            status: .inputAvailable,
            segmentKey: "execute",
            durationMs: nil,
            createdAt: Date().addingTimeInterval(-3)
        )
        let longCmd = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-cmd-long",
            title: "Run schedule",
            kind: nil,
            input: nil,
            output: nil,
            status: .inputAvailable,
            segmentKey: nil,
            durationMs: nil,
            createdAt: Date().addingTimeInterval(-8)
        )
        let longSearch = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-search-long",
            title: "Search codebase",
            kind: "search",
            input: "{\"query\":\"timer\"}",
            output: nil,
            status: .inputAvailable,
            segmentKey: "search",
            durationMs: nil,
            createdAt: Date().addingTimeInterval(-9)
        )
        let doneCmd = AlmaTimelineSegment.ToolCallEntry(
            itemID: UUID(),
            callID: "call-cmd-done",
            title: "swift build",
            kind: "execute",
            input: "{\"command\":\"swift build\"}",
            output: "ok",
            status: .outputAvailable,
            segmentKey: "execute",
            durationMs: 7400,
            createdAt: Date().addingTimeInterval(-12)
        )

        func render(_ entries: [AlmaTimelineSegment.ToolCallEntry], id: String) -> String {
            let row = AlmaWebTimelineRow(
                rowKey: "pblk-\(id)",
                turnID: turnID,
                scrollUUID: nil,
                topSpacing: 10,
                contentSignature: 1,
                kind: .panelBlock(
                    turnID: turnID,
                    block: .activeToolPanel(id: id, entries: entries),
                    isTurnActive: true,
                    thinkingDurationSeconds: nil,
                    keepExpandedIDs: [],
                    followedItemIDs: [],
                    subagentActivities: [:],
                    isHighlighted: false
                )
            )
            return AlmaWebTimelineHTMLBuilder.renderRowHTML(
                row,
                repoRootPath: nil,
                toolDisclosureMode: .collapsed,
                displayStyle: .panels,
                contentWidth: 720,
                mermaidTextStyle: typo.mermaidTextStyle,
                rowStateStore: AlmaTimelineRowStateStore(),
                expandedChangedFilesAll: false
            )
        }

        let shortHTML = render([shortCmd], id: "short")
        XCTAssertTrue(shortHTML.contains("tl-p-timer-pill is-tool-live is-hidden"))
        XCTAssertTrue(shortHTML.contains("data-min-elapsed-ms=\"5000\""))

        let longHTML = render([longCmd], id: "long")
        XCTAssertTrue(longHTML.contains("tl-p-timer-pill is-tool-live\""))
        XCTAssertFalse(longHTML.contains("tl-p-timer-pill is-tool-live is-hidden"))
        XCTAssertTrue(longHTML.contains("8s</span>"))

        let searchHTML = render([longSearch], id: "search")
        XCTAssertFalse(searchHTML.contains("tl-p-timer-pill"))

        let doneHTML = render([doneCmd], id: "done")
        XCTAssertFalse(doneHTML.contains("tl-p-timer-pill"))
        XCTAssertTrue(doneHTML.contains("tl-p-dur"))
        XCTAssertTrue(doneHTML.contains("7.4s"))
    }

    @MainActor
    func testRunningBarFlipAllowsLargeDownwardTravelAndUserBubbleRendersCitationComment() {
        let typo = MarkdownTypographyStyle.current()
        let glassDark = AlmaWebThemeCSS.dynamicThemeVariablesCSS(isDark: true, typography: typo, liquidGlassEnabled: true)
        let shell = AlmaWebTimelineController.shellHTML(initialTheme: glassDark)

        XCTAssertFalse(shell.contains("shift <= 72"))
        XCTAssertFalse(shell.contains("delta >= -72"))
        XCTAssertTrue(shell.contains("|| runBarFlipState.raf"))
        XCTAssertTrue(shell.contains("hasUnpinnedLag"))
        XCTAssertTrue(shell.contains(".tl-ref-pill.has-comment"))
        XCTAssertTrue(shell.contains(".tl-ref-comment-row"))
        XCTAssertTrue(shell.contains("sf-i-text-bubble-medium"))

        let threadID = UUID()
        let turnID = UUID()
        let citedWithComment = AssistantCitation(
            threadID: threadID,
            turnID: turnID,
            messageID: "msg-1",
            text: "助手正文占 2.88 MB",
            comment: "这里为什么会占这么大？"
        )
        let citedWithoutComment = AssistantCitation(
            threadID: threadID,
            turnID: turnID,
            messageID: "msg-2",
            text: "纯引用文本没有批注",
            comment: nil
        )
        let userMessage = "\(citedWithComment.encodeMarkdownLink()) \(citedWithoutComment.encodeMarkdownLink()) 请帮我分析一下"
        let turn = AgentTurnRecord(
            id: turnID,
            userMessage: userMessage,
            status: .completed
        )
        let row = AlmaWebTimelineRow(
            rowKey: "hdr-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: turnID,
            topSpacing: 0,
            contentSignature: 1,
            kind: .turnHeader(turn: turn, turnNumber: 1, handover: nil, isHighlighted: false)
        )
        let html = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            row,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: AlmaTimelineRowStateStore(),
            expandedChangedFilesAll: false
        )

        XCTAssertTrue(html.contains("tl-ref-pill has-comment"))
        XCTAssertTrue(html.contains("助手正文占 2.88 MB"))
        XCTAssertTrue(html.contains("这里为什么会占这么大？"))
        XCTAssertTrue(html.contains("tl-ref-comment-row"))
        XCTAssertTrue(html.contains("纯引用文本没有批注"))
    }

    @MainActor
    func testPanelRunningBarDisplaysFallbackTotalTokensAndCacheAndShellHasIncrementalDOMPatcher() {
        let typo = MarkdownTypographyStyle.current()
        let turnID = UUID()
        let activeTurn = AgentTurnRecord(
            id: turnID,
            userMessage: "Explain list",
            trace: MessageTraceUsage(
                inputTokens: 1_200,
                outputTokens: 300,
                cachedInputTokens: 4_800,
                totalTokens: nil,
                inputIncludesCachedTokens: false
            ),
            status: .running,
            startedAt: Date().addingTimeInterval(-5)
        )
        let runningBarRow = AlmaWebTimelineRow(
            rowKey: "prun-\(turnID.uuidString)",
            turnID: turnID,
            scrollUUID: nil,
            topSpacing: 8,
            contentSignature: 1,
            kind: .panelRunningBar(turn: activeTurn, hasReplyContent: true, showsThinkingFallback: false)
        )
        let html = AlmaWebTimelineHTMLBuilder.renderRowHTML(
            runningBarRow,
            repoRootPath: nil,
            toolDisclosureMode: .collapsed,
            displayStyle: .panels,
            contentWidth: 720,
            mermaidTextStyle: typo.mermaidTextStyle,
            rowStateStore: AlmaTimelineRowStateStore(),
            expandedChangedFilesAll: false
        )
        XCTAssertTrue(html.contains("tl-p-trace-k\">tok</span>"))
        XCTAssertTrue(html.contains("6.3k"))
        XCTAssertTrue(html.contains("tl-p-trace-k\">cache</span>"))
        XCTAssertTrue(html.contains("80.00%"))

        let shell = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(shell.contains("function patchRowHTML("))
        XCTAssertTrue(shell.contains("function reconcileNodeChildren("))
    }

    @MainActor
    func testSubagentCardWarmupAndBoundedSnippetExtraction() {
        XCTAssertNil(AlmaWebTimelineHTMLBuilder.boundedSubagentSnippet(from: nil))
        XCTAssertNil(AlmaWebTimelineHTMLBuilder.boundedSubagentSnippet(from: "   \n\t  "))
        XCTAssertEqual(
            AlmaWebTimelineHTMLBuilder.boundedSubagentSnippet(from: "  hello\n\tworld  ", maxChars: 280),
            "hello world"
        )
        let huge = String(repeating: "abc \n ", count: 10_000)
        let clipped = AlmaWebTimelineHTMLBuilder.boundedSubagentSnippet(from: huge, maxChars: 24)
        XCTAssertNotNil(clipped)
        XCTAssertTrue(clipped?.hasSuffix("…") == true)
        XCTAssertLessThanOrEqual(clipped?.count ?? 999, 25)

        let shell = AlmaWebTimelineController.shellHTML(initialTheme: "")
        XCTAssertTrue(shell.contains("predecodeSymbolMaskAssetsOnce"))
        XCTAssertTrue(shell.contains("scheduleSubagentAndMaskWarmup"))
        XCTAssertTrue(shell.contains("opacity:0.015"))
        XCTAssertTrue(shell.contains("sf-i-point-3-connected-trianglepath-dotted-medium"))
        XCTAssertTrue(shell.contains("sf-i-doc-text-magnifyingglass-semibold"))

        let script = AlmaWKWebView.smoothScrollScriptSourceForTesting
        XCTAssertTrue(script.contains("resolveOutwardOrder"))

        let bands = AlmaWebViewportPrewarmer.computeBandOffsets(
            scrollHeight: 13_560,
            viewportHeight: 820,
            currentScrollY: 12_740,
            startFromBottom: true,
            priorityTops: [1_500, 4_800, 4_860]
        )
        XCTAssertFalse(bands.isEmpty)
        XCTAssertLessThanOrEqual(bands.count, 24)
        // Priority subagent bands closest to currentScrollY should precede distant ones
        XCTAssertEqual(bands.first, 4_860)
        XCTAssertTrue(bands.contains(1_500))
        XCTAssertFalse(bands.contains(4_800))

        let tid = UUID()
        let settledTurn = AgentTurnRecord(id: tid, userMessage: "Hi", items: [], status: .completed, startedAt: Date())
        let runningTurn = AgentTurnRecord(id: UUID(), userMessage: "Run", items: [], status: .running, startedAt: Date())
        let settledRow = AlmaWebTimelineRow(
            rowKey: "hdr-settled",
            turnID: tid,
            scrollUUID: tid,
            topSpacing: 0,
            contentSignature: 1,
            kind: .turnHeader(turn: settledTurn, turnNumber: 1, handover: nil, isHighlighted: false)
        )
        let runningRow = AlmaWebTimelineRow(
            rowKey: "hdr-running",
            turnID: runningTurn.id,
            scrollUUID: runningTurn.id,
            topSpacing: 0,
            contentSignature: 2,
            kind: .turnHeader(turn: runningTurn, turnNumber: 2, handover: nil, isHighlighted: false)
        )
        XCTAssertFalse(AlmaWebTimelineController.hasActiveTurnOrSubagent(in: [settledRow]))
        XCTAssertTrue(AlmaWebTimelineController.hasActiveTurnOrSubagent(in: [settledRow, runningRow]))

        let typo = MarkdownTypographyStyle.current()
        let keyA = AlmaWebTimelineController.makeViewportPrewarmKey(
            threadID: tid,
            displayStyle: .panels,
            liquidGlass: false,
            typography: typo,
            rows: [settledRow]
        )
        let keyB = AlmaWebTimelineController.makeViewportPrewarmKey(
            threadID: tid,
            displayStyle: .panels,
            liquidGlass: true,
            typography: typo,
            rows: [settledRow]
        )
        XCTAssertNotEqual(keyA, keyB)
    }

    func testWebMarkdownTableInlineBreaksAndColumnWidthLayout() {
        let md = """
        | 协议名 | 方向 | 结构体与字段 | 处理逻辑 |
        | :--- | :---: | :--- | :--- |
        | `MSG_C_GS_EVENT_MERGE_SERVER_PERSON_REWARD` <br> `MSG_GS_C_EVENT_MERGE_SERVER_PERSON_REWARD_RESULT` | C ↔ GS | 请求: `S_EVENT_MERGE_SERVER_PERSON_REWARD{IdList []int32}` <br>返回: `S_EVENT_MERGE_SERVER_PERSON_REWARD_RESULT` <br />- Result ResultCode | 校验条件并下发奖励，保留 `keep<br>tag` 原样 |
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            isStreaming: false,
            mermaidAvailableWidth: 820
        )

        // `<br>` / `<br />` outside inline code spans must become real `<br/>` line breaks, not escaped `&lt;br&gt;`.
        XCTAssertTrue(html.contains("<code class=\"md-inline-code\">MSG_C_GS_EVENT_MERGE_SERVER_PERSON_REWARD</code><br/><code class=\"md-inline-code\">MSG_GS_C_EVENT_MERGE_SERVER_PERSON_REWARD_RESULT</code>"))
        XCTAssertFalse(html.contains("&lt;br&gt;</code>"))
        XCTAssertFalse(html.contains("REQUEST_RESULT &lt;br&gt;"))
        // `<br>` inside inline code spans stays literal.
        XCTAssertTrue(html.contains("<code class=\"md-inline-code\">keep&lt;br&gt;tag</code>"))
        // Table must include fixed colgroup layout hints with percentage column widths.
        XCTAssertTrue(html.contains("--md-table-layout:fixed;"))
        XCTAssertTrue(html.contains("<table class=\"md-table\"><colgroup><col style=\"width:"))

        // CSS rules must allow wrapping inside table headers, cells, and inline code chips.
        let sharedCSS = AlmaWebThemeCSS.sharedMarkdownCSS
        XCTAssertTrue(sharedCSS.contains("overflow-wrap: anywhere;"))
        XCTAssertTrue(sharedCSS.contains("word-break: break-word;"))
        XCTAssertTrue(sharedCSS.contains(".md-table code.md-inline-code {"))

        // Wide multi-column tables that exceed minimum column floor must fall back to fixed px horizontal scroll layout.
        let wideHeaders = (1...12).map { "Col\($0)" }.joined(separator: " | ")
        let wideSep = Array(repeating: ":---", count: 12).joined(separator: " | ")
        let wideRow = (1...12).map { "Value_\($0)_LongIdentifier" }.joined(separator: " | ")
        let wideHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            "| \(wideHeaders) |\n| \(wideSep) |\n| \(wideRow) |",
            repoRootPath: nil,
            isStreaming: false,
            mermaidAvailableWidth: 640
        )
        XCTAssertTrue(wideHTML.contains("--md-table-w:"))
        XCTAssertTrue(wideHTML.contains("px;\"/>"))
    }

    @MainActor
    func testCodeBlockSoftWrapToggleWebAndStateStore() {
        let sql = "select CONCAT('(', lid, ', 138, Flag, Shortname, Leaguename, 2022-07-02 11:40:34, 1),') from starwarscore;"
        let md = """
        ```mysql
        \(sql)
        ```

        ```diff
        +select very_long_column_name_one, very_long_column_name_two, very_long_column_name_three from some_long_table_name;
        ```

        ```mermaid
        flowchart LR
            A[Start] --> B[End]
        ```
        """
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            isStreaming: false,
            mermaidAvailableWidth: 640
        )
        XCTAssertTrue(html.contains("data-action=\"toggle-code-wrap\""))
        XCTAssertTrue(html.contains("class=\"md-mini-btn md-wrap-btn\""))
        XCTAssertTrue(html.contains("aria-pressed=\"false\""))
        XCTAssertTrue(html.contains("data-title-wrap="))
        XCTAssertTrue(html.contains("data-title-nowrap="))

        let css = AlmaWebThemeCSS.sharedMarkdownCSS
        XCTAssertTrue(css.contains(".md-code-card.soft-wrap .md-code-pre"))
        XCTAssertTrue(css.contains("white-space: pre-wrap;"))
        XCTAssertTrue(css.contains("overflow-wrap: anywhere;"))
        XCTAssertFalse(css.contains(".md-code-card.soft-wrap .md-code-pre {\n        white-space: pre-wrap;\n        overflow-wrap: anywhere;\n        word-break: break-word;"))
        XCTAssertTrue(css.contains(".md-mermaid-card .md-wrap-btn { display: none; }"))
        XCTAssertTrue(css.contains(".md-code-card.show-source .md-wrap-btn { display: inline-flex; }"))
        XCTAssertTrue(css.contains(".md-mini-btn.active"))
        XCTAssertTrue(css.contains("white-space: nowrap;"))
        XCTAssertTrue(css.contains("text-overflow: ellipsis;"))

        let js = AlmaWebCopyMenuHelper.sharedMarkdownActionHelpersJS
        XCTAssertTrue(js.contains("window.__difSetCodeWrapState = function(card, wrapped)"))
        XCTAssertTrue(js.contains("act === 'toggle-code-wrap'"))
        XCTAssertTrue(js.contains("window.__difSetCodeWrapState(card, !card.classList.contains('soft-wrap'))"))

        // Verify AlmaTimelineRowStateStore storage, streaming key migration, and clearAll
        let store = AlmaTimelineRowStateStore()
        var localWrapped = false
        var syncedKey: String? = nil
        let initialCode = "select 1"
        let initialKey = MarkdownCodeWrapState.codeKey(normalizedLang: "mysql", code: initialCode)
        MarkdownCodeWrapState.toggle(
            key: initialKey,
            currentlyWrapped: false,
            softWrap: &localWrapped,
            syncedKey: &syncedKey,
            rowStateStore: store
        )
        XCTAssertTrue(localWrapped)
        XCTAssertEqual(store.codeBlockSoftWrapByKey[initialKey], true)

        let grownCode = "select 1 from starwarscore;"
        let grownKey = MarkdownCodeWrapState.codeKey(normalizedLang: "mysql", code: grownCode)
        // Before onChange migrates the key during streaming, effectiveWrapped must not flash false.
        XCTAssertTrue(MarkdownCodeWrapState.effectiveWrapped(
            key: grownKey,
            syncedKey: syncedKey,
            localWrapped: localWrapped,
            isStreaming: true,
            rowStateStore: store
        ))
        MarkdownCodeWrapState.migrateOnCodeChange(
            oldCode: initialCode,
            newCode: grownCode,
            oldKey: initialKey,
            newKey: grownKey,
            isStreaming: true,
            softWrap: &localWrapped,
            syncedKey: &syncedKey,
            rowStateStore: store
        )
        XCTAssertTrue(localWrapped)
        XCTAssertEqual(syncedKey, grownKey)
        XCTAssertNil(store.codeBlockSoftWrapByKey[initialKey])
        XCTAssertEqual(store.codeBlockSoftWrapByKey[grownKey], true)

        store.clearAll()
        XCTAssertTrue(store.codeBlockSoftWrapByKey.isEmpty)

        // Verify measure maxWidth isolation does not pollute the global unconstrained cache
        let attr = NSAttributedString(
            string: sql,
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]
        )
        let cacheKey = MarkdownCodeNSAttributedCache.makeKey(
            kind: 0,
            code: sql,
            lang: "mysql",
            isDark: true,
            fontSize: 12,
            typography: MarkdownTypographyStyle.current(fontSizeOverride: 12)
        )
        let unwrapped = MarkdownPrestyledSizeCache.shared.measure(attr, for: cacheKey, cacheResult: true)
        let wrapped = MarkdownPrestyledSizeCache.shared.measure(attr, for: cacheKey, maxWidth: 180, cacheResult: false)
        XCTAssertEqual(MarkdownPrestyledSizeCache.shared.get(cacheKey), unwrapped)
        XCTAssertGreaterThan(unwrapped.width, 180)
        XCTAssertGreaterThan(wrapped.height, unwrapped.height)

        // Verify measuredSize/sizeThatFits honors proposal.width, protects <= 0 probes, and never mutates lastAppliedPrestyledWrapWidth
        let tv = AlmaSelectableMarkdownText.Pool.acquirePrestyled()
        tv.textStorage?.setAttributedString(attr)
        tv.lastAppliedPrestyledKey = cacheKey
        tv.lastAppliedPrestyledWrapWidth = 420
        tv.textContainer?.widthTracksTextView = true
        let rep = AlmaSelectablePrestyledText(
            attributedString: attr,
            contentKey: cacheKey,
            selectionCoordinator: nil,
            horizontalPadding: 10,
            verticalPadding: 10,
            softWrapWidth: 320
        )
        let zeroProbe = rep.measuredSize(for: ProposedViewSize(width: 0, height: nil), nsView: tv)
        XCTAssertEqual(zeroProbe.width, 1)
        XCTAssertEqual(tv.lastAppliedPrestyledWrapWidth, 420)

        let narrowSize = rep.measuredSize(for: ProposedViewSize(width: 200, height: nil), nsView: tv)
        XCTAssertEqual(narrowSize.width, 200)
        XCTAssertEqual(tv.lastAppliedPrestyledWrapWidth, 420)

        let exactSize = rep.measuredSize(for: ProposedViewSize(width: 500, height: nil), nsView: tv)
        XCTAssertEqual(exactSize.width, 320)
        XCTAssertGreaterThan(narrowSize.height, exactSize.height)
        XCTAssertEqual(tv.lastAppliedPrestyledWrapWidth, 420)
        XCTAssertEqual(tv.cachedPrestyledMeasuredWrapWidth, 320)

        // Switching to unwrapped must NOT mutate lastAppliedPrestyledWrapWidth during sizeThatFits
        let unwrappedRep = AlmaSelectablePrestyledText(
            attributedString: attr,
            contentKey: cacheKey,
            selectionCoordinator: nil,
            horizontalPadding: 10,
            verticalPadding: 10,
            softWrapWidth: nil
        )
        let unwrappedMeasured = unwrappedRep.measuredSize(for: ProposedViewSize(width: 320, height: nil), nsView: tv)
        XCTAssertGreaterThan(unwrappedMeasured.width, 320)
        XCTAssertEqual(tv.lastAppliedPrestyledWrapWidth, 420)
        XCTAssertNil(tv.cachedPrestyledMeasuredWrapWidth)

        AlmaSelectableMarkdownText.Pool.releasePrestyled(tv)
        XCTAssertEqual(tv.textContainer?.widthTracksTextView, false)
        XCTAssertNil(tv.lastAppliedPrestyledWrapWidth)
        XCTAssertNil(tv.cachedPrestyledMeasuredWrapWidth)
    }

    func testTightIndentedTableInsideNestedList() {
        let md = """
        1. **积分已正常同步并落盘（不是没加分）**
           - 游戏服日志 `gameserver_1.log`：成功。
           - 跨服 DB `titan_cross.cross_rank_entries`：
             | RankType | Id | Rid | Sid | Score | RankTime |
             |---|---|---|---|---|---|
             | 72（个人总榜） | 7 | 7 | 1 | 3750 | `2026-12-23 22:39:12` |
             | 73（服务器总榜） | 1 | 0 | 1 | 3750 | `2026-12-23 22:39:12` |

        2. **CrossServer 生效配置与 GameServer 不一致**
        """

        let blocks = MarkdownDocumentParser.parse(md)
        XCTAssertEqual(blocks.count, 1)
        guard case let .list(ordered, startIndex, items) = blocks[0] else {
            return XCTFail("Expected outer ordered .list, got \(blocks[0])")
        }
        XCTAssertTrue(ordered)
        XCTAssertEqual(startIndex, 1)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[1].text, "**CrossServer 生效配置与 GameServer 不一致**")

        guard case let .list(nestedOrdered, _, nestedItems) = items[0].children.first else {
            return XCTFail("Expected nested unordered .list, got \(items[0].children)")
        }
        XCTAssertFalse(nestedOrdered)
        XCTAssertEqual(nestedItems.count, 2)
        XCTAssertEqual(nestedItems[1].text, "跨服 DB `titan_cross.cross_rank_entries`：")
        XCTAssertEqual(nestedItems[1].children.count, 1)

        guard case let .table(headers, alignments, rows) = nestedItems[1].children[0] else {
            return XCTFail("Expected nested .table inside list item, got \(nestedItems[1].children)")
        }
        XCTAssertEqual(headers, ["RankType", "Id", "Rid", "Sid", "Score", "RankTime"])
        XCTAssertEqual(alignments.count, 6)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0], ["72（个人总榜）", "7", "7", "1", "3750", "`2026-12-23 22:39:12`"])
        XCTAssertEqual(rows[1], ["73（服务器总榜）", "1", "0", "1", "3750", "`2026-12-23 22:39:12`"])

        // Coalesced prose segmentation must keep lists containing nested tables standalone.
        let segments = MarkdownCoalescedSegment.build(from: blocks)
        XCTAssertEqual(segments.count, 1)
        guard case .standalone = segments[0] else {
            return XCTFail("Expected standalone segment for list containing nested table")
        }

        // Indented continuation containing pipes without a valid delimiter row must stay plain item text.
        let nonTablePipe = """
        - 条件说明：
          表达式 `a | b` 或 `c | d`
          继续说明
        """
        XCTAssertEqual(MarkdownDocumentParser.parse(nonTablePipe), [
            .list(ordered: false, startIndex: 1, items: [
                MarkdownListItem(text: "条件说明：\n表达式 `a | b` 或 `c | d`\n继续说明"),
            ]),
        ])

        // Task list item with a tight indented table parses as a nested table and renders inside `.md-task-content`.
        let taskTableMd = """
        - [ ] 待核对数据：
          | Metric | Value |
          | :--- | ---: |
          | Score | 3750 |
        """
        XCTAssertEqual(MarkdownDocumentParser.parse(taskTableMd), [
            .list(ordered: false, startIndex: 1, items: [
                MarkdownListItem(
                    text: "待核对数据：",
                    isTask: true,
                    isChecked: false,
                    children: [
                        .table(
                            headers: ["Metric", "Value"],
                            alignments: [.leading, .trailing],
                            rows: [["Score", "3750"]]
                        ),
                    ]
                ),
            ]),
        ])
        let taskTableHTML = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            taskTableMd,
            repoRootPath: nil,
            isStreaming: false
        )
        XCTAssertTrue(taskTableHTML.contains("<div class=\"md-task-content\">待核对数据：<div class=\"md-table-card\""))
        let sharedCSS = AlmaWebThemeCSS.sharedMarkdownCSS
        XCTAssertTrue(sharedCSS.contains(".dif-md .md-task-content {"))
        XCTAssertTrue(sharedCSS.contains("flex: 1;"))
        XCTAssertTrue(sharedCSS.contains("min-width: 0;"))
        XCTAssertTrue(sharedCSS.contains(".dif-md .md-task-content > .md-table-card"))
        XCTAssertTrue(sharedCSS.contains(".dif-md .md-task-content > .md-table-card:last-child"))

        // Streaming gate: unformed header inside list is withheld; once delimiter arrives, nested table forms immediately.
        let streamingUnformed = """
        - 跨服 DB：
          | RankType | Id |
        """
        let unformedBlocks = MarkdownDocumentParser.parse(streamingUnformed, isStreaming: true)
        XCTAssertEqual(unformedBlocks, [
            .list(ordered: false, startIndex: 1, items: [MarkdownListItem(text: "跨服 DB：")]),
        ])

        let streamingFormed = """
        - 跨服 DB：
          | RankType | Id |
          |---|---|

        """
        let formedBlocks = MarkdownDocumentParser.parse(streamingFormed, isStreaming: true)
        XCTAssertEqual(formedBlocks, [
            .list(ordered: false, startIndex: 1, items: [
                MarkdownListItem(
                    text: "跨服 DB：",
                    children: [
                        .table(headers: ["RankType", "Id"], alignments: [.leading, .leading], rows: []),
                    ]
                ),
            ]),
        ])

        // Web renderer must emit an HTML table inside the list item.
        let html = AlmaWebMarkdownRenderer.renderMarkdownHTML(
            md,
            repoRootPath: nil,
            isStreaming: false
        )
        XCTAssertTrue(html.contains("<table class=\"md-table\">"))
        XCTAssertTrue(html.contains("RankType"))
        XCTAssertTrue(html.contains("72（个人总榜）"))
    }
}

private extension NSColor {
    func resolvedAppearanceColor(isDark: Bool) -> NSColor {
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        var resolved = self
        appearance?.performAsCurrentDrawingAppearance {
            resolved = self.usingColorSpace(.sRGB) ?? self
        }
        return resolved
    }
}
