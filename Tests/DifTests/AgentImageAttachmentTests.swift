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

    @MainActor
    func testComposerSelectAllCutCopyPasteAndUndoPreservesImagesAndText() throws {
        _ = NSApplication.shared
        let sourceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-composer-cut-src-\(UUID().uuidString)", isDirectory: true)
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-composer-cut-dst-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let imgURL = sourceDir.appendingPathComponent("diagram.png")
        try makeSamplePNGData(width: 24, height: 18).write(to: imgURL)
        let persisted = AgentAttachmentImageStore.persistFileURLAttachments([imgURL], storageDirectory: sourceDir)
        XCTAssertEqual(persisted.count, 1)

        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 280, height: 80))
        textView.allowsUndo = true
        var attachments = persisted
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.attachmentsProvider = { attachments }
        textView.onClearAttachmentsWithUndo = { tv in
            AlmaComposerAttachmentUndo.clearAllWithUndo(target: tv, undoManager: tv.undoManager, attachments: binding)
        }
        textView.onPasteAttachments = { outcome, tv in
            AlmaComposerAttachmentUndo.applyPasteOutcome(outcome, textView: tv, attachments: binding)
        }

        textView.setProgrammaticSerializedText("请分析这张架构图")
        // Partial selection should NOT include attachments
        textView.setSelectedRange(NSRange(location: 0, length: 2))
        XCTAssertFalse(textView.isEntireComposerSelectedForAttachments())

        // Select all -> Cut should copy BOTH text & image, clear BOTH, and support single-step Undo/Redo
        textView.selectAll(nil)
        XCTAssertTrue(textView.isEntireComposerSelectedForAttachments())

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        XCTAssertTrue(textView.performCut(to: pb))
        XCTAssertEqual(textView.string, "")
        XCTAssertTrue(attachments.isEmpty)
        XCTAssertEqual(pb.string(forType: .string), "请分析这张架构图")
        XCTAssertTrue(AgentAttachmentImageStore.canExtractAttachments(from: pb))

        // Undo restores BOTH text and original attachment
        textView.undoManager?.undo()
        XCTAssertEqual(textView.string, "请分析这张架构图")
        XCTAssertEqual(attachments.map(\.id), persisted.map(\.id))

        // Redo clears BOTH again
        textView.undoManager?.redo()
        XCTAssertEqual(textView.string, "")
        XCTAssertTrue(attachments.isEmpty)

        // Paste restores BOTH text and a new persisted image copy
        XCTAssertTrue(textView.performPaste(from: pb, destinationDirectory: destDir))
        XCTAssertEqual(textView.string, "请分析这张架构图")
        XCTAssertEqual(attachments.count, 1)
        XCTAssertEqual(attachments.first?.name, "diagram.png")
    }

    @MainActor
    func testComposerEmptyTextWithImageSelectAllCopyAndCut() throws {
        _ = NSApplication.shared
        let sourceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-composer-imgonly-src-\(UUID().uuidString)", isDirectory: true)
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-composer-imgonly-dst-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: destDir)
        }
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let imgURL = sourceDir.appendingPathComponent("only.png")
        try makeSamplePNGData(width: 20, height: 20).write(to: imgURL)
        let persisted = AgentAttachmentImageStore.persistFileURLAttachments([imgURL], storageDirectory: sourceDir)
        XCTAssertEqual(persisted.count, 1)

        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        textView.allowsUndo = true
        var attachments = persisted
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.attachmentsProvider = { attachments }
        textView.onClearAttachmentsWithUndo = { tv in
            AlmaComposerAttachmentUndo.clearAllWithUndo(target: tv, undoManager: tv.undoManager, attachments: binding)
        }
        textView.onPasteAttachments = { outcome, tv in
            AlmaComposerAttachmentUndo.applyPasteOutcome(outcome, textView: tv, attachments: binding)
        }

        XCTAssertFalse(textView.isEntireComposerSelectedForAttachments())
        textView.selectAll(nil)
        XCTAssertTrue(textView.isEntireComposerSelectedForAttachments())

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        XCTAssertTrue(textView.performCut(to: pb))
        XCTAssertTrue(attachments.isEmpty)
        XCTAssertTrue(AgentAttachmentImageStore.canExtractAttachments(from: pb))

        XCTAssertTrue(textView.performPaste(from: pb, destinationDirectory: destDir))
        XCTAssertEqual(textView.string, "")
        XCTAssertEqual(attachments.count, 1)
        XCTAssertEqual(attachments.first?.name, "only.png")
    }

    func testImageReferenceCodecRoundTripInterleavingAndCleanup() {
        let img1 = ChatAttachment(kind: .image, name: "first.png", path: "/tmp/first.png", mimeType: "image/png", byteSize: 10)
        let img2 = ChatAttachment(kind: .image, name: "second.png", path: "/tmp/second.png", mimeType: "image/png", byteSize: 20)
        let img3 = ChatAttachment(kind: .image, name: "third.png", path: "/tmp/third.png", mimeType: "image/png", byteSize: 30)

        let tok1 = ImageReferenceCodec.encodeToken(ImageReference(attachment: img1, index: 1))
        let tok2 = ImageReferenceCodec.encodeToken(ImageReference(attachment: img2, index: 2))
        let raw = "先看 \(tok1) 再对比 \(tok2) 和重复引用 \(tok1) 结束"

        XCTAssertTrue(ImageReferenceCodec.containsImageReferences(in: raw))
        XCTAssertEqual(
            ImageReferenceCodec.plainDisplayString(from: raw, attachments: [img1, img2]),
            "先看 [Image #1] 再对比 [Image #2] 和重复引用 [Image #1] 结束"
        )

        // Removing img1 should drop both inline tokens referencing img1 and keep img2
        let afterRemove = ImageReferenceCodec.removingReferences(for: [img1.id], from: raw)
        XCTAssertFalse(afterRemove.contains(img1.id.uuidString))
        XCTAssertTrue(afterRemove.contains(tok2))
        XCTAssertEqual(
            ImageReferenceCodec.plainDisplayString(from: afterRemove, attachments: [img2]),
            "先看 再对比 [Image #1] 和重复引用 结束"
        )

        // Remapping IDs preserves inline reference bindings when copied across sessions
        let copiedImg1 = ChatAttachment(kind: .image, name: "first.png", path: "/tmp/copy-first.png", mimeType: "image/png", byteSize: 10)
        let copiedImg2 = ChatAttachment(kind: .image, name: "second.png", path: "/tmp/copy-second.png", mimeType: "image/png", byteSize: 20)
        let remapped = ImageReferenceCodec.remappingAttachmentIDs(
            in: "Compare \(tok1) and \(tok2)",
            from: [img1, img2],
            to: [copiedImg1, copiedImg2]
        )
        let remappedRefs = ImageReferenceCodec.parseSegments(from: remapped).compactMap { seg -> UUID? in
            if case .image(let r) = seg { return r.attachmentID }
            return nil
        }
        XCTAssertEqual(remappedRefs, [copiedImg1.id, copiedImg2.id])

        // Interleaving: duplicate img1 emits binary attachment only once; unreferenced img3 appends at end
        let items = ImageReferenceCodec.buildInterleavedPromptItems(
            prompt: raw,
            attachments: [img1, img2, img3]
        )
        XCTAssertEqual(items, [
            .text("先看 [Image #1: first.png]"),
            .attachment(img1),
            .text(" 再对比 [Image #2: second.png]"),
            .attachment(img2),
            .text(" 和重复引用 [Image #1: first.png] 结束\n[Image #3: third.png]"),
            .attachment(img3),
        ])
    }

    @MainActor
    func testComposerTextWithImagePasteInsertsInlineReferencePillAndUndoesTogether() {
        _ = NSApplication.shared
        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 320, height: 80))
        textView.allowsUndo = true
        var attachments: [ChatAttachment] = []
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.attachmentsProvider = { attachments }
        textView.onPasteAttachments = { outcome, tv in
            AlmaComposerAttachmentUndo.applyPasteOutcome(outcome, textView: tv, attachments: binding)
        }

        // User types text first, then pastes img1
        textView.insertText("先看这里", replacementRange: NSRange(location: 0, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        let img1 = ChatAttachment(kind: .image, name: "a.png", path: "/tmp/a.png", mimeType: "image/png", byteSize: 64)
        XCTAssertTrue(textView.handleAttachmentOutcome(.attachOnly([img1])))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        let serialized1 = textView.serializedSessionText()
        XCTAssertTrue(serialized1.hasPrefix("先看这里 "))
        XCTAssertTrue(ImageReferenceCodec.containsImageReferences(in: serialized1))
        XCTAssertEqual(attachments.map(\.id), [img1.id])

        // Continue typing and paste img2
        let end1 = (textView.string as NSString).length
        textView.insertText("再对比", replacementRange: NSRange(location: end1, length: 0))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        let img2 = ChatAttachment(kind: .image, name: "b.png", path: "/tmp/b.png", mimeType: "image/png", byteSize: 64)
        XCTAssertTrue(textView.handleAttachmentOutcome(.attachOnly([img2])))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        XCTAssertEqual(attachments.map(\.id), [img1.id, img2.id])
        let serialized2 = textView.serializedSessionText()
        func imageIDs(in serialized: String) -> [UUID] {
            ImageReferenceCodec.parseSegments(from: serialized).compactMap { seg in
                if case .image(let r) = seg { return r.attachmentID }
                return nil
            }
        }
        XCTAssertEqual(imageIDs(in: serialized2), [img1.id, img2.id])

        // Single Undo removes img2 + its inline pill together while keeping img1 + text
        textView.undoManager?.undo()
        XCTAssertEqual(attachments.map(\.id), [img1.id])
        XCTAssertEqual(imageIDs(in: textView.serializedSessionText()), [img1.id])

        // Redo restores both together
        textView.undoManager?.redo()
        XCTAssertEqual(attachments.map(\.id), [img1.id, img2.id])
        XCTAssertEqual(imageIDs(in: textView.serializedSessionText()), [img1.id, img2.id])
    }

    @MainActor
    func testCodexSteeringWithImageWarningTriggersOnlyWhenCodexIsSteering() {
        let vm = AgentWorkspaceViewModel()
        vm.layoutMode = .detachedWindow

        let codexRunning = AgentThreadRecord(
            title: "Codex Thread",
            origin: .chat,
            modelSelection: ModelSelection(provider: .codex, modelID: "gpt-5"),
            isRunning: true
        )
        let img = ChatAttachment(kind: .image, name: "shot.png", path: "/tmp/shot.png", mimeType: "image/png", byteSize: 120)

        vm.threads = [codexRunning]
        vm.selectedThreadID = codexRunning.id
        vm.activeTurnSendPreference = .steer
        vm.warnIfCodexSteeringWithImages([img])
        XCTAssertNotNil(vm.standaloneToastMessage)

        // Switching to Queue should not warn
        vm.standaloneToastMessage = nil
        vm.activeTurnSendPreference = .queue
        vm.warnIfCodexSteeringWithImages([img])
        XCTAssertNil(vm.standaloneToastMessage)

        // Non-Codex provider in Steer mode should not warn
        var claudeRunning = codexRunning
        claudeRunning.modelSelection = ModelSelection(provider: .claude, modelID: "claude-sonnet-4-5")
        vm.threads = [claudeRunning]
        vm.activeTurnSendPreference = .steer
        vm.warnIfCodexSteeringWithImages([img])
        XCTAssertNil(vm.standaloneToastMessage)
    }

    @MainActor
    func testThumbnailCacheCostLimitsAndOffMainDecode() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let imgURL = dir.appendingPathComponent("sample-offmain.png")
        try makeSamplePNGData(width: 120, height: 80).write(to: imgURL)

        let cache = AgentImageThumbnailCache.shared
        cache.clearAll()
        XCTAssertEqual(cache.thumbTotalCostLimit, AgentImageThumbnailCache.thumbCostLimitBytes)
        XCTAssertEqual(cache.fullTotalCostLimit, AgentImageThumbnailCache.fullCostLimitBytes)
        XCTAssertEqual(cache.thumbTotalCostLimit, 64 * 1024 * 1024)
        XCTAssertEqual(cache.fullTotalCostLimit, 128 * 1024 * 1024)

        let thumb = await cache.loadThumbnail(for: imgURL.path, maxPixel: 96)
        XCTAssertNotNil(thumb)
        XCTAssertNotNil(cache.cachedThumbnail(for: imgURL.path, maxPixel: 96))

        let full = await cache.loadFullImage(for: imgURL.path)
        XCTAssertNotNil(full)
        XCTAssertNotNil(cache.cachedFullImage(for: imgURL.path))
        if let full {
            XCTAssertGreaterThanOrEqual(AgentImageThumbnailCache.estimatedBitmapBytes(for: full), 120 * 80 * 4)
        }
        cache.clearAll()
    }

    func testSHA256DeduplicationAndSafeOrphanCleanup() async throws {
        let sourceDir = try makeTempDir()
        let storageDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: storageDir)
        }

        let pngBytes = try makeSamplePNGData(width: 40, height: 30)
        let srcA = sourceDir.appendingPathComponent("copy-a.png")
        let srcB = sourceDir.appendingPathComponent("copy-b.png")
        try pngBytes.write(to: srcA)
        try pngBytes.write(to: srcB)

        let persistedA = AgentAttachmentImageStore.persistFileURLAttachments([srcA], storageDirectory: storageDir)
        let persistedB = AgentAttachmentImageStore.persistFileURLAttachments([srcB], storageDirectory: storageDir)
        XCTAssertEqual(persistedA.count, 1)
        XCTAssertEqual(persistedB.count, 1)
        let pathA = try XCTUnwrap(persistedA[0].path)
        let pathB = try XCTUnwrap(persistedB[0].path)
        XCTAssertEqual(pathA, pathB)
        XCTAssertNotEqual(persistedA[0].id, persistedB[0].id)
        XCTAssertTrue(URL(fileURLWithPath: pathA).lastPathComponent.hasPrefix("sha256-"))

        let filesAfterDedup = try FileManager.default.contentsOfDirectory(atPath: storageDir.path)
        XCTAssertEqual(filesAfterDedup.count, 1)

        // Add one stale unreferenced file (48h old) and one recent unreferenced file (1h old).
        let now = Date()
        let staleOrphan = storageDir.appendingPathComponent("sha256-stale-orphan.png")
        let recentOrphan = storageDir.appendingPathComponent("sha256-recent-orphan.png")
        try pngBytes.write(to: staleOrphan)
        try pngBytes.write(to: recentOrphan)
        let staleDate = now.addingTimeInterval(-48 * 3600)
        let recentDate = now.addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.creationDate: staleDate, .modificationDate: staleDate],
            ofItemAtPath: staleOrphan.path
        )
        try FileManager.default.setAttributes(
            [.creationDate: recentDate, .modificationDate: recentDate],
            ofItemAtPath: recentOrphan.path
        )
        // Also backdate the referenced file to ensure referencedPaths always wins over age.
        try FileManager.default.setAttributes(
            [.creationDate: staleDate, .modificationDate: staleDate],
            ofItemAtPath: pathA
        )

        let removed = await AgentAttachmentImageStore.cleanupOrphanedAttachments(
            in: storageDir,
            referencedPaths: [pathA],
            graceInterval: 24 * 3600,
            now: now
        )
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleOrphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentOrphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pathA))
    }

    @MainActor
    func testAppendWithUndoDuplicatePasteDoesNotRemoveExistingAttachment() {
        let target = NSObject()
        let undoManager = UndoManager()
        let existing = ChatAttachment(kind: .image, name: "keep.png", path: "/tmp/keep.png", mimeType: "image/png", byteSize: 42)
        let added = ChatAttachment(kind: .image, name: "new.png", path: "/tmp/new.png", mimeType: "image/png", byteSize: 64)
        var attachments: [ChatAttachment] = [existing]
        let binding = Binding(get: { attachments }, set: { attachments = $0 })

        // Re-appending an already-present attachment together with a fresh one must only undo the fresh item.
        undoManager.beginUndoGrouping()
        AlmaComposerAttachmentUndo.appendWithUndo(
            [existing, added],
            target: target,
            undoManager: undoManager,
            attachments: binding
        )
        undoManager.endUndoGrouping()
        XCTAssertEqual(attachments.map(\.id), [existing.id, added.id])

        undoManager.undo()
        XCTAssertEqual(attachments.map(\.id), [existing.id])

        undoManager.redo()
        XCTAssertEqual(attachments.map(\.id), [existing.id, added.id])

        // Appending only duplicate items must not push a no-op undo action.
        undoManager.removeAllActions()
        AlmaComposerAttachmentUndo.appendWithUndo(
            [existing],
            target: target,
            undoManager: undoManager,
            attachments: binding
        )
        XCTAssertFalse(undoManager.canUndo)
    }

    @MainActor
    func testEmptyTextSelectAllDeleteRemovesAttachmentsWithUndo() {
        _ = NSApplication.shared
        let textView = AlmaComposerEditor.TextView(frame: NSRect(x: 0, y: 0, width: 240, height: 80))
        textView.allowsUndo = true
        let img1 = ChatAttachment(kind: .image, name: "a.png", path: "/tmp/a.png", mimeType: "image/png", byteSize: 10)
        let img2 = ChatAttachment(kind: .image, name: "b.png", path: "/tmp/b.png", mimeType: "image/png", byteSize: 20)
        var attachments = [img1, img2]
        let binding = Binding(get: { attachments }, set: { attachments = $0 })
        textView.attachmentsProvider = { attachments }
        textView.onClearAttachmentsWithUndo = { tv in
            AlmaComposerAttachmentUndo.clearAllWithUndo(target: tv, undoManager: tv.undoManager, attachments: binding)
        }

        textView.selectAll(nil)
        XCTAssertTrue(textView.isEntireComposerSelectedForAttachments())

        textView.deleteBackward(nil)
        XCTAssertTrue(attachments.isEmpty)
        XCTAssertFalse(textView.isEntireComposerSelectedForAttachments())

        textView.undoManager?.undo()
        XCTAssertEqual(attachments.map(\.id), [img1.id, img2.id])
    }

    @MainActor
    func testModalOverlayKeyControllerZeroRetainCycleAndMonitorCleanup() {
        _ = NSApplication.shared
        weak var weakController: ModalOverlayKeyController?
        do {
            let controller = ModalOverlayKeyController()
            weakController = controller
            controller.onKeyDown = { _ in false }
            controller.installMonitorIfNeeded()
            XCTAssertTrue(controller.isMonitorInstalled)
        }
        // Releasing the controller must not be retained by the NSEvent local monitor closure.
        XCTAssertNil(weakController)
    }

    @MainActor
    func testEntityIconRenderScaleAndMonogramCache() {
        let first = EntityIconUtils.monogramNSImage(label: "DiffCode", seed: "seed-scale-test", pointSize: 16)
        let second = EntityIconUtils.monogramNSImage(label: "DiffCode", seed: "seed-scale-test", pointSize: 16)
        XCTAssertTrue(first === second)
        if let rep = first.representations.first {
            // Bounded to <= 2x backing scale instead of fixed 4x rasterization.
            XCTAssertLessThanOrEqual(rep.pixelsWide, 32)
            XCTAssertLessThanOrEqual(rep.pixelsHigh, 32)
        }
    }
}
