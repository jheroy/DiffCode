import AppKit
import XCTest
@testable import DifKit

final class PTYTests: XCTestCase {
    private let size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)

    private func spawn(_ script: String) throws -> PTYProcess {
        try XCTUnwrap(PTYProcess.spawn(executable: "/bin/sh", arguments: ["sh", "-c", script],
                                       environment: ["PATH=/usr/bin:/bin", "TERM=xterm-256color"],
                                       directory: NSTemporaryDirectory(), size: size))
    }

    /// Output is handed over on the main queue, so waiting means letting the run loop turn.
    private func spin(timeout: TimeInterval = 10, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// Waits for the child and returns its exit status, or nil if it was killed or never finished.
    private func exitStatus(of pid: pid_t) -> Int32? {
        var status: Int32 = 0
        var reaped = false
        spin { reaped = waitpid(pid, &status, WNOHANG) == pid; return reaped }
        guard reaped, status & 0x7F == 0 else { return nil }
        return (status >> 8) & 0xFF
    }

    func testTheProgramRunsOnItsOwnTerminalOfTheGivenSize() throws {
        let pty = try spawn("tty; stty size; pwd; printf done")
        var output = [UInt8]()
        pty.onData = { output.append(contentsOf: $0) }
        spin { String(decoding: output, as: UTF8.self).contains("done") }
        XCTAssertEqual(exitStatus(of: pty.pid), 0)
        let lines = String(decoding: output, as: UTF8.self).components(separatedBy: "\r\n")
        XCTAssertTrue(lines.first?.hasPrefix("/dev/ttys") ?? false, "\(lines)")
        XCTAssertEqual(lines.dropFirst().first, "24 80")
        XCTAssertEqual(lines.dropFirst(2).first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path)
        pty.close()
    }

    func testTypedInputReachesTheProgramAndResizingIsSeenByIt() throws {
        let pty = try spawn("read line; echo \"got:$line\"; stty size")
        var output = [UInt8]()
        pty.onData = { output.append(contentsOf: $0) }
        pty.resize(winsize(ws_row: 40, ws_col: 132, ws_xpixel: 0, ws_ypixel: 0))
        pty.write(Array("ping\n".utf8)[...])
        spin { String(decoding: output, as: UTF8.self).contains("40 132") }
        let text = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(text.contains("got:ping"), text)
        XCTAssertTrue(text.contains("40 132"), text)
        XCTAssertEqual(exitStatus(of: pty.pid), 0)
        pty.close()
    }

    func testAFloodOfOutputArrivesWholeAndInOrder() throws {
        let last = 200_000
        let pty = try spawn("seq 1 \(last)")
        var count = 0
        var largest = 0
        var tail = [UInt8]()
        pty.onData = { bytes in
            count += bytes.count
            largest = max(largest, bytes.count)
            tail = Array((tail + bytes).suffix(32))
        }
        // Each number is followed by CR LF, as the terminal's line discipline writes a newline.
        let expected = (1...last).reduce(0) { $0 + String($1).count + 2 }
        spin(timeout: 30) { count >= expected }
        XCTAssertEqual(count, expected)
        XCTAssertTrue(String(decoding: tail, as: UTF8.self).hasSuffix("\r\n199999\r\n200000\r\n"))
        // Reading pauses while the main thread is behind, so no batch grows past the bound.
        XCTAssertLessThanOrEqual(largest, PTYProcess.highWater + PTYProcess.readSize)
        XCTAssertEqual(exitStatus(of: pty.pid), 0)
        pty.close()
    }

    func testAProgramThatCannotBeRunExitsWith127() throws {
        let pty = try XCTUnwrap(PTYProcess.spawn(executable: "/nonexistent/shell", arguments: ["-shell"],
                                                 environment: [], directory: "/", size: size))
        XCTAssertEqual(exitStatus(of: pty.pid), 127)
        pty.close()
    }

    func testTheProgramInheritsNothingTheAppHasOpen() throws {
        // A pipe as `Process` makes them: not close-on-exec. If the child kept the writing end,
        // the reading end would never see end-of-file while the child lives.
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        defer { Darwin.close(ends[0]) }
        let pty = try spawn("sleep 30")
        Darwin.close(ends[1])
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        // The child closes its copy a moment after the fork, before it becomes `sh`.
        var byte: UInt8 = 0
        var result = -1
        spin(timeout: 5) { result = read(ends[0], &byte, 1); return result == 0 }
        XCTAssertEqual(result, 0, "end-of-file expected; errno \(errno)")
        // Closing the terminal hangs up on the program.
        XCTAssertNotNil(pty.foregroundGroup)
        pty.close()
        XCTAssertNil(pty.foregroundGroup)
        XCTAssertNil(exitStatus(of: pty.pid), "sleep should have been killed by the hang-up")
    }

    func testClosingStopsDelivery() throws {
        let pty = try spawn("sleep 0.2; echo late; sleep 30")
        var output = [UInt8]()
        pty.onData = { output.append(contentsOf: $0) }
        pty.close()
        pty.close() // harmless twice
        pty.write(Array("ignored\n".utf8)[...])
        spin(timeout: 0.6) { false }
        XCTAssertTrue(output.isEmpty)
        kill(pty.pid, SIGKILL)
        XCTAssertNil(exitStatus(of: pty.pid))
    }

    @MainActor
    func testTerminalBackingLayerMatchesDisplayScale() throws {
        let view = DifTerminalView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let layer = try XCTUnwrap(view.layer)
        let expectedInitial = NSScreen.main?.backingScaleFactor ?? 2
        XCTAssertEqual(layer.contentsScale, expectedInitial)
        XCTAssertEqual(layer.contentsFormat, .RGBA8Uint)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
        window.contentView = host
        host.addSubview(view)

        XCTAssertEqual(layer.contentsScale, window.backingScaleFactor)

        // Simulate stale scale (e.g. moving across displays) and verify backing properties resync it.
        layer.contentsScale = 1
        view.viewDidChangeBackingProperties()
        XCTAssertEqual(layer.contentsScale, window.backingScaleFactor)

        view.removeFromSuperview()
        window.close()
    }

    @MainActor
    func testTerminalContainerLaysOutOnIntegerPointBounds() {
        let session = TerminalSession(
            projectID: UUID(),
            directory: URL(fileURLWithPath: NSTemporaryDirectory()),
            fontSize: 12,
            fontFamily: nil
        )
        let container = TerminalContainerView(session: session)
        container.frame = NSRect(x: 0, y: 0, width: 400.7, height: 200.3)
        container.layoutSubtreeIfNeeded()

        let frame = session.view.frame
        XCTAssertEqual(frame.origin.x, floor(frame.origin.x))
        XCTAssertEqual(frame.origin.y, floor(frame.origin.y))
        XCTAssertEqual(frame.width, floor(frame.width))
        XCTAssertEqual(frame.height, floor(frame.height))
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
    }

    func testShellIntegrationParsesOscPayloadsAndConfiguresShellEnv() throws {
        XCTAssertEqual(ShellIntegration.parseOscPayload(Array("start".utf8)[...]), .started)
        XCTAssertEqual(ShellIntegration.parseOscPayload(Array("done".utf8)[...]), .finished(exitCode: 0))
        XCTAssertEqual(ShellIntegration.parseOscPayload(Array("done;0".utf8)[...]), .finished(exitCode: 0))
        XCTAssertEqual(ShellIntegration.parseOscPayload(Array("done;2".utf8)[...]), .finished(exitCode: 2))
        XCTAssertNil(ShellIntegration.parseOscPayload(Array("unknown".utf8)[...]))
        XCTAssertNil(ShellIntegration.parseOscPayload(Array("done;abc".utf8)[...]))

        var zshEnv = ["ZDOTDIR": "/tmp/user-zsh"]
        ShellIntegration.configureEnvironment(&zshEnv, shellPath: "/bin/zsh")
        XCTAssertEqual(zshEnv["_DIF_ORIG_ZDOTDIR"], "/tmp/user-zsh")
        let zshDir = try XCTUnwrap(zshEnv["ZDOTDIR"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: (zshDir as NSString).appendingPathComponent(".zshrc")))

        var bashEnv: [String: String] = [:]
        ShellIntegration.configureEnvironment(&bashEnv, shellPath: "/bin/bash")
        XCTAssertTrue(bashEnv["PROMPT_COMMAND"]?.contains("7733;done;") == true)

        XCTAssertEqual(TerminalCompletionStatus.from(exitCode: 0), .succeeded)
        XCTAssertEqual(TerminalCompletionStatus.from(exitCode: 1), .failed)
        XCTAssertEqual(TerminalCompletionStatus.merged(.succeeded, .failed), .failed)
        XCTAssertEqual(TerminalCompletionStatus.merged(.succeeded, nil), .succeeded)
    }

    @MainActor
    func testBackgroundTerminalCompletionBadgeTransitionsAndAutoClear() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("dif-term-badge-\(UUID().uuidString)", isDirectory: true)
        let dirA = base.appendingPathComponent("proj-a", isDirectory: true)
        let dirB = base.appendingPathComponent("proj-b", isDirectory: true)
        try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let store = AppStore.shared
        let prevProjects = store.projects
        let prevSelectedID = store.selectedProjectID
        let prevAgentVisible = store.agentPaneVisible
        let prevWorktreeStates = store.worktreeStates

        let projA = Project(url: dirA)
        let projB = Project(url: dirB)
        projA.hasLoaded = true
        projB.hasLoaded = true

        defer {
            store.terminals.removeAll(for: projA)
            store.terminals.removeAll(for: projB)
            store.worktreeStates = prevWorktreeStates
            store.projects = prevProjects
            store.suppressAgentSwitchReconcile = true
            store.selectedProjectID = prevSelectedID
            store.suppressAgentSwitchReconcile = false
            store.agentPaneVisible = prevAgentVisible
        }

        store.worktreeStates = [:]
        store.projects = [projA, projB]
        store.agentPaneVisible = false
        store.select(projA)

        // Open terminal in projA while projA is in foreground.
        let sessionA = try XCTUnwrap(store.terminals.open(in: projA, directory: dirA))
        XCTAssertTrue(store.terminals.isSessionInForeground(sessionA))

        // Foreground completion must not show a badge.
        sessionA.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;0\u{07}")
        XCTAssertNil(store.terminals.completionStatus(for: projA))
        sessionA.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;1\u{07}")
        XCTAssertNil(store.terminals.completionStatus(for: projA))

        // Switch to projB -> projA is now in background.
        store.select(projB)
        XCTAssertFalse(store.terminals.isSessionInForeground(sessionA))

        // Background success -> green (.succeeded).
        sessionA.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;0\u{07}")
        XCTAssertEqual(store.terminals.completionStatus(for: projA), .succeeded)

        // Clicking/switching back to projA automatically clears the badge.
        store.select(projA)
        XCTAssertNil(store.terminals.completionStatus(for: projA))

        // Switch back to projB, then background failure -> red (.failed).
        store.select(projB)
        sessionA.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;2\u{07}")
        XCTAssertEqual(store.terminals.completionStatus(for: projA), .failed)

        // Even if a second session in projA succeeds in background, failure takes precedence.
        let sessionA2 = try XCTUnwrap(store.terminals.open(in: projA, directory: dirA))
        sessionA2.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;0\u{07}")
        XCTAssertEqual(store.terminals.completionStatus(for: projA), .failed)

        // Clicking projA clears all badges for projA.
        store.select(projA)
        XCTAssertNil(store.terminals.completionStatus(for: projA))

        // Hiding terminal panel on active projA puts it in background; completion sets badge until re-selected or opened.
        store.terminals.hide()
        XCTAssertFalse(store.terminals.isSessionInForeground(sessionA))
        sessionA.view.feed(text: "\u{1B}]7733;start\u{07}\u{1B}]7733;done;0\u{07}")
        XCTAssertEqual(store.terminals.completionStatus(for: projA), .succeeded)
        store.select(projA)
        XCTAssertNil(store.terminals.completionStatus(for: projA))

        // Natural shell exit in background preserves failure status until project is clicked.
        store.select(projB)
        store.terminals.sessionEnded(sessionA, exitCompletion: .failed)
        XCTAssertEqual(store.terminals.completionStatus(for: projA), .failed)
        store.select(projA)
        XCTAssertNil(store.terminals.completionStatus(for: projA))
    }
}
