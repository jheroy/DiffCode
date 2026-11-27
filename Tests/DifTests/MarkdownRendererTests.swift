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
        XCTAssertEqual(MarkdownDocumentParser.languageSpec(forFenceLanguage: "tsx").name, "JavaScript / TypeScript")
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
}
