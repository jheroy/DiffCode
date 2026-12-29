import AppKit
import Darwin
import Observation
import SwiftTerm

// MARK: - Shell helpers

enum Shell {
    /// The user's login shell, as the account database has it (a GUI app's `$SHELL` can be missing or stale).
    static let path: String = {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let candidate = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        if let shell = ProcessInfo.processInfo.environment["SHELL"], FileManager.default.isExecutableFile(atPath: shell) { return shell }
        return "/bin/zsh"
    }()

    static var name: String { (path as NSString).lastPathComponent }

    /// Quotes `text` so a POSIX shell reads it back as one word. Plain paths are left as they are.
    static func quote(_ text: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-+@:,%=")
        if !text.isEmpty, text.unicodeScalars.allSatisfy(safe.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The environment a terminal starts with: the app's own, described as an xterm, with UTF-8 guaranteed.
    static func environment(directory: String, includeShellIntegration: Bool = false) -> [String] {
        var env = AppEnvironment.childEnvironment
        for key in env.keys where key.hasPrefix("DIF_") || key == "TERM_SESSION_ID" || key == "OLDPWD" { env[key] = nil }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = appName
        env["TERM_PROGRAM_VERSION"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        env["SHELL"] = path
        env["PWD"] = directory
        // Launched from Finder there is no locale at all, and without one CJK text turns into question marks.
        if env["LANG"] == nil, env["LC_ALL"] == nil, env["LC_CTYPE"] == nil {
            env["LANG"] = defaultLocale()
        }
        if includeShellIntegration {
            ShellIntegration.configureEnvironment(&env, shellPath: path)
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private static func defaultLocale() -> String {
        let locale = Locale.current
        if let language = locale.language.languageCode?.identifier, let region = locale.region?.identifier {
            let candidate = "\(language)_\(region).UTF-8"
            if FileManager.default.fileExists(atPath: "/usr/share/locale/\(candidate)") { return candidate }
        }
        return "en_US.UTF-8"
    }
}

// MARK: - Completion & Shell Integration

/// Outcome of a terminal command or exited shell recorded while its project was in the background.
enum TerminalCompletionStatus: Equatable, Sendable {
    case succeeded
    case failed

    static func from(exitCode: Int32) -> Self {
        exitCode == 0 ? .succeeded : .failed
    }

    static func fromWaitStatus(_ status: Int32) -> Self {
        if (status & 0x7F) == 0 {
            let code = (status >> 8) & 0xFF
            return code == 0 ? .succeeded : .failed
        }
        return .failed
    }

    /// Combines two statuses so any failure stays visible over a separate success.
    static func merged(_ lhs: Self?, _ rhs: Self?) -> Self? {
        switch (lhs, rhs) {
        case (.failed, _), (_, .failed): return .failed
        case (.succeeded, _), (_, .succeeded): return .succeeded
        case (nil, nil): return nil
        }
    }
}

/// Lightweight, non-intrusive shell hooks that report command start and exit status via a private OSC code.
enum ShellIntegration {
    static let oscCode = 7733

    enum CommandEvent: Equatable, Sendable {
        case started
        case finished(exitCode: Int32)
    }

    private static let integrationLock = NSLock()

    static func parseOscPayload(_ data: ArraySlice<UInt8>) -> CommandEvent? {
        guard let text = String(bytes: data, encoding: .utf8), !text.isEmpty else { return nil }
        if text == "start" { return .started }
        if text == "done" { return .finished(exitCode: 0) }
        if text.hasPrefix("done;") {
            let rawCode = text.dropFirst(5)
            guard let code = Int32(rawCode) else { return nil }
            return .finished(exitCode: code)
        }
        return nil
    }

    static func configureEnvironment(_ env: inout [String: String], shellPath: String) {
        let shellName = (shellPath as NSString).lastPathComponent
        switch shellName {
        case "zsh":
            guard let dir = ensureZshIntegrationDirectory() else { return }
            if let existing = env["ZDOTDIR"], !existing.isEmpty, existing != dir.path {
                env["_DIF_ORIG_ZDOTDIR"] = existing
            } else {
                env.removeValue(forKey: "_DIF_ORIG_ZDOTDIR")
            }
            env["ZDOTDIR"] = dir.path
        case "bash":
            let existing = env["PROMPT_COMMAND"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !existing.isEmpty {
                env["_DIF_ORIG_PROMPT_COMMAND"] = existing
                env["PROMPT_COMMAND"] = #"__dif_pc() { local rc=$?; if [ -n "${__dif_cmd:-}" ]; then __dif_cmd=""; printf '\e]7733;done;%s\a' "$rc"; fi; (exit $rc); eval "$_DIF_ORIG_PROMPT_COMMAND"; }; PROMPT_COMMAND=__dif_pc; trap 'if [ "$BASH_COMMAND" != "__dif_pc" ] && [ -z "${__dif_cmd:-}" ]; then __dif_cmd=1; printf "\e]7733;start\a"; fi' DEBUG"#
            } else {
                env["PROMPT_COMMAND"] = #"__dif_pc() { local rc=$?; if [ -n "${__dif_cmd:-}" ]; then __dif_cmd=""; printf '\e]7733;done;%s\a' "$rc"; fi; }; PROMPT_COMMAND=__dif_pc; trap 'if [ "$BASH_COMMAND" != "__dif_pc" ] && [ -z "${__dif_cmd:-}" ]; then __dif_cmd=1; printf "\e]7733;start\a"; fi' DEBUG"#
            }
        case "fish":
            guard let dir = ensureFishDataDirectory() else { return }
            let existing = env["XDG_DATA_DIRS"] ?? "/opt/homebrew/share:/usr/local/share:/usr/share"
            let parts = existing.split(separator: ":").map(String.init)
            if !parts.contains(dir.path) {
                env["XDG_DATA_DIRS"] = ([dir.path] + parts).joined(separator: ":")
            }
        default:
            break
        }
    }

    private static func ensureZshIntegrationDirectory() -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-shell-integration/zsh", isDirectory: true)
        let files: [String: String] = [
            ".zshenv": #"""
_dif_zdotdir="$ZDOTDIR"
if [[ -n "${_DIF_ORIG_ZDOTDIR+x}" ]]; then
    export ZDOTDIR="$_DIF_ORIG_ZDOTDIR"
    [[ -f "$ZDOTDIR/.zshenv" ]] && builtin source "$ZDOTDIR/.zshenv"
else
    unset ZDOTDIR
    [[ -f "$HOME/.zshenv" ]] && builtin source "$HOME/.zshenv"
fi
if [[ -n "${ZDOTDIR+x}" ]]; then
    [[ "$ZDOTDIR" != "$_dif_zdotdir" ]] && _DIF_ORIG_ZDOTDIR="$ZDOTDIR"
else
    unset _DIF_ORIG_ZDOTDIR
fi
export ZDOTDIR="$_dif_zdotdir"
"""#,
            ".zprofile": #"""
if [[ -n "${_DIF_ORIG_ZDOTDIR+x}" ]]; then
    export ZDOTDIR="$_DIF_ORIG_ZDOTDIR"
    [[ -f "$ZDOTDIR/.zprofile" ]] && builtin source "$ZDOTDIR/.zprofile"
else
    unset ZDOTDIR
    [[ -f "$HOME/.zprofile" ]] && builtin source "$HOME/.zprofile"
fi
if [[ -n "${ZDOTDIR+x}" ]]; then
    [[ "$ZDOTDIR" != "$_dif_zdotdir" ]] && _DIF_ORIG_ZDOTDIR="$ZDOTDIR"
else
    unset _DIF_ORIG_ZDOTDIR
fi
export ZDOTDIR="$_dif_zdotdir"
"""#,
            ".zshrc": #"""
if [[ -n "${_DIF_ORIG_ZDOTDIR+x}" ]]; then
    export ZDOTDIR="$_DIF_ORIG_ZDOTDIR"
    [[ -f "$ZDOTDIR/.zshrc" ]] && builtin source "$ZDOTDIR/.zshrc"
else
    unset ZDOTDIR
    [[ -f "$HOME/.zshrc" ]] && builtin source "$HOME/.zshrc"
fi
unset _DIF_ORIG_ZDOTDIR _dif_zdotdir
__dif_cmd_active=""
__dif_preexec() {
    __dif_cmd_active=1
    builtin printf '\e]7733;start\a'
}
__dif_precmd() {
    local __dif_rc=$?
    if [[ -n "${__dif_cmd_active:-}" ]]; then
        __dif_cmd_active=""
        builtin printf '\e]7733;done;%s\a' "$__dif_rc"
    fi
}
if builtin autoload -Uz add-zsh-hook 2>/dev/null; then
    add-zsh-hook preexec __dif_preexec
else
    if (( $+preexec_functions )); then
        preexec_functions=(${preexec_functions:#__dif_preexec} __dif_preexec)
    else
        preexec_functions=(__dif_preexec)
    fi
fi
if (( $+precmd_functions )); then
    precmd_functions=(__dif_precmd ${precmd_functions:#__dif_precmd})
else
    precmd_functions=(__dif_precmd)
fi
"""#,
        ]
        return ensureFiles(in: dir, files: files) ? dir : nil
    }

    private static func ensureFishDataDirectory() -> URL? {
        let dataDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dif-shell-integration/fish", isDirectory: true)
        let confDir = dataDir.appendingPathComponent("fish/vendor_conf.d", isDirectory: true)
        let files: [String: String] = [
            "dif_shell_integration.fish": #"""
if status is-interactive
    function __dif_preexec --on-event fish_preexec
        set -g __dif_cmd_active 1
        printf '\e]7733;start\a'
    end
    function __dif_postexec --on-event fish_postexec
        set -l rc $status
        if set -q __dif_cmd_active
            set -e __dif_cmd_active
            printf '\e]7733;done;%s\a' $rc
        end
    end
end
"""#,
        ]
        return ensureFiles(in: confDir, files: files) ? dataDir : nil
    }

    private static func ensureFiles(in directory: URL, files: [String: String]) -> Bool {
        integrationLock.lock()
        defer { integrationLock.unlock() }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, content) in files {
                let url = directory.appendingPathComponent(name, isDirectory: false)
                let existing = try? String(contentsOf: url, encoding: .utf8)
                if existing != content {
                    try content.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Theme

struct TerminalTheme {
    let background: UInt32
    let foreground: UInt32
    let cursor: UInt32
    let selection: NSColor
    /// The 16 ANSI colours: black, red, green, yellow, blue, magenta, cyan, white, then their bright versions.
    let ansi: [UInt32]

    static let dark = TerminalTheme(
        background: 0x1E1F22, foreground: 0xBCBEC4, cursor: 0x548AF7,
        selection: NSColor(hex: 0x2F65CA, alpha: 0.55),
        ansi: [0x2B2D30, 0xF75464, 0x6AAB73, 0xD6BF55, 0x56A8F5, 0xC77DBB, 0x2AACB8, 0xBCBEC4,
               0x6F737A, 0xFA6675, 0x7EC482, 0xE0CE6B, 0x70B7FF, 0xD897CE, 0x4FC4CF, 0xF0F1F2])

    static let light = TerminalTheme(
        background: 0xFFFFFF, foreground: 0x1F2329, cursor: 0x3574F0,
        selection: NSColor(hex: 0x3574F0, alpha: 0.28),
        ansi: [0x1F2329, 0xC7392F, 0x1E8A34, 0x9A7300, 0x1F5FD0, 0x9A3FA6, 0x17858A, 0x8C8F99,
               0x5A5E69, 0xE5534B, 0x2DA44E, 0xB8860B, 0x3574F0, 0xB85CC4, 0x1BA3A8, 0xA2A6B3])

    static func current(for appearance: NSAppearance) -> TerminalTheme {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

// MARK: - Shared Per-Window Event Dispatch

/// Shares a single AppKit local event monitor per window across all mounted `DifTerminalView` panes.
/// Performs one hit-test per scroll/hover/cursor event instead of O(N) per-pane monitors, and tears
/// down the monitor as soon as the last terminal pane leaves or deallocates from that window.
@MainActor
final class TerminalWindowEventDispatcher {
    static let shared = TerminalWindowEventDispatcher()

    private struct WeakTerminal {
        weak var view: DifTerminalView?
    }

    private final class WindowState {
        weak var window: NSWindow?
        var entries: [WeakTerminal] = []
        var monitor: Any?
        weak var activeHoveredView: DifTerminalView?

        init(window: NSWindow) {
            self.window = window
        }
    }

    private var statesByWindow: [ObjectIdentifier: WindowState] = [:]

    func register(_ view: DifTerminalView, in window: NSWindow) {
        let id = ObjectIdentifier(window)
        let state = statesByWindow[id] ?? {
            let created = WindowState(window: window)
            statesByWindow[id] = created
            return created
        }()
        state.window = window
        state.entries.removeAll { $0.view == nil || $0.view === view }
        state.entries.append(WeakTerminal(view: view))

        if state.monitor == nil {
            state.monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.scrollWheel, .mouseMoved, .cursorUpdate]
            ) { [weak self] event in
                self?.dispatch(event, for: id) ?? event
            }
        }
    }

    func unregister(_ view: DifTerminalView, from windowID: ObjectIdentifier) {
        guard let state = statesByWindow[windowID] else { return }
        state.entries.removeAll { $0.view == nil || $0.view === view }
        if state.activeHoveredView === view {
            state.activeHoveredView = nil
        }
        teardownIfEmpty(windowID: windowID, state: state)
    }

    func pruneDeadViews() {
        for (id, state) in Array(statesByWindow) {
            state.entries.removeAll { $0.view == nil }
            if state.window == nil {
                state.entries.removeAll()
            }
            teardownIfEmpty(windowID: id, state: state)
        }
    }

    private func teardownIfEmpty(windowID: ObjectIdentifier, state: WindowState) {
        guard state.entries.isEmpty else { return }
        if let monitor = state.monitor {
            NSEvent.removeMonitor(monitor)
            state.monitor = nil
        }
        state.activeHoveredView = nil
        statesByWindow.removeValue(forKey: windowID)
    }

    private func dispatch(_ event: NSEvent, for windowID: ObjectIdentifier) -> NSEvent? {
        guard let state = statesByWindow[windowID] else { return event }
        guard let window = state.window else {
            state.entries.removeAll()
            teardownIfEmpty(windowID: windowID, state: state)
            return event
        }
        guard event.window === window else { return event }

        let hit = hitView(in: window, atWindowLocation: event.locationInWindow)

        switch event.type {
        case .scrollWheel:
            guard let hit else { return event }
            for entry in state.entries {
                guard let view = entry.view, hit.isDescendant(of: view.superview ?? view) else { continue }
                if view.wheel(event, hitVerified: true) {
                    return nil
                }
                break
            }
            return event

        case .mouseMoved:
            if window.isVisible,
               NSEvent.pressedMouseButtons == 0,
               let target = hit as? DifTerminalView,
               !target.isHiddenOrHasHiddenAncestor,
               state.entries.contains(where: { $0.view === target }) {
                if let previous = state.activeHoveredView, previous !== target {
                    previous.clearHoveredFileLink()
                }
                state.activeHoveredView = target
                target.handleHoverAtWindowLocation(event.locationInWindow)
            } else {
                state.activeHoveredView?.clearHoveredFileLink()
                state.activeHoveredView = nil
            }
            return event

        case .cursorUpdate:
            if window.isVisible,
               let target = hit as? DifTerminalView,
               !target.isHiddenOrHasHiddenAncestor,
               state.entries.contains(where: { $0.view === target }),
               target.handleCursorUpdateIfHovering() {
                return nil
            }
            return event

        default:
            return event
        }
    }

    private func hitView(in window: NSWindow, atWindowLocation location: NSPoint) -> NSView? {
        guard let content = window.contentView, let frameView = content.superview else { return nil }
        return content.hitTest(frameView.convert(location, from: nil))
    }
}

// MARK: - View

/// SwiftTerm's terminal view, plus what Dif adds: a silent bell that flags the pane, clickable local file links,
/// and dropped files typed in as quoted paths. The program it shows is run by `PTYProcess`, not by SwiftTerm.
final class DifTerminalView: TerminalView, @preconcurrency TerminalViewDelegate {
    var onBell: (() -> Void)?
    /// Keystrokes, pasted text and the terminal's own replies, on their way to the program.
    var onInput: ((ArraySlice<UInt8>) -> Void)?
    var onResize: (() -> Void)?
    var onTitle: ((String) -> Void)?
    var onCommandEvent: ((ShellIntegration.CommandEvent) -> Void)?
    /// Supplies candidate working directories (most recent first) for resolving relative compiler paths.
    var searchRootsProvider: (() -> [URL])?
    /// Invoked when the user clicks a verified local file reference in terminal output.
    var onOpenFileLink: ((ExternalOpenTarget) -> Void)?
    var linkUnderlineColor: NSColor = NSColor(hex: 0x56A8F5)
    var usesLiquidGlass: Bool = Settings.shared.panelLiquidGlass
    /// Most recent local directory reported by the shell via OSC 7, if any.
    private(set) var osc7Directory: URL?

    private struct HoverCellKey: Equatable {
        let row: Int
        let col: Int
        let generation: UInt64
    }

    private struct PendingFileLinkClick {
        let match: TerminalFileLinkMatch
        let downPoint: NSPoint
    }

    private var cachedCellSize: (font: NSFont, scale: CGFloat, size: CGSize)?
    private var lastHoverKey: HoverCellKey?
    private var hoveredFileLink: TerminalFileLinkMatch?
    private var pendingFileLinkClick: PendingFileLinkClick?
    private var suppressNextSwiftTermLinkOpen = false
    private var showingLinkCursor = false
    private var registeredWindowID: ObjectIdentifier?
    private var pendingOutputHoverRefresh: DispatchWorkItem?
    private let linkUnderlineLayer: CAShapeLayer = {
        let layer = CAShapeLayer()
        layer.fillColor = nil
        layer.zPosition = 20
        layer.isHidden = true
        layer.actions = [
            "path": NSNull(),
            "strokeColor": NSNull(),
            "lineWidth": NSNull(),
            "hidden": NSNull(),
            "contentsScale": NSNull(),
        ]
        return layer
    }()

    var hasHoveredFileLink: Bool { hoveredFileLink != nil }

    override var isOpaque: Bool { !usesLiquidGlass }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupTerminalView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupTerminalView()
    }

    deinit {
        Task { @MainActor in
            TerminalWindowEventDispatcher.shared.pruneDeadViews()
        }
    }

    private func setupTerminalView() {
        terminalDelegate = self
        getTerminal().registerOscHandler(code: ShellIntegration.oscCode) { [weak self] data in
            MainActor.assumeIsolated {
                guard let self, let event = ShellIntegration.parseOscPayload(data) else { return }
                self.onCommandEvent?(event)
            }
        }
    }

    override func bell(source: Terminal) {
        onBell?()
    }

    /// The size the program is told its terminal has.
    var windowSize: winsize {
        let terminal = getTerminal()
        func clamp(_ value: CGFloat) -> UInt16 { UInt16(max(0, min(value.rounded(), CGFloat(UInt16.max)))) }
        return winsize(ws_row: clamp(CGFloat(terminal.rows)), ws_col: clamp(CGFloat(terminal.cols)),
                       ws_xpixel: clamp(frame.width), ws_ypixel: clamp(frame.height))
    }

    // MARK: TerminalViewDelegate

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        lastHoverKey = nil
        onInput?(data)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        invalidateCellMetricsAndHover()
        onResize?()
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        onTitle?(title)
    }

    /// A program asked to put text on the clipboard (OSC 52), which is how a coding agent's "copy" works.
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Parses an OSC 7 directory payload only when it refers to the local host; remote SSH hosts are ignored.
    static func parseLocalOSC7Directory(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        }
        guard raw.lowercased().hasPrefix("file://") else { return nil }

        let afterScheme = String(raw.dropFirst("file://".count))
        guard let slashIdx = afterScheme.firstIndex(of: "/") else { return nil }
        let host = String(afterScheme[..<slashIdx])
        let pathPart = String(afterScheme[slashIdx...])
        guard isLocalOSC7Host(host) else { return nil }

        if let url = URL(string: raw), url.isFileURL {
            return url.standardizedFileURL
        }
        return LSPURI.fileURL(from: "file://\(pathPart)")
    }

    private static func isLocalOSC7Host(_ host: String) -> Bool {
        if host.isEmpty { return true }
        let lowered = host.lowercased()
        if lowered == "localhost" { return true }
        let localHost = ProcessInfo.processInfo.hostName.lowercased()
        if lowered == localHost { return true }
        let localShort = localHost.split(separator: ".").first.map(String.init) ?? localHost
        let candidateShort = lowered.split(separator: ".").first.map(String.init) ?? lowered
        return !localShort.isEmpty && candidateShort == localShort
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        let trimmed = directory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            osc7Directory = nil
            return
        }
        if let parsed = Self.parseLocalOSC7Directory(trimmed) {
            osc7Directory = parsed
        }
    }

    func scrolled(source: TerminalView, position: Double) {
        lastHoverKey = nil
        if hoveredFileLink != nil {
            refreshHoverFromCurrentPointer()
        }
    }

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if suppressNextSwiftTermLinkOpen { return }
        let roots = searchRootsProvider?() ?? []
        if let target = TerminalLinkDetector.parseExplicitLocalLink(link, searchRoots: roots) {
            onOpenFileLink?(target)
            return
        }
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto" else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private var effectiveBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// Keeps the custom backing layer at the window's scale factor so terminal glyphs rasterize at native resolution.
    func syncBackingScale() {
        let scale = effectiveBackingScale
        linkUnderlineLayer.contentsScale = scale
        if cachedCellSize?.scale != scale {
            cachedCellSize = nil
        }
        guard let layer else { return }
        if layer.contentsScale != scale {
            layer.contentsScale = scale
            layer.setNeedsDisplay()
            needsDisplay = true
        }
    }

    /// Clears cached cell dimensions and hovered highlight after font, scale, or geometry changes.
    func invalidateCellMetricsAndHover() {
        cachedCellSize = nil
        clearHoveredFileLink()
    }

    /// Throttled refresh invoked after new PTY output arrives while a file link is currently underlined.
    func scheduleHoverRefreshAfterOutput() {
        guard hoveredFileLink != nil, pendingOutputHoverRefresh == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingOutputHoverRefresh = nil
            self.lastHoverKey = nil
            self.refreshHoverFromCurrentPointer()
        }
        pendingOutputHoverRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    /// A plain layer instead of AppKit's own backing layer. On current macOS the stock one answers the
    /// first `draw(_:)` with a pool of 4 MB graphics tiles (over 100 MB for a few seconds, 15 MB for good);
    /// through a plain layer the same drawing costs only the pixels it covers.
    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.contentsFormat = .RGBA8Uint
        layer.contentsScale = effectiveBackingScale
        layer.isOpaque = !usesLiquidGlass
        layer.needsDisplayOnBoundsChange = true
        layer.masksToBounds = true
        return layer
    }

    override func setFrameSize(_ newSize: NSSize) {
        let sizeChanged = frame.size != newSize
        super.setFrameSize(newSize)
        if sizeChanged {
            invalidateCellMetricsAndHover()
        }
    }

    // With a layer of our own, AppKit no longer turns view invalidation into layer invalidation; do it here.
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        guard let layer else { return }
        let dirty = invalidRect.insetBy(dx: -1, dy: -1).intersection(bounds)
        // SwiftTerm sometimes passes its frame (superview coordinates) to mean "everything".
        if invalidRect == frame || dirty.isEmpty || (dirty.width >= bounds.width - 2 && dirty.height >= bounds.height - 2) {
            layer.setNeedsDisplay()
        } else {
            layer.setNeedsDisplay(dirty)
        }
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue { layer?.setNeedsDisplay() }
        }
    }

    private var pointerInside = false

    /// The scrollbar only shows while the pointer is over the terminal.
    func setScrollerVisible(_ visible: Bool) {
        pointerInside = visible
        refreshScroller()
        if !visible {
            clearHoveredFileLink()
        }
    }

    /// …and only when there is something to scroll: an empty track down the side is just noise.
    func refreshScroller() {
        for case let scroller as NSScroller in subviews {
            let alpha: CGFloat = pointerInside && scroller.isEnabled ? 1 : 0
            if scroller.alphaValue != alpha { scroller.animator().alphaValue = alpha }
        }
    }

    // MARK: Wheel

    /// What a trackpad has moved that does not yet add up to a whole line.
    private var wheelRemainder: CGFloat = 0

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScale()
        if let oldID = registeredWindowID {
            TerminalWindowEventDispatcher.shared.unregister(self, from: oldID)
            registeredWindowID = nil
        }
        if let window {
            let newID = ObjectIdentifier(window)
            registeredWindowID = newID
            TerminalWindowEventDispatcher.shared.register(self, in: window)
        } else {
            pendingFileLinkClick = nil
            pendingOutputHoverRefresh?.cancel()
            pendingOutputHoverRefresh = nil
            clearHoveredFileLink()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScale()
        invalidateCellMetricsAndHover()
        needsDisplay = true
    }

    /// Scrolling, as other Mac terminals do it. A program that asked for the mouse gets the wheel as its buttons
    /// 4 and 5. A program on the alternate screen, where there is no scrollback to move (coding agents such as
    /// Codex, `less`, `man`), gets it as arrow keys: what such programs ask for with mode 1007, and what Terminal
    /// and iTerm2 do there anyway. SwiftTerm itself only ever moves the scrollback, so in those the wheel did
    /// nothing. Anywhere else the event goes on to SwiftTerm, which moves the scrollback; `true` means it was used.
    func wheel(_ event: NSEvent, hitVerified: Bool = false) -> Bool {
        let terminal = getTerminal()
        let reporting = allowMouseReporting && terminal.mouseMode != .off
        guard reporting || terminal.isCurrentBufferAlternate else {
            wheelRemainder = 0
            return false
        }
        if !hitVerified {
            guard event.window === window,
                  let hit = hitViewInWindow(at: event.locationInWindow),
                  hit.isDescendant(of: superview ?? self) else { return false }
        }
        let rows = max(1, terminal.rows), cols = max(1, terminal.cols)
        let lines = wheelLines(for: event, rows: rows)
        guard lines != 0 else { return true }
        if reporting {
            let point = convert(event.locationInWindow, from: nil)
            let cellSize = resolvedCellSize()
            let col = min(cols - 1, max(0, Int(point.x / cellSize.width)))
            let row = min(rows - 1, max(0, Int((bounds.height - point.y) / cellSize.height)))
            let flags = event.modifierFlags
            let button = terminal.encodeButton(button: lines > 0 ? 4 : 5, release: false, shift: flags.contains(.shift),
                                               meta: flags.contains(.option), control: flags.contains(.control))
            for _ in 0..<abs(lines) { terminal.sendEvent(buttonFlags: button, x: col, y: row) }
        } else {
            let application = terminal.applicationCursor
            let key = lines > 0 ? (application ? "\u{1b}OA" : "\u{1b}[A") : (application ? "\u{1b}OB" : "\u{1b}[B")
            send(txt: String(repeating: key, count: abs(lines)))
        }
        return true
    }

    /// Whole lines, upwards positive, at most a screenful. A wheel's notches are lines already, one at least each;
    /// a trackpad's points add up until they make a line, so a slow swipe still moves.
    private func wheelLines(for event: NSEvent, rows: Int) -> Int {
        let delta = event.scrollingDeltaY
        guard event.hasPreciseScrollingDeltas else {
            wheelRemainder = 0
            guard delta != 0 else { return 0 }
            return (delta > 0 ? 1 : -1) * min(rows, max(1, Int(abs(delta).rounded())))
        }
        // A new swipe, or a turn the other way, starts from nothing.
        if event.phase == .began || (delta != 0 && wheelRemainder != 0 && (delta > 0) != (wheelRemainder > 0)) {
            wheelRemainder = 0
        }
        wheelRemainder += delta
        let lineHeight = max(1, bounds.height / CGFloat(rows))
        let lines = Int(wheelRemainder / lineHeight)
        wheelRemainder -= CGFloat(lines) * lineHeight
        return max(-rows, min(rows, lines))
    }

    func enableFileDrops() {
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        send(txt: urls.map { Shell.quote($0.path) }.joined(separator: " ") + " ")
        window?.makeFirstResponder(self)
        return true
    }

    /// The scroller SwiftTerm installs is the classic always-visible one; the overlay style suits the rest of the app.
    func useOverlayScroller() {
        for case let scroller as NSScroller in subviews {
            scroller.scrollerStyle = .overlay
            scroller.alphaValue = 0
        }
    }

    // MARK: Clickable File Links

    override func mouseDown(with event: NSEvent) {
        pendingFileLinkClick = nil
        let point = convert(event.locationInWindow, from: nil)
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let disallowModifiers: NSEvent.ModifierFlags = [.option, .control, .shift]

        // Never open a link when the user is clicking to dismiss an active selection or holding Shift/Option/Control.
        if event.buttonNumber == 0,
           event.clickCount == 1,
           !selectionActive,
           modifiers.isDisjoint(with: disallowModifiers),
           canHandleFileLinkClick(),
           let match = detectFileLink(at: point) {
            pendingFileLinkClick = PendingFileLinkClick(match: match, downPoint: point)
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if let pending = pendingFileLinkClick {
            let point = convert(event.locationInWindow, from: nil)
            if hypot(point.x - pending.downPoint.x, point.y - pending.downPoint.y) > 3 {
                pendingFileLinkClick = nil
                clearHoveredFileLink()
            }
        }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        let pending = pendingFileLinkClick
        pendingFileLinkClick = nil

        var targetToOpen: ExternalOpenTarget?
        if let pending,
           event.buttonNumber == 0,
           event.clickCount == 1,
           !selectionActive,
           canHandleFileLinkClick() {
            let point = convert(event.locationInWindow, from: nil)
            if hypot(point.x - pending.downPoint.x, point.y - pending.downPoint.y) <= 4,
               let upMatch = detectFileLink(at: point),
               upMatch.fileURL == pending.match.fileURL,
               upMatch.line == pending.match.line,
               upMatch.column == pending.match.column {
                targetToOpen = upMatch.asExternalOpenTarget()
            }
        }

        if let targetToOpen {
            suppressNextSwiftTermLinkOpen = true
            defer { suppressNextSwiftTermLinkOpen = false }
            super.mouseUp(with: event)
            onOpenFileLink?(targetToOpen)
            return
        }

        super.mouseUp(with: event)
    }

    private func canHandleFileLinkClick() -> Bool {
        !(allowMouseReporting && getTerminal().mouseMode != .off)
    }

    private func hitViewInWindow(at locationInWindow: NSPoint) -> NSView? {
        guard let window, let content = window.contentView, let frameView = content.superview else {
            return nil
        }
        return content.hitTest(frameView.convert(locationInWindow, from: nil))
    }

    func handleCursorUpdateIfHovering() -> Bool {
        guard hoveredFileLink != nil else { return false }
        NSCursor.pointingHand.set()
        showingLinkCursor = true
        return true
    }

    func handleHoverAtWindowLocation(_ locationInWindow: NSPoint) {
        updateHoveredFileLink(at: convert(locationInWindow, from: nil))
    }

    private func refreshHoverFromCurrentPointer() {
        guard let window, window.isVisible, !isHiddenOrHasHiddenAncestor else {
            clearHoveredFileLink()
            return
        }
        let loc = window.mouseLocationOutsideOfEventStream
        guard hitViewInWindow(at: loc) === self else {
            clearHoveredFileLink()
            return
        }
        updateHoveredFileLink(at: convert(loc, from: nil))
    }

    private func cellPosition(at point: NSPoint) -> (bufferRow: Int, col: Int)? {
        guard bounds.contains(point), !isPointOverScroller(point) else { return nil }
        let cellSize = resolvedCellSize()
        let terminal = getTerminal()
        let col = Int(point.x / cellSize.width)
        let screenRow = Int((bounds.height - point.y) / cellSize.height)
        guard col >= 0, col < terminal.cols, screenRow >= 0, screenRow < terminal.rows else {
            return nil
        }
        return (terminal.getTopVisibleRow() + screenRow, col)
    }

    private func updateHoveredFileLink(at point: NSPoint) {
        guard canHandleFileLinkClick(),
              let (bufferRow, col) = cellPosition(at: point),
              let line = getTerminal().bufferLine(atRow: bufferRow) else {
            clearHoveredFileLink()
            return
        }

        let key = HoverCellKey(row: bufferRow, col: col, generation: line.generation)
        if key == lastHoverKey { return }
        lastHoverKey = key

        let match = detectFileLink(atBufferRow: bufferRow, col: col)
        setHoveredFileLink(match)
    }

    private func setHoveredFileLink(_ match: TerminalFileLinkMatch?) {
        if hoveredFileLink == match {
            if match != nil && !showingLinkCursor {
                NSCursor.pointingHand.set()
                showingLinkCursor = true
            }
            return
        }
        hoveredFileLink = match
        updateLinkUnderlineLayer()

        if match != nil {
            NSCursor.pointingHand.set()
            showingLinkCursor = true
        } else if showingLinkCursor {
            showingLinkCursor = false
            if pointerInside && NSApp.isActive {
                NSCursor.iBeam.set()
            }
        }
    }

    func updateLinkUnderlineAppearance() {
        if hoveredFileLink != nil {
            updateLinkUnderlineLayer()
        }
    }

    func clearHoveredFileLink() {
        lastHoverKey = nil
        pendingOutputHoverRefresh?.cancel()
        pendingOutputHoverRefresh = nil
        setHoveredFileLink(nil)
    }

    /// Computes single-cell dimensions matching SwiftTerm's `computeFontDimensions()`, independent of caret width.
    func resolvedCellSize() -> CGSize {
        let scale = effectiveBackingScale
        if let cached = cachedCellSize, cached.font == font, cached.scale == scale {
            return cached.size
        }
        let ctFont = font as CTFont
        let cellHeight = ceil(CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont) + CTFontGetLeading(ctFont))
        let glyph = font.glyph(withName: "W")
        let cellWidth = font.advancement(forGlyph: glyph).width
        let snappedWidth = max(1, (cellWidth * scale).rounded() / scale)
        let snappedHeight = max(1, min(ceil(cellHeight * scale) / scale, 8192))
        let size = CGSize(width: snappedWidth, height: snappedHeight)
        cachedCellSize = (font, scale, size)
        return size
    }

    private func isPointOverScroller(_ point: NSPoint) -> Bool {
        for case let scroller as NSScroller in subviews where scroller.isEnabled && scroller.alphaValue > 0.01 {
            if scroller.frame.contains(point) {
                return true
            }
        }
        return false
    }

    private func detectFileLink(at point: NSPoint) -> TerminalFileLinkMatch? {
        guard let (bufferRow, col) = cellPosition(at: point) else { return nil }
        return detectFileLink(atBufferRow: bufferRow, col: col)
    }

    func detectFileLink(atBufferRow targetRow: Int, col rawCol: Int) -> TerminalFileLinkMatch? {
        let terminal = getTerminal()
        guard let targetLine = terminal.bufferLine(atRow: targetRow) else { return nil }
        let rawLimit = min(terminal.cols, targetLine.count)
        guard rawCol >= 0, rawCol < rawLimit else { return nil }

        var targetCol = rawCol
        if targetCol > 0 && targetLine.getWidth(index: targetCol - 1) == 2
            && terminal.getCharacter(for: targetLine[targetCol]) == "\u{0}" {
            targetCol -= 1
        }
        guard targetCol < min(rawLimit, targetLine.getTrimmedLength()) else { return nil }

        let roots = searchRootsProvider?() ?? []

        // Respect explicit OSC 8 hyperlinks first: never hijack external URLs whose display text looks like a local file.
        if let explicitLink = terminal.link(
            at: .buffer(Position(col: targetCol, row: targetRow)),
            mode: .explicitOnly
        ) {
            guard let localTarget = TerminalLinkDetector.parseExplicitLocalLink(explicitLink, searchRoots: roots) else {
                return nil
            }
            var startCol = targetCol
            while startCol > 0,
                  terminal.link(at: .buffer(Position(col: startCol - 1, row: targetRow)), mode: .explicitOnly) == explicitLink {
                startCol -= 1
            }
            var endCol = targetCol + max(1, targetLine.getWidth(index: targetCol))
            while endCol < rawLimit,
                  terminal.link(at: .buffer(Position(col: endCol, row: targetRow)), mode: .explicitOnly) == explicitLink {
                endCol += max(1, targetLine.getWidth(index: endCol))
            }
            return TerminalFileLinkMatch(
                fileURL: localTarget.fileURL,
                line: localTarget.line,
                endLine: localTarget.endLine,
                column: localTarget.column,
                matchedText: explicitLink,
                rowSpans: [TerminalCellSpan(row: targetRow, startCol: startCol, endCol: endCol)]
            )
        }

        // Expand across soft-wrapped lines (bounded to avoid scanning huge wrapped blocks).
        let maxWrapDistance = 8
        var startRow = targetRow
        while startRow > max(0, targetRow - maxWrapDistance),
              let line = terminal.bufferLine(atRow: startRow),
              line.isWrapped {
            startRow -= 1
        }
        var endRow = targetRow
        while endRow < targetRow + maxWrapDistance,
              let nextLine = terminal.bufferLine(atRow: endRow + 1),
              nextLine.isWrapped {
            endRow += 1
        }

        var chars: [Character] = []
        var cells: [TerminalLinkCell] = []
        let estimatedCount = (endRow - startRow + 1) * terminal.cols
        chars.reserveCapacity(estimatedCount)
        cells.reserveCapacity(estimatedCount)

        for row in startRow...endRow {
            guard let line = terminal.bufferLine(atRow: row) else { break }
            let lineLimit = min(terminal.cols, line.count, line.getTrimmedLength())
            guard lineLimit > 0 else { continue }
            for col in 0..<lineLimit {
                let width = line.getWidth(index: col)
                let rawChar = terminal.getCharacter(for: line[col])
                // Skip trailing placeholder cell of a wide character.
                if col > 0 && line.getWidth(index: col - 1) == 2 && rawChar == "\u{0}" {
                    continue
                }
                // Zero-width combining cells do not occupy their own column; keep 1:1 alignment with `cells`.
                if width == 0 {
                    continue
                }
                let ch: Character = rawChar == "\u{0}" ? " " : rawChar
                chars.append(ch)
                cells.append(TerminalLinkCell(row: row, col: col, width: max(1, width)))
            }
        }

        let lineMap = TerminalLinkLineMap(
            chars: chars,
            cells: cells,
            targetRow: targetRow,
            targetCol: targetCol
        )
        return TerminalLinkDetector.detect(in: lineMap, searchRoots: roots)
    }

    private func updateLinkUnderlineLayer() {
        guard let match = hoveredFileLink,
              !match.rowSpans.isEmpty,
              let hostLayer = layer else {
            linkUnderlineLayer.path = nil
            linkUnderlineLayer.isHidden = true
            return
        }

        if linkUnderlineLayer.superlayer !== hostLayer {
            hostLayer.addSublayer(linkUnderlineLayer)
        }
        linkUnderlineLayer.frame = bounds

        let cellSize = resolvedCellSize()
        let terminal = getTerminal()
        let topRow = terminal.getTopVisibleRow()
        let lineDescent = CTFontGetDescent(font)
        let lineLeading = CTFontGetLeading(font)
        let baselineOffset = ceil(lineDescent + lineLeading)
        let scale = effectiveBackingScale
        let thickness = max(round(scale * font.underlineThickness) / scale, 1.0 / scale)

        let path = CGMutablePath()
        var hasSegment = false

        for span in match.rowSpans {
            let screenRow = span.row - topRow
            guard screenRow >= 0 && screenRow < terminal.rows else { continue }
            let lineOriginY = bounds.height - cellSize.height * CGFloat(screenRow + 1)
            let rawY = lineOriginY + baselineOffset + font.underlinePosition
            let clampedY = max(lineOriginY + thickness, min(lineOriginY + cellSize.height - thickness, rawY))
            let snappedY = round(clampedY * scale) / scale
            let x1 = CGFloat(span.startCol) * cellSize.width
            let x2 = CGFloat(span.endCol) * cellSize.width

            path.move(to: CGPoint(x: x1, y: snappedY))
            path.addLine(to: CGPoint(x: x2, y: snappedY))
            hasSegment = true
        }

        guard hasSegment else {
            linkUnderlineLayer.path = nil
            linkUnderlineLayer.isHidden = true
            return
        }

        linkUnderlineLayer.contentsScale = scale
        linkUnderlineLayer.strokeColor = linkUnderlineColor.withAlphaComponent(0.95).cgColor
        linkUnderlineLayer.lineWidth = thickness
        linkUnderlineLayer.path = path
        linkUnderlineLayer.isHidden = false
    }
}

// MARK: - Session

/// One terminal: a shell running in a project directory, and the view that shows it.
/// The view lives here, not in SwiftUI, so switching projects or hiding the panel never restarts a shell.
@MainActor
@Observable
final class TerminalSession: Identifiable {
    let id = UUID()
    let projectID: UUID
    let directory: URL

    /// Set by the running program (OSC 0/2); empty until one does.
    var title = ""
    /// The program in the foreground: the shell itself, or whatever it is running.
    var processName = Shell.name
    /// Something other than the shell is in the foreground.
    var isBusy = false
    /// The terminal rang its bell while it was not being looked at.
    var needsAttention = false
    /// Completion badge recorded when a command finished while this session was in the background.
    var completionStatus: TerminalCompletionStatus?
    /// Share of the panel's width, relative to the other terminals.
    var weight: Double = 1

    @ObservationIgnored let view: DifTerminalView
    @ObservationIgnored weak var manager: TerminalManager?
    @ObservationIgnored private(set) var isStarted = false
    @ObservationIgnored private(set) var hasEnded = false
    @ObservationIgnored private(set) var terminatedByUser = false
    /// Take keyboard focus as soon as the view is in a window.
    @ObservationIgnored var wantsFocus = false
    @ObservationIgnored private var exitSource: DispatchSourceProcess?
    @ObservationIgnored private var pty: PTYProcess?
    @ObservationIgnored private var startedAt = Date.distantPast
    @ObservationIgnored private var cachedProcessCWDs: [URL] = []
    @ObservationIgnored private var cachedProcessCWDsAt = Date.distantPast

    init(projectID: UUID, directory: URL, fontSize: Double, fontFamily: String?, fontWeight: CodeFontWeight = .regular) {
        self.projectID = projectID
        self.directory = directory
        view = DifTerminalView(frame: NSRect(x: 0, y: 0, width: 720, height: 260))
        view.font = Self.font(size: fontSize, family: fontFamily, weight: fontWeight)
        view.enableFileDrops()
        view.useOverlayScroller()
        view.onBell = { [weak self] in self?.rang() }
        view.onInput = { [weak self] bytes in self?.pty?.write(bytes) }
        view.onResize = { [weak self] in
            guard let self, let pty = self.pty else { return }
            pty.resize(self.view.windowSize)
        }
        view.onTitle = { [weak self] title in
            guard let self, self.title != title else { return }
            self.title = title
        }
        view.onCommandEvent = { [weak self] event in
            self?.handleCommandEvent(event)
        }
        view.searchRootsProvider = { [weak self] in
            self?.searchRoots() ?? []
        }
        view.onOpenFileLink = { [weak self] target in
            guard let self else { return }
            self.manager?.openFileLink(target, from: self)
        }
        applyTheme(TerminalTheme.current(for: NSApp.effectiveAppearance))
    }

    /// Candidate directories for resolving relative paths in terminal output, ordered most-specific first.
    /// Kernel-reported live process CWDs take priority over shell OSC 7 (which can be stale or unset).
    func searchRoots() -> [URL] {
        var roots: [URL] = []
        let now = Date()
        if now.timeIntervalSince(cachedProcessCWDsAt) > 0.5 {
            cachedProcessCWDsAt = now
            cachedProcessCWDs = (pty?.workingDirectories ?? []).map {
                URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
            }
        }
        roots.append(contentsOf: cachedProcessCWDs)
        if let osc7 = view.osc7Directory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: osc7.path, isDirectory: &isDir), isDir.boolValue {
                roots.append(osc7)
            }
        }
        roots.append(directory)
        if let projectURL = manager?.store?.project(projectID)?.url {
            roots.append(projectURL)
        }
        return roots
    }

    /// `family`: a family picked in Settings (a Nerd Font, say, for the icons in a shell prompt), or nil for the
    /// default face.
    static func font(size: Double, family: String?, weight: CodeFontWeight = .regular) -> NSFont {
        MonospaceFonts.font(family: family, size: size, weight: weight)
    }

    var displayTitle: String { title.isEmpty ? processName : title }

    /// What the program says it is doing, when that adds something to its name.
    var subtitle: String { title == processName ? "" : title }

    /// Launches the shell. Called once the view has its real size, so the first prompt is laid out for it.
    func startIfNeeded() {
        guard !isStarted else { return }
        isStarted = true
        // SwiftTerm allocates every scrollback line up front, at the current width. Sizing the history
        // only now, when the width is final, avoids re-flowing thousands of empty lines on first layout.
        view.getTerminal().changeHistorySize(TerminalManager.scrollbackLines)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let start = exists ? directory.path : NSHomeDirectory()
        // A leading dash in argv[0] is how a shell is told it is a login shell, which is what loads the user's PATH.
        guard let pty = PTYProcess.spawn(executable: Shell.path, arguments: ["-" + Shell.name],
                                         environment: Shell.environment(directory: start, includeShellIntegration: true),
                                         directory: start, size: view.windowSize) else {
            couldNotStart()
            return
        }
        pty.onData = { [weak view] bytes in
            guard let view else { return }
            view.feed(byteArray: bytes)
            if view.hasHoveredFileLink {
                view.scheduleHoverRefreshAfterOutput()
            }
        }
        self.pty = pty
        startedAt = Date()
        // The pane closes when the shell exits, whatever it leaves running on the terminal behind it.
        let pid = pty.pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in self?.shellExited(pid) }
        source.activate()
        exitSource = source
    }

    private func couldNotStart() {
        hasEnded = true
        view.feed(text: L("Could not start \(Shell.path).", "无法启动 \(Shell.path)。") + "\r\n")
    }

    private func shellExited(_ pid: pid_t) {
        exitSource?.cancel()
        exitSource = nil
        guard !hasEnded else { return }
        hasEnded = true
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG) == pid
        pty?.close()
        pty = nil
        // Status 127 straight away is the child saying it could not run the shell at all.
        // Leave the pane up with the reason, instead of having it blink out of existence.
        let exitCode = (status >> 8) & 0xFF
        if reaped, status & 0x7F == 0, exitCode == 127, Date().timeIntervalSince(startedAt) < 2 {
            hasEnded = false
            couldNotStart()
            return
        }
        let exitCompletion: TerminalCompletionStatus? = (!terminatedByUser && reaped)
            ? TerminalCompletionStatus.fromWaitStatus(status)
            : nil
        manager?.sessionEnded(self, exitCompletion: exitCompletion)
    }

    func handleCommandEvent(_ event: ShellIntegration.CommandEvent) {
        cachedProcessCWDsAt = .distantPast
        switch event {
        case .started:
            isBusy = true
            completionStatus = nil
        case .finished(let exitCode):
            isBusy = false
            let status = TerminalCompletionStatus.from(exitCode: exitCode)
            if let manager {
                manager.recordCommandCompletion(status, for: self)
            } else {
                completionStatus = status
            }
        }
    }

    func applyTheme(_ theme: TerminalTheme, liquidGlass: Bool = Settings.shared.panelLiquidGlass) {
        func color(_ hex: UInt32) -> SwiftTerm.Color {
            SwiftTerm.Color(red: UInt16((hex >> 16) & 0xFF) * 257, green: UInt16((hex >> 8) & 0xFF) * 257, blue: UInt16(hex & 0xFF) * 257)
        }
        view.usesLiquidGlass = liquidGlass
        let themeBG = NSColor(hex: theme.background)
        // Preserve the theme background's RGB in glass mode so SwiftTerm reverse-video text stays readable in light mode.
        view.nativeBackgroundColor = liquidGlass ? themeBG.withAlphaComponent(0) : themeBG
        view.nativeForegroundColor = NSColor(hex: theme.foreground)
        view.caretColor = NSColor(hex: theme.cursor)
        view.linkUnderlineColor = NSColor(hex: theme.ansi[4])
        view.updateLinkUnderlineAppearance()
        view.selectedTextBackgroundColor = theme.selection
        view.installColors(theme.ansi.map(color))
        view.wantsLayer = true
        view.layer?.isOpaque = !liquidGlass
        view.layer?.backgroundColor = liquidGlass ? NSColor.clear.cgColor : themeBG.cgColor
        view.layer?.setNeedsDisplay()
        view.needsDisplay = true
    }

    /// Refreshes `processName` and `isBusy` from the terminal's foreground process group.
    func pollForeground() {
        view.refreshScroller()
        guard !hasEnded, let pty, let foreground = pty.foregroundGroup else { return }
        let busy = foreground != pty.pid
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(foreground, &buffer, UInt32(buffer.count))
        var name = length > 0 ? String(cString: buffer) : Shell.name
        if name.hasPrefix("-") { name.removeFirst() }
        if busy != isBusy { isBusy = busy }
        if name != processName { processName = name }
    }

    /// True when closing would kill something the user started.
    var hasForegroundJob: Bool {
        guard !hasEnded, let pty, let foreground = pty.foregroundGroup else { return false }
        return foreground != pty.pid
    }

    private func rang() {
        let focused = view.window?.firstResponder === view && NSApp.isActive
        if !focused {
            needsAttention = true
            // A bell is how a coding agent says "your turn". Nudge the Dock icon if Dif is in the background.
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    private nonisolated static let reapQueue = DispatchQueue(label: "dif.terminal.reap", qos: .utility)

    /// Ends the shell and its process group without ever blocking a GCD worker thread in `waitpid`.
    func terminate() {
        terminatedByUser = true
        guard !hasEnded else { return }
        hasEnded = true
        exitSource?.cancel()
        exitSource = nil
        guard let pty else { return }
        self.pty = nil
        let pid = pty.pid
        // Hang up the whole process group first, as closing a terminal window does; an interactive shell ignores plain SIGTERM.
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
        // Giving up the terminal makes the kernel hang up on whatever is still in the foreground.
        pty.close()
        Self.reapProcessTreeAsync(pid: pid)
    }

    private nonisolated static func reapProcessTreeAsync(pid: pid_t) {
        reapQueue.async {
            var status: Int32 = 0
            let immediate = waitpid(pid, &status, WNOHANG)
            if immediate == pid || (immediate == -1 && errno == ECHILD) {
                return
            }

            final class ReapState: @unchecked Sendable {
                var finished = false
                var source: DispatchSourceProcess?
                var termWork: DispatchWorkItem?
                var killWork: DispatchWorkItem?
                var finalReapWork: DispatchWorkItem?
            }

            let state = ReapState()
            func finishReaping() {
                guard !state.finished else { return }
                state.finished = true
                state.termWork?.cancel()
                state.killWork?.cancel()
                state.finalReapWork?.cancel()
                state.termWork = nil
                state.killWork = nil
                state.finalReapWork = nil
                state.source?.cancel()
                state.source = nil
            }

            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: reapQueue)
            state.source = source
            source.setEventHandler {
                var s: Int32 = 0
                _ = waitpid(pid, &s, WNOHANG)
                finishReaping()
            }
            source.activate()

            // Re-check after activating the source in case the process exited right before activation.
            let check = waitpid(pid, &status, WNOHANG)
            if check == pid || (check == -1 && errno == ECHILD) {
                finishReaping()
                return
            }

            let termWork = DispatchWorkItem {
                guard !state.finished else { return }
                var s: Int32 = 0
                let res = waitpid(pid, &s, WNOHANG)
                if res == pid || (res == -1 && errno == ECHILD) {
                    finishReaping()
                    return
                }
                kill(-pid, SIGTERM)
                kill(pid, SIGTERM)
            }
            let killWork = DispatchWorkItem {
                guard !state.finished else { return }
                var s: Int32 = 0
                let res = waitpid(pid, &s, WNOHANG)
                if res == pid || (res == -1 && errno == ECHILD) {
                    finishReaping()
                    return
                }
                kill(-pid, SIGKILL)
                kill(pid, SIGKILL)
            }
            let finalReapWork = DispatchWorkItem {
                guard !state.finished else { return }
                var s: Int32 = 0
                _ = waitpid(pid, &s, WNOHANG)
                finishReaping()
            }
            state.termWork = termWork
            state.killWork = killWork
            state.finalReapWork = finalReapWork

            reapQueue.asyncAfter(deadline: .now() + 1.5, execute: termWork)
            reapQueue.asyncAfter(deadline: .now() + 3.0, execute: killWork)
            reapQueue.asyncAfter(deadline: .now() + 3.5, execute: finalReapWork)
        }
    }
}

// MARK: - Manager

/// Every open terminal, grouped by project, and the panel that shows the current project's.
@MainActor
@Observable
final class TerminalManager {
    /// Lines of history per terminal. Each costs about 26 bytes per column whether used or not
    /// (≈ 8 MB for a full-width terminal), so this is a budget, not a free number.
    static let scrollbackLines = 2000

    var sessions: [TerminalSession] = [] { didSet { updatePolling() } }
    var isVisible = false { didSet { if isVisible != oldValue { updatePolling() } } }
    /// The terminal that has keyboard focus, if one does.
    var focusedID: UUID?

    @ObservationIgnored weak var store: AppStore?
    @ObservationIgnored private var lastActive: [UUID: UUID] = [:]
    @ObservationIgnored private var visibleByProjectID: [UUID: Bool] = [:]
    private var exitedCompletionByProjectID: [UUID: TerminalCompletionStatus] = [:]
    @ObservationIgnored private var lastSyncedPanelProjectID: UUID?
    @ObservationIgnored private var focusObservation: NSKeyValueObservation?
    @ObservationIgnored private var pollTimer: Timer?

    func isVisible(for projectID: UUID) -> Bool {
        visibleByProjectID[projectID] ?? false
    }

    func applyGlassAppearance(liquidGlass: Bool) {
        let fallbackAppearance = NSApp.effectiveAppearance
        for session in sessions {
            let appearance = session.view.window != nil ? session.view.effectiveAppearance : fallbackAppearance
            session.applyTheme(TerminalTheme.current(for: appearance), liquidGlass: liquidGlass)
        }
    }

    /// Syncs `isVisible` (and clears stale terminal focus) to the currently focused terminal panel project.
    func syncVisibilityForCurrentProject() {
        let targetProjectID = store?.terminalPanelProject?.id
        let projectChanged = targetProjectID != lastSyncedPanelProjectID
        lastSyncedPanelProjectID = targetProjectID
        let nextVisible = targetProjectID.flatMap { visibleByProjectID[$0] } ?? false
        if isVisible != nextVisible {
            isVisible = nextVisible
        }
        if projectChanged, let targetProjectID {
            clearCompletionStatus(for: targetProjectID)
        }
        if let focusedID {
            let focusedProjectID = sessions.first(where: { $0.id == focusedID })?.projectID
            if !isVisible || targetProjectID == nil || focusedProjectID != targetProjectID {
                self.focusedID = nil
            }
        }
    }

    func sessions(for project: Project) -> [TerminalSession] {
        sessions.filter { $0.projectID == project.id }
    }

    func hasSessions(_ project: Project) -> Bool { sessions.contains { $0.projectID == project.id } }

    func needsAttention(_ project: Project) -> Bool { sessions.contains { $0.projectID == project.id && $0.needsAttention } }

    func completionStatus(for project: Project) -> TerminalCompletionStatus? {
        completionStatus(for: project.id)
    }

    func completionStatus(for projectID: UUID) -> TerminalCompletionStatus? {
        var combined = exitedCompletionByProjectID[projectID]
        for session in sessions where session.projectID == projectID {
            combined = TerminalCompletionStatus.merged(combined, session.completionStatus)
        }
        return combined
    }

    func isSessionInForeground(_ session: TerminalSession) -> Bool {
        guard isVisible else { return false }
        if let store {
            return store.terminalPanelProject?.id == session.projectID
        }
        return isVisible(for: session.projectID)
    }

    func recordCommandCompletion(_ status: TerminalCompletionStatus, for session: TerminalSession) {
        if isSessionInForeground(session) {
            session.completionStatus = nil
            return
        }
        session.completionStatus = status
    }

    func clearCompletionStatus(for projectID: UUID) {
        if exitedCompletionByProjectID[projectID] != nil {
            exitedCompletionByProjectID.removeValue(forKey: projectID)
        }
        for session in sessions where session.projectID == projectID && session.completionStatus != nil {
            session.completionStatus = nil
        }
    }

    var focused: TerminalSession? { focusedID.flatMap { id in sessions.first { $0.id == id } } }

    /// The terminal that commands act on: the focused one, else the one last used in this project.
    func active(for project: Project, matchingDirectory directory: URL? = nil) -> TerminalSession? {
        let own = sessions(for: project)
        if let directory {
            let targetPath = CanonicalPathCache.resolve(directory.path)
            if let focused,
               focused.projectID == project.id,
               CanonicalPathCache.resolve(focused.directory.path) == targetPath {
                return focused
            }
            if let id = lastActive[project.id],
               let session = own.first(where: { $0.id == id }),
               CanonicalPathCache.resolve(session.directory.path) == targetPath {
                return session
            }
            return own.last { CanonicalPathCache.resolve($0.directory.path) == targetPath }
        }
        if let focused, focused.projectID == project.id { return focused }
        if let id = lastActive[project.id], let session = own.first(where: { $0.id == id }) { return session }
        return own.last
    }

    // MARK: Window

    /// Follows keyboard focus, so the panel knows which terminal is live.
    func attach(to window: NSWindow) {
        focusObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            // The first responder only ever changes on the main thread, and KVO reports it there.
            MainActor.assumeIsolated {
                guard let self else { return }
                let responder = window.firstResponder
                let session = self.sessions.first { $0.view === responder }
                if self.focusedID != session?.id { self.focusedID = session?.id }
                if let session {
                    self.lastActive[session.projectID] = session.id
                    if session.needsAttention { session.needsAttention = false }
                    self.clearCompletionStatus(for: session.projectID)
                }
            }
        }
        updatePolling()
    }

    /// The running program's name and busy state are polled only while a terminal of the current project is on
    /// screen; with no terminal, a hidden panel or a covered window there is nothing to look at and no timer.
    func updatePolling() {
        let needed = isVisible && store.map { store in
            store.isWindowVisible && store.terminalPanelProject.map { hasSessions($0) } == true
        } == true
        if needed, pollTimer == nil {
            let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
            timer.tolerance = 0.5
            RunLoop.main.add(timer, forMode: .common)
            pollTimer = timer
            poll()
        } else if !needed, let timer = pollTimer {
            timer.invalidate()
            pollTimer = nil
        }
    }

    private func poll() {
        guard isVisible, let store, store.isWindowVisible, let project = store.terminalPanelProject else { return }
        for session in sessions(for: project) { session.pollForeground() }
    }

    // MARK: Actions

    /// ⌥F12 / ⌘T: show and focus the terminal for the main window's active project context, or hide it when it already has focus.
    func toggle() {
        guard AppEnvironment.hasTerminal, let store else { return }
        let target = store.resolveMainWindowTerminalTarget()
        guard let project = target.project else { return }
        let directory = target.directory ?? project.url
        let targetPath = CanonicalPathCache.resolve(directory.path)
        if isVisible,
           let focused,
           focused.projectID == project.id,
           CanonicalPathCache.resolve(focused.directory.path) == targetPath {
            hide()
        } else {
            visibleByProjectID[project.id] = true
            isVisible = true
            clearCompletionStatus(for: project.id)
            if let session = active(for: project, matchingDirectory: directory) {
                focus(session)
            } else {
                open(in: project, directory: directory)
            }
        }
    }

    func hide() {
        if let projectID = store?.terminalPanelProject?.id {
            visibleByProjectID[projectID] = false
        }
        guard isVisible else { return }
        let hadFocus = focusedID != nil
        isVisible = false
        focusedID = nil
        if hadFocus { store?.viewer.focusCanvas() }
    }

    /// Opens a new terminal beside the others and gives it the keyboard.
    @discardableResult
    func open(in project: Project, directory: URL? = nil) -> TerminalSession? {
        guard AppEnvironment.hasTerminal else { return nil }
        let session = TerminalSession(projectID: project.id, directory: directory ?? project.url,
                                      fontSize: store?.settings.terminalFontSize ?? 12,
                                      fontFamily: store?.settings.terminalFontFamily,
                                      fontWeight: store?.settings.terminalFontWeight ?? .regular)
        session.manager = self
        sessions.append(session)
        visibleByProjectID[project.id] = true
        if store == nil || store?.terminalPanelProject?.id == project.id {
            isVisible = true
            clearCompletionStatus(for: project.id)
            focus(session)
        }
        return session
    }

    func openInCurrentProject() {
        guard let store else { return }
        let target = store.resolveMainWindowTerminalTarget()
        guard let project = target.project else { return }
        open(in: project, directory: target.directory ?? project.url)
    }

    func focus(_ session: TerminalSession) {
        lastActive[session.projectID] = session.id
        clearCompletionStatus(for: session.projectID)
        if let window = session.view.window {
            window.makeFirstResponder(session.view)
        } else {
            session.wantsFocus = true // its container takes focus when SwiftUI mounts it
        }
    }

    func focusActive() {
        guard let store, let project = store.terminalPanelProject else { return }
        let targetDir = store.resolveMainWindowTerminalTarget().directory
        guard let session = active(for: project, matchingDirectory: targetDir) ?? active(for: project) else { return }
        visibleByProjectID[project.id] = true
        if !isVisible { isVisible = true }
        clearCompletionStatus(for: project.id)
        focus(session)
    }

    /// Moves focus to the neighbouring terminal. Returns false when no terminal has focus.
    func cycle(_ delta: Int) -> Bool {
        guard let focused, let project = store?.project(focused.projectID) ?? store?.terminalPanelProject else { return false }
        let own = sessions(for: project)
        guard own.count > 1, let index = own.firstIndex(where: { $0.id == focused.id }) else { return true }
        focus(own[(index + delta + own.count) % own.count])
        return true
    }

    /// Closes a terminal, asking first when that would kill a running program.
    func close(_ session: TerminalSession) {
        guard session.hasForegroundJob, let store else {
            remove(session)
            return
        }
        session.pollForeground()
        store.ask(DialogRequest(style: .caution, symbol: "terminal", title: L("Close this terminal?", "关闭这个终端？"),
                                message: L("This program is still running and will be terminated.", "这个程序仍在运行，关闭终端会终止它。"),
                                items: [.init(title: session.processName, detail: session.directory.path, symbol: "terminal")],
                                confirmTitle: L("Close Terminal", "关闭终端"),
                                onConfirm: { [weak self] in self?.remove(session) }))
    }

    /// ⌘W: closes the focused terminal. Returns false when no terminal has focus.
    func closeFocused() -> Bool {
        guard let focused else { return false }
        close(focused)
        return true
    }

    /// ⌘K: wipes the screen and scrollback, then asks the program to draw itself again.
    func clearFocused() {
        guard let session = focused ?? store?.currentProject.flatMap({ active(for: $0) }) else { return }
        session.view.feed(text: "\u{1B}[H\u{1B}[2J\u{1B}[3J")
        session.view.send(txt: "\u{0C}")
    }

    /// Types `text` into the project's active terminal without running it.
    func type(_ text: String, in project: Project) {
        guard let session = active(for: project) ?? open(in: project) else { return }
        visibleByProjectID[project.id] = true
        if store == nil || store?.terminalPanelProject?.id == project.id {
            isVisible = true
            clearCompletionStatus(for: project.id)
        }
        // A terminal that has not started yet has nothing to read the text; wait for its shell.
        let delay: TimeInterval = session.isStarted ? 0 : 0.6
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak session] in
            guard let self,
                  let session,
                  !session.hasEnded,
                  self.sessions.contains(where: { $0.id == session.id }) else {
                return
            }
            session.view.send(txt: text)
            if self.store == nil || self.store?.terminalPanelProject?.id == project.id {
                self.focus(session)
            }
        }
    }

    func insert(path: String, in project: Project) {
        type(Shell.quote(path) + " ", in: project)
    }

    func openFileLink(_ target: ExternalOpenTarget, from session: TerminalSession) {
        store?.openFileFromTerminal(target, projectID: session.projectID)
    }

    private func remove(_ session: TerminalSession) {
        session.terminate()
        sessionEnded(session)
    }

    /// The shell exited, or the terminal was closed: drop the pane and pass focus on.
    func sessionEnded(_ session: TerminalSession, exitCompletion: TerminalCompletionStatus? = nil) {
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        let wasForeground = isSessionInForeground(session)
        let pendingCompletion = TerminalCompletionStatus.merged(session.completionStatus, exitCompletion)
        let wasFocused = focusedID == session.id
        if wasFocused { focusedID = nil }
        sessions.remove(at: index)
        if !session.terminatedByUser, !wasForeground, let pendingCompletion {
            exitedCompletionByProjectID[session.projectID] = TerminalCompletionStatus.merged(
                exitedCompletionByProjectID[session.projectID],
                pendingCompletion
            )
        }
        if lastActive[session.projectID] == session.id { lastActive[session.projectID] = nil }
        let remaining = sessions.filter { $0.projectID == session.projectID }
        if let next = remaining.last {
            if wasFocused, store == nil || store?.terminalPanelProject?.id == session.projectID {
                focus(next)
            }
        } else {
            visibleByProjectID[session.projectID] = false
            if store == nil || store?.terminalPanelProject?.id == session.projectID {
                isVisible = false
                if wasFocused { store?.viewer.focusCanvas() }
            }
        }
        store?.pruneUnusedTransientTerminalHosts()
    }

    func removeAll(for project: Project) {
        let projectSessions = sessions(for: project)
        let hadFocused = focusedID.map { id in projectSessions.contains { $0.id == id } } ?? false
        for session in projectSessions {
            session.terminate()
            sessions.removeAll { $0.id == session.id }
        }
        lastActive[project.id] = nil
        visibleByProjectID.removeValue(forKey: project.id)
        exitedCompletionByProjectID.removeValue(forKey: project.id)
        if hadFocused { focusedID = nil }
        if store?.terminalPanelProject?.id == project.id {
            isVisible = false
        }
        store?.pruneUnusedTransientTerminalHosts()
    }

    /// Terminals with a program running in them, for the quit confirmation.
    var busySessions: [TerminalSession] { sessions.filter(\.hasForegroundJob) }

    func terminateAll() {
        sessions.forEach { $0.terminate() }
    }

    func applyFont(size: Double, family: String?, weight: CodeFontWeight = .regular) {
        let font = TerminalSession.font(size: size, family: family, weight: weight)
        for session in sessions {
            session.view.font = font
            session.view.invalidateCellMetricsAndHover()
        }
    }
}
