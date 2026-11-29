import AppKit
import XCTest
@testable import DifKit

final class AgentImageAttachmentTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiffCodeImgTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 24, height: Int = 18) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "AgentImageAttachmentTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "AgentImageAttachmentTests", code: 2)
        }
        return png
    }

    func testRawPasteboardImageDispositionHeuristicsMatchT3CodeRules() {
        // Pure image screenshot on clipboard (empty plain text)
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: nil,
                html: nil,
                hasRichText: false,
                hasTabularText: false,
                hasURL: false
            ),
            .attachOnly
        )

        // Browser "Copy Image" includes <img>-only HTML wrapper
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: "https://example.com/shot.png",
                html: "<meta charset='utf-8'><img src=\"https://example.com/shot.png\" alt=\"shot\"/>",
                hasRichText: false,
                hasTabularText: false,
                hasURL: true
            ),
            .attachOnly
        )

        // Mixed HTML selection (text + image) attaches image alongside text paste
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: "Look at this screenshot",
                html: "<p>Look at this screenshot</p><img src=\"https://example.com/shot.png\"/>",
                hasRichText: false,
                hasTabularText: false,
                hasURL: false
            ),
            .attachWithText
        )

        // Spreadsheet cell copy has tabular text + snapshot TIFF -> must skip bitmap image
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: "A1\tB1",
                html: nil,
                hasRichText: false,
                hasTabularText: true,
                hasURL: false
            ),
            .skip
        )

        // Rich-text word/notes copy without <img> -> skip incidental TIFF preview
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: "Normal paragraph text",
                html: "<p>Normal paragraph text</p>",
                hasRichText: true,
                hasTabularText: false,
                hasURL: false
            ),
            .skip
        )
    }

    func testPasteboardRawTIFFAndPNGPersistDurablyAndRenderReadableImages() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngData = try makeSamplePNGData(width: 48, height: 32)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Simulate screenshot placed as TIFF on macOS pasteboard
        guard let nsImage = NSImage(data: pngData), let tiffData = nsImage.tiffRepresentation else {
            return XCTFail("Failed to construct sample TIFF representation")
        }
        pb.clearContents()
        pb.setData(tiffData, forType: .tiff)

        let outcome = AgentAttachmentImageStore.extractPasteboardAttachments(
            from: pb,
            destinationDirectory: dir
        )
        guard case .attachOnly(let attachments) = outcome else {
            return XCTFail("Expected .attachOnly for pure clipboard image, got \(outcome)")
        }
        XCTAssertEqual(attachments.count, 1)
        let att = attachments[0]
        XCTAssertEqual(att.kind, .image)
        XCTAssertEqual(att.mimeType, "image/png")
        XCTAssertTrue(att.path?.hasPrefix(dir.path) == true)
        XCTAssertTrue((att.path ?? "").hasSuffix(".png"))
        XCTAssertGreaterThan(att.byteSize, 0)
        XCTAssertNotNil(att.path.flatMap { NSImage(contentsOfFile: $0) })
    }

    func testFinderCopiedImageURLUsesRealFileWhileNonImageFileSkipsFinderIconTIFF() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let srcImg = dir.appendingPathComponent("diagram.png")
        try makeSamplePNGData(width: 64, height: 48).write(to: srcImg)

        let srcCode = dir.appendingPathComponent("Sample.swift")
        try "struct Sample {}\n".write(to: srcCode, atomically: true, encoding: .utf8)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Finder copied an image file AND attached an icon TIFF on the pasteboard: must keep real filename/image
        pb.clearContents()
        pb.writeObjects([srcImg as NSURL])
        pb.setData(try makeSamplePNGData(width: 8, height: 8), forType: .tiff)

        let imgOutcome = AgentAttachmentImageStore.extractPasteboardAttachments(
            from: pb,
            destinationDirectory: dir.appendingPathComponent("store", isDirectory: true)
        )
        guard case .attachOnly(let items) = imgOutcome else {
            return XCTFail("Expected .attachOnly for copied image URL")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].kind, .image)
        XCTAssertEqual(items[0].name, "diagram.png")
        XCTAssertEqual(NSImage(contentsOfFile: items[0].path ?? "")?.size.width, 64)

        // 2. Finder copied a `.swift` file + Finder icon TIFF: must attach `.file`, never mistake TIFF icon for `.image`
        pb.clearContents()
        pb.writeObjects([srcCode as NSURL])
        pb.setData(try makeSamplePNGData(width: 8, height: 8), forType: .tiff)

        let codeOutcome = AgentAttachmentImageStore.extractPasteboardAttachments(
            from: pb,
            destinationDirectory: dir.appendingPathComponent("store2", isDirectory: true)
        )
        XCTAssertTrue(codeOutcome.attachments.allSatisfy { $0.kind != .image })
        XCTAssertEqual(codeOutcome.attachments.first?.kind, .file)
        XCTAssertEqual(codeOutcome.attachments.first?.name, "Sample.swift")
    }

    func testLightboxTargetClampsInitialIndexSafely() {
        let a = ChatAttachment(kind: .image, name: "a.png", path: "/tmp/a.png")
        let b = ChatAttachment(kind: .image, name: "b.png", path: "/tmp/b.png")
        XCTAssertEqual(AgentImageLightboxTarget(attachments: [a, b], initialIndex: -2).clampedInitialIndex, 0)
        XCTAssertEqual(AgentImageLightboxTarget(attachments: [a, b], initialIndex: 1).clampedInitialIndex, 1)
        XCTAssertEqual(AgentImageLightboxTarget(attachments: [a, b], initialIndex: 99).clampedInitialIndex, 1)
        XCTAssertEqual(AgentImageLightboxTarget(attachments: [], initialIndex: 3).clampedInitialIndex, 0)
    }

    func testClaudeMakeUserInputFrameEmbedsImageBase64ContentBlock() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("shot.png")
        try makeSamplePNGData(width: 20, height: 20).write(to: imgURL)
        let att = ChatAttachment(kind: .image, name: "shot.png", path: imgURL.path, mimeType: "image/png", byteSize: 100)

        let frame = ClaudeDriver.makeUserInputFrame(prompt: "inspect this", sessionID: "s1", attachments: [att])
        let content = frame["message"]?["content"]?.arrayValue ?? []
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"]?.stringValue, "text")
        XCTAssertEqual(content[1]["type"]?.stringValue, "image")
        XCTAssertEqual(content[1]["source"]?["media_type"]?.stringValue, "image/png")
        XCTAssertFalse((content[1]["source"]?["data"]?.stringValue ?? "").isEmpty)
    }

    func testCanExtractAttachmentsPreChecksWithoutWritingFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Pure text clipboard -> false
        pb.clearContents()
        pb.setString("plain text", forType: .string)
        XCTAssertFalse(AgentAttachmentImageStore.canExtractAttachments(from: pb))

        // PNG clipboard -> true, and writes nothing to storeDir
        pb.clearContents()
        pb.setData(try makeSamplePNGData(width: 16, height: 16), forType: .png)
        XCTAssertTrue(AgentAttachmentImageStore.canExtractAttachments(from: pb))
        let existing = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)
        XCTAssertTrue(existing.isEmpty)
    }

    @MainActor
    func testComposerEditorAllowsPasteForPureImageAndObjectReplacementClipboard() throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isEditable = true

        // Pure image clipboard without plain text must enable paste even when isRichText == false
        pb.clearContents()
        pb.setData(try makeSamplePNGData(width: 24, height: 24), forType: .png)
        XCTAssertTrue(textView.canPaste(from: pb))

        // Rich-text single-image copy containing U+FFFC attachment placeholder must still attach
        XCTAssertEqual(
            AgentAttachmentImageStore.shouldAttachRawPasteboardImage(
                plainText: "\u{fffc}",
                html: nil,
                hasRichText: true,
                hasTabularText: false,
                hasURL: false
            ),
            .attachOnly
        )
    }
}
