import AppKit
import SwiftUI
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

    @MainActor
    func testCopyUserMessageWithImagesRestoresTextAndAllImagesIntoNewSession() throws {
        let sourceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-copy-src-\(UUID().uuidString)", isDirectory: true)
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-copy-dst-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let img1URL = sourceDir.appendingPathComponent("shot-1.png")
        let img2URL = sourceDir.appendingPathComponent("shot-2.png")
        try makeSamplePNGData(width: 24, height: 16).write(to: img1URL)
        try makeSamplePNGData(width: 32, height: 20).write(to: img2URL)

        let origAttachments = AgentAttachmentImageStore.persistFileURLAttachments([img1URL, img2URL], storageDirectory: sourceDir)
        XCTAssertEqual(origAttachments.count, 2)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // 1. Text + multi-image copy -> restores both attachments AND leaves text for paste
        AgentSnapshotClipboard.copyUserMessage(
            text: "请对比这两张截图",
            attachments: origAttachments,
            pasteboard: pb
        )
        XCTAssertTrue(AgentAttachmentImageStore.canExtractAttachments(from: pb))
        XCTAssertEqual(pb.string(forType: .string), "请对比这两张截图")

        let outcome = AgentAttachmentImageStore.extractPasteboardAttachments(from: pb, destinationDirectory: destDir)
        guard case .attachAlongWithText(let restored) = outcome else {
            return XCTFail("Expected .attachAlongWithText, got \(outcome)")
        }
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored.map(\.name), ["shot-1.png", "shot-2.png"])
        XCTAssertNotEqual(restored[0].id, origAttachments[0].id)
        XCTAssertNotEqual(restored[1].id, origAttachments[1].id)
        for att in restored {
            XCTAssertNotNil(att.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: att.path!))
            XCTAssertTrue(att.path!.hasPrefix(destDir.path))
        }

        // 2. Pure image-only user message -> .attachOnly restoring all images
        AgentSnapshotClipboard.copyUserMessage(
            text: "",
            attachments: origAttachments,
            pasteboard: pb
        )
        let imageOnlyOutcome = AgentAttachmentImageStore.extractPasteboardAttachments(from: pb, destinationDirectory: destDir)
        guard case .attachOnly(let restoredOnly) = imageOnlyOutcome else {
            return XCTFail("Expected .attachOnly for image-only user message, got \(imageOnlyOutcome)")
        }
        XCTAssertEqual(restoredOnly.count, 2)
    }

    @MainActor
    func testUndoIsolatedTextViewDoesNotLeakIntoWindowUndoManager() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let other = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 160, height: 80))
        other.allowsUndo = true
        window.contentView?.addSubview(other)

        autoreleasepool {
            let transient = SearchFieldEditor(frame: NSRect(x: 0, y: 0, width: 160, height: 40))
            transient.allowsUndo = true
            window.contentView?.addSubview(transient)
            window.makeFirstResponder(transient)
            if transient.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "query") {
                transient.replaceCharacters(in: NSRange(location: 0, length: 0), with: "query")
                transient.didChangeText()
            }
            transient.breakUndoCoalescing()
            XCTAssertTrue(transient.undoManager !== window.undoManager)
            XCTAssertTrue(transient.undoManager?.canUndo ?? false)

            window.makeFirstResponder(other)
            transient.removeFromSuperview()
        }

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        XCTAssertFalse(window.undoManager?.canUndo ?? false)
        XCTAssertFalse(other.undoManager?.canUndo ?? false)

        if other.shouldChangeText(in: NSRange(location: 0, length: 0), replacementString: "draft") {
            other.replaceCharacters(in: NSRange(location: 0, length: 0), with: "draft")
            other.didChangeText()
        }
        XCTAssertTrue(other.undoManager?.canUndo ?? false)
        other.setProgrammaticString("")
        XCTAssertFalse(other.undoManager?.canUndo ?? false)
    }

    @MainActor
    func testComposerImageOnlyPasteUndoAndRedo() {
        _ = NSApplication.shared
        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        textView.allowsUndo = true
        var attachments: [ChatAttachment] = []
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.onPasteAttachments = { outcome, tv in
            AlmaComposerAttachmentUndo.applyPasteOutcome(outcome, textView: tv, attachments: binding)
        }

        let shot = ChatAttachment(kind: .image, name: "shot.png", path: "/tmp/shot.png", mimeType: "image/png", byteSize: 128)
        let consumed = textView.handleAttachmentOutcome(.attachOnly([shot]))
        XCTAssertTrue(consumed)
        XCTAssertEqual(attachments.map(\.id), [shot.id])
        XCTAssertTrue(textView.undoManager?.canUndo ?? false)

        textView.undoManager?.undo()
        XCTAssertTrue(attachments.isEmpty)
        XCTAssertTrue(textView.undoManager?.canRedo ?? false)

        textView.undoManager?.redo()
        XCTAssertEqual(attachments.map(\.id), [shot.id])
    }

    @MainActor
    func testComposerMixedImageAndTextPasteUndoAndRedoTogether() {
        _ = NSApplication.shared
        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        textView.allowsUndo = true
        var attachments: [ChatAttachment] = []
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.onPasteAttachments = { outcome, tv in
            AlmaComposerAttachmentUndo.applyPasteOutcome(outcome, textView: tv, attachments: binding)
        }

        // Event 1: type initial prose
        textView.insertText("前缀 ", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        // Event 2: paste mixed image + text
        let img1 = ChatAttachment(kind: .image, name: "a.png", path: "/tmp/a.png", mimeType: "image/png", byteSize: 64)
        let img2 = ChatAttachment(kind: .image, name: "b.png", path: "/tmp/b.png", mimeType: "image/png", byteSize: 64)
        textView.handleAttachmentOutcome(.attachAlongWithText([img1, img2])) {
            let end = (textView.string as NSString).length
            let range = NSRange(location: end, length: 0)
            if textView.shouldChangeText(in: range, replacementString: "请看截图") {
                textView.replaceCharacters(in: range, with: "请看截图")
                textView.didChangeText()
            }
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        XCTAssertEqual(textView.string, "前缀 请看截图")
        XCTAssertEqual(attachments.map(\.id), [img1.id, img2.id])

        // Single Undo removes BOTH the pasted text and pasted images while keeping prior typed prose
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "前缀 ")
        XCTAssertTrue(attachments.isEmpty)

        // Single Redo restores BOTH together
        textView.undoManager?.redo()
        XCTAssertEqual(textView.string, "前缀 请看截图")
        XCTAssertEqual(attachments.map(\.id), [img1.id, img2.id])

        // Manual removal before Undo remains safe and idempotent
        attachments.removeAll { $0.id == img1.id }
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "前缀 ")
        XCTAssertTrue(attachments.isEmpty)
    }
}
