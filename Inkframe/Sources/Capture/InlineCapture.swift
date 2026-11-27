import Cocoa
import ScreenCaptureKit
import UniformTypeIdentifiers

/// flameshot-style capture: freeze the focused display, select, annotate in place, Cmd+C to copy.
/// Nothing is written to disk unless the user explicitly saves.
final class InlineCaptureController {
    var onPin: ((NSImage) -> Void)?
    private var session: InlineCaptureSession?
    private var screen: NSScreen?
    private var previousApp: NSRunningApplication?
    private var starting = false

    func start() {
        guard session == nil, !starting, let screen = Self.focusedScreen() else { return }
        previousApp = NSWorkspace.shared.frontmostApplication
        open(screen, selection: nil)
    }

    /// Freezes `screen` and shows the overlay there, replacing the current session only once the capture succeeded.
    private func open(_ screen: NSScreen, selection: NSRect?) {
        starting = true
        let requester = session
        Task { @MainActor [weak self] in
            defer { self?.starting = false }
            do {
                let frozen = try await Self.captureDisplay(screen)
                // Esc during a switch ends the capture; a late frame must not reopen it.
                guard let self, self.session === requester else { return }
                self.present(frozen: frozen, screen: screen, selection: selection)
            } catch {
                Toast.show(message: "Capture failed. Check Screen Recording permission.", style: .error)
            }
        }
    }

    private func present(frozen: CGImage, screen: NSScreen, selection: NSRect?) {
        session?.close()
        let session = InlineCaptureSession(frozen: frozen, screen: screen, selection: selection)
        session.onPin = { [weak self] image in self?.onPin?(image) }
        session.onSwitchDisplay = { [weak self] selection in self?.switchDisplay(carrying: selection) }
        session.onFinished = { [weak self] in
            guard let self else { return }
            // Dropping the session releases the frozen full-display image.
            self.session = nil
            self.screen = nil
            if let app = self.previousApp, !app.isTerminated { app.activate() }
            self.previousApp = nil
        }
        self.session = session
        self.screen = screen
        session.show()
    }

    private func switchDisplay(carrying selection: NSRect?) {
        let screens = NSScreen.screens
        guard screens.count > 1 else {
            Toast.show(message: "Only one display", style: .info)
            return
        }
        guard !starting, let current = screen else { return }
        let index = screens.firstIndex(of: current) ?? 0
        open(screens[(index + 1) % screens.count], selection: selection)
    }

    /// The display holding the frontmost app's frontmost window; the cursor's display as fallback.
    static func focusedScreen() -> NSScreen? {
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in windows {
                guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                      (info[kCGWindowLayer as String] as? Int) == 0,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict) else { continue }
                // Window bounds are CG global (top-left origin); NSScreen frames are bottom-left.
                let center = NSPoint(x: bounds.midX, y: NSScreen.primaryHeight - bounds.midY)
                if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                    return screen
                }
            }
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
    }

    static func captureDisplay(_ screen: NSScreen) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
            throw CaptureError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = screen.backingScaleFactor
        config.width = Int(screen.frame.width * scale)
        config.height = Int(screen.frame.height * scale)
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

// MARK: - Session

final class InlineCaptureSession: NSObject {
    var onPin: ((NSImage) -> Void)?
    var onFinished: (() -> Void)?
    var onSwitchDisplay: ((NSRect?) -> Void)?

    private let frozen: CGImage
    private let window: InlineOverlayWindow
    private let canvas: InlineCanvas
    private let dimView: SelectionDimView
    private let toolbar = InlineToolbar()
    private let hoverLabel = NSTextField(labelWithString: "")
    private var settingsPanel: ToolSettingsPanel?
    private var settings = InlineToolSettings.load()
    private var finished = false
    private var isScanning = false

    init(frozen: CGImage, screen: NSScreen, selection: NSRect? = nil) {
        self.frozen = frozen
        let bounds = NSRect(origin: .zero, size: screen.frame.size)
        window = InlineOverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        canvas = InlineCanvas(frame: bounds)
        dimView = SelectionDimView(frame: bounds)
        super.init()

        let container = NSView(frame: bounds)
        container.wantsLayer = true
        let background = NSImageView(frame: bounds)
        background.image = NSImage(cgImage: frozen, size: bounds.size)
        background.imageScaling = .scaleAxesIndependently
        container.addSubview(background)

        canvas.baseImage = NSImage(cgImage: frozen, size: bounds.size)
        canvas.drawsBaseImage = false
        canvas.currentColor = settings.color
        canvas.currentLineWidth = settings.lineWidth
        canvas.currentFontSize = settings.fontSize
        canvas.currentTool = .select
        container.addSubview(canvas)

        dimView.pixelScale = CGFloat(frozen.width) / bounds.width
        container.addSubview(dimView)

        toolbar.isHidden = true
        toolbar.setActiveTool(.select, filled: false)
        toolbar.setColor(settings.color)
        container.addSubview(toolbar)

        hoverLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hoverLabel.textColor = .white
        hoverLabel.drawsBackground = true
        hoverLabel.backgroundColor = NSColor.black.withAlphaComponent(0.8)
        hoverLabel.isHidden = true
        container.addSubview(hoverLabel)

        window.contentView = container
        window.level = .screenSaver
        window.isOpaque = true
        window.backgroundColor = .black
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        canvas.onSelectionChanged = { [weak self] in self?.selectionChanged() }
        canvas.onCopy = { [weak self] in self?.copyAndClose() }
        canvas.onSave = { [weak self] in self?.saveAndClose() }
        canvas.onCancel = { [weak self] in self?.finish() }
        canvas.onSwitchDisplay = { [weak self] in self?.requestSwitchDisplay() }
        toolbar.onAction = { [weak self] action in self?.handle(action) }
        toolbar.onHover = { [weak self] hover in self?.showHoverLabel(hover) }
        toolbar.onSettings = { [weak self] action, frame in self?.openSettings(action, anchor: frame) }
        canvas.onPointerDown = { [weak self] in self?.hideSettings() }
        canvas.onLineWidthChanged = { [weak self] width in
            guard let self else { return }
            self.settings.lineWidth = width
            self.settings.save()
        }
        if let selection { canvas.restoreSelection(selection) }
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }

    private func selectionChanged() {
        dimView.selection = canvas.selection
        guard let selection = canvas.selection, !canvas.isAdjustingSelection else {
            toolbar.isHidden = true
            hoverLabel.isHidden = true
            hideSettings()
            return
        }
        toolbar.position(for: selection, in: canvas.bounds)
        toolbar.isHidden = false
    }

    private func handle(_ action: InlineToolbar.Action) {
        switch action {
        case .tool(let tool, let filled):
            canvas.endTextEditing()
            canvas.currentTool = tool
            canvas.currentFilled = filled
            toolbar.setActiveTool(tool, filled: filled)
            hideSettings()
        case .color:
            if settingsPanel == nil {
                showSettings(for: canvas.currentTool, anchor: toolbar.colorButtonFrame)
            } else {
                hideSettings()
            }
        case .autoRedact:
            autoRedact()
        case .copyText:
            copyText()
        case .undo:
            canvas.endTextEditing()
            canvas.performUndo()
        case .redo:
            canvas.endTextEditing()
            canvas.performRedo()
        case .copy:
            copyAndClose()
        case .save:
            saveAndClose()
        case .pin:
            pinAndClose()
        case .close:
            finish()
        }
        window.makeFirstResponder(canvas)
    }

    private func autoRedact() {
        guard !isScanning, let captured = canvas.selection, let image = renderSelection() else { return }
        isScanning = true
        Toast.show(message: "Scanning…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try AutoRedact.redactions(in: image, selection: captured) }
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                // Cleared on the failure path too, or a Vision error would lock copy/save/pin for good.
                self.isScanning = false
                switch result {
                case .failure:
                    Toast.show(message: "Text recognition failed. Nothing redacted.", style: .error)
                case .success(let rects):
                    guard self.canvas.selection == captured else {
                        Toast.show(message: "Selection changed. Run again.", style: .info)
                        return
                    }
                    self.canvas.addAnnotations(rects.map { rect in
                        let annotation = Annotation(toolType: .redact)
                        annotation.rect = rect
                        return annotation
                    })
                    Toast.show(message: rects.isEmpty ? "No matches found. Review manually."
                                                      : "Redacted \(rects.count) matches. Review before sharing.",
                               style: .info)
                }
            }
        }
    }

    private func copyText() {
        guard !isScanning, let image = renderSelection() else { return }
        isScanning = true
        Toast.show(message: "Reading text…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Correction on: the point is readable prose, unlike auto-redact which hunts raw tokens.
            let result = Result { try TextRecognizer.lines(in: image, languageCorrection: true) }
            DispatchQueue.main.async {
                guard let self, !self.finished else { return }
                self.isScanning = false
                switch result {
                case .failure:
                    Toast.show(message: "Text recognition failed", style: .error)
                case .success(let lines) where lines.isEmpty:
                    Toast.show(message: "No text found", style: .info)
                case .success(let lines):
                    let text = lines.compactMap(\.candidates.first).joined(separator: "\n")
                    guard Clipboard.write([text as NSString]) else {
                        Toast.show(message: "Copy failed", style: .error)
                        return
                    }
                    self.finish()
                    Toast.show(message: lines.count == 1 ? "Copied 1 line of text" : "Copied \(lines.count) lines of text")
                }
            }
        }
    }

    /// Output is blocked mid-scan so a half-redacted capture cannot leave the app.
    private func blockedByScan() -> Bool {
        guard isScanning else { return false }
        Toast.show(message: "Scanning, try again in a moment", style: .info)
        return true
    }

    private func openSettings(_ action: InlineToolbar.Action, anchor: NSRect) {
        if case .tool = action { handle(action) }
        guard canvas.currentTool != .redact else { return }
        showSettings(for: canvas.currentTool, anchor: anchor)
    }

    /// Names the hovered button just above the toolbar, or below it when there is no room.
    private func showHoverLabel(_ hover: (String, NSRect)?) {
        guard let (tip, buttonFrame) = hover, !toolbar.isHidden, settingsPanel == nil else {
            hoverLabel.isHidden = true
            return
        }
        hoverLabel.stringValue = " \(tip) "
        hoverLabel.sizeToFit()
        let anchor = toolbar.convert(buttonFrame, to: toolbar.superview)
        var origin = NSPoint(x: anchor.midX - hoverLabel.frame.width / 2, y: toolbar.frame.maxY + 6)
        if origin.y + hoverLabel.frame.height > canvas.bounds.maxY {
            origin.y = toolbar.frame.minY - hoverLabel.frame.height - 6
        }
        origin.x = min(max(origin.x, 8), canvas.bounds.maxX - hoverLabel.frame.width - 8)
        hoverLabel.setFrameOrigin(origin)
        hoverLabel.isHidden = false
    }

    // MARK: Tool settings

    private func showSettings(for tool: AnnotationToolType, anchor buttonFrame: NSRect) {
        hideSettings()
        let panel = ToolSettingsPanel(settings: settings, editsFontSize: tool == .text)
        panel.onChange = { [weak self] updated in self?.apply(updated) }
        let anchor = toolbar.convert(buttonFrame, to: toolbar.superview)
        var origin = NSPoint(x: anchor.midX - panel.frame.width / 2, y: toolbar.frame.maxY + 8)
        if origin.y + panel.frame.height > canvas.bounds.maxY { origin.y = toolbar.frame.minY - panel.frame.height - 8 }
        origin.x = min(max(origin.x, 8), canvas.bounds.maxX - panel.frame.width - 8)
        panel.setFrameOrigin(origin)
        toolbar.superview?.addSubview(panel)
        settingsPanel = panel
        hoverLabel.isHidden = true
    }

    private func hideSettings() {
        settingsPanel?.removeFromSuperview()
        settingsPanel = nil
    }

    private func apply(_ updated: InlineToolSettings) {
        settings = updated
        settings.save()
        canvas.currentColor = updated.color
        canvas.currentLineWidth = updated.lineWidth
        canvas.currentFontSize = updated.fontSize
        toolbar.setColor(updated.color)
    }

    // MARK: Output

    private func copyAndClose() {
        guard !blockedByScan() else { return }
        guard let image = renderSelection(), let png = Self.pngData(image) else { return }
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        // Some apps only read TIFF from the pasteboard.
        if let tiff = NSBitmapImageRep(cgImage: image).tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        guard Clipboard.write([item]) else {
            Toast.show(message: "Copy failed")
            return
        }
        finish()
        Toast.show(message: "Copied to clipboard")
    }

    private func saveAndClose() {
        guard !blockedByScan() else { return }
        guard let image = renderSelection(), let png = Self.pngData(image) else { return }
        do {
            let url = try Self.writeExclusive(png, in: Defaults.shared.saveLocation)
            Defaults.shared.addRecentCapture(url)
            finish()
            Toast.show(message: "Saved to \(url.deletingLastPathComponent().lastPathComponent)")
        } catch {
            Toast.show(message: "Could not save the screenshot", style: .error)
        }
    }

    private func pinAndClose() {
        guard !blockedByScan() else { return }
        guard let image = renderSelection(), let selection = canvas.selection else { return }
        let pinned = NSImage(cgImage: image, size: selection.size)
        finish()
        onPin?(pinned)
    }

    private func finish() {
        guard !finished else { return }
        close()
        onFinished?()
    }

    /// Tears the overlay down without ending the capture, so the previous app is not reactivated on a display switch.
    func close() {
        finished = true
        hideSettings()
        window.orderOut(nil)
        window.contentView = nil
    }

    private func requestSwitchDisplay() {
        // Annotations are drawn over this display's pixels; switching would drop them.
        guard canvas.annotations.isEmpty else {
            Toast.show(message: "Clear annotations to switch display", style: .info)
            return
        }
        guard !blockedByScan() else { return }
        canvas.endTextEditing()
        onSwitchDisplay?(canvas.selection)
    }

    /// Crops the frozen display to the selection at full pixel resolution and composites the annotations.
    private func renderSelection() -> CGImage? {
        canvas.endTextEditing()
        guard let selection = canvas.selection?.intersection(canvas.bounds),
              selection.width >= 1, selection.height >= 1 else { return nil }
        let scale = CGFloat(frozen.width) / canvas.bounds.width
        let pixelRect = CGRect(x: selection.minX * scale, y: selection.minY * scale,
                               width: selection.width * scale, height: selection.height * scale).integral
        let space = frozen.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: Int(pixelRect.width), height: Int(pixelRect.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: -pixelRect.minX, y: -pixelRect.minY)
        context.draw(frozen, in: CGRect(x: 0, y: 0, width: frozen.width, height: frozen.height))
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        canvas.drawAnnotations(in: context)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    /// PNG with no metadata beyond what ImageIO requires.
    static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Creates the file with O_EXCL and mode 0600 in one step, so it never overwrites and is never world-readable.
    static func writeExclusive(_ data: Data, in directory: URL, now: Date = Date()) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Screenshot \(formatter.string(from: now))"
        for attempt in 0..<20 {
            let name = attempt == 0 ? "\(base).png" : "\(base) (\(attempt + 1)).png"
            let url = directory.appendingPathComponent(name)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if fd < 0 {
                if errno == EEXIST { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            return url
        }
        throw POSIXError(.EEXIST)
    }
}

// MARK: - Window

final class InlineOverlayWindow: NSWindow {
    // Borderless windows refuse key status by default, which would drop every keystroke.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Canvas

fileprivate enum SelectionHandle: CaseIterable {
    case bottomLeft, bottom, bottomRight, right, topRight, top, topLeft, left
}

/// Annotation canvas spanning the whole display; the selection only decides what gets exported.
final class InlineCanvas: AnnotationCanvas {
    private enum Drag {
        case none
        case creating(NSPoint)
        case moving(NSPoint)
        case resizing(SelectionHandle, NSRect)
    }

    private(set) var selection: NSRect? {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private(set) var isAdjustingSelection = false
    var onSelectionChanged: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onCancel: (() -> Void)?
    var onLineWidthChanged: ((CGFloat) -> Void)?
    var onPointerDown: (() -> Void)?
    var onSwitchDisplay: (() -> Void)?

    private var drag: Drag = .none {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    private var scrollAccumulator: CGFloat = 0
    private static let handleRadius: CGFloat = 8
    private static let minimumSide: CGFloat = 3

    fileprivate static func handlePoints(_ r: NSRect) -> [(SelectionHandle, NSPoint)] {
        [
            (.bottomLeft, NSPoint(x: r.minX, y: r.minY)), (.bottom, NSPoint(x: r.midX, y: r.minY)),
            (.bottomRight, NSPoint(x: r.maxX, y: r.minY)), (.right, NSPoint(x: r.maxX, y: r.midY)),
            (.topRight, NSPoint(x: r.maxX, y: r.maxY)), (.top, NSPoint(x: r.midX, y: r.maxY)),
            (.topLeft, NSPoint(x: r.minX, y: r.maxY)), (.left, NSPoint(x: r.minX, y: r.midY)),
        ]
    }

    /// Commits an in-progress text annotation by taking first responder back from the field editor.
    func endTextEditing() {
        window?.makeFirstResponder(self)
    }

    override var currentTool: AnnotationToolType {
        didSet { window?.invalidateCursorRects(for: self) }
    }

    // Output is cropped to the selection, so annotations are clipped on screen too and nothing shows that won't be kept.
    override func draw(_ dirtyRect: NSRect) {
        guard let selection else { return super.draw(dirtyRect) }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: selection).setClip()
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
    }

    // AppKit gives the last added rect priority, so the order mirrors mouseDown in reverse: crosshair, move, resize.
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
        if case .creating = drag { return }
        guard let selection else { return }
        if currentTool == .select {
            let moving: Bool
            if case .moving = drag { moving = true } else { moving = false }
            addCursorRect(selection, cursor: moving ? .closedHand : .openHand)
        }
        let side = Self.handleRadius * 2
        for (handle, point) in Self.handlePoints(selection) {
            let rect = NSRect(x: point.x - Self.handleRadius, y: point.y - Self.handleRadius, width: side, height: side)
            addCursorRect(rect, cursor: Self.resizeCursor(for: handle))
        }
    }

    private static func resizeCursor(for handle: SelectionHandle) -> NSCursor {
        if #available(macOS 15, *) {
            let position: NSCursor.FrameResizePosition
            switch handle {
            case .bottomLeft: position = .bottomLeft
            case .bottom: position = .bottom
            case .bottomRight: position = .bottomRight
            case .right: position = .right
            case .topRight: position = .topRight
            case .top: position = .top
            case .topLeft: position = .topLeft
            case .left: position = .left
            }
            return .frameResize(position: position, directions: .all)
        }
        switch handle {
        case .left, .right: return .resizeLeftRight
        case .top, .bottom: return .resizeUpDown
        // macOS 14 has no public diagonal resize cursor.
        case .bottomLeft, .bottomRight, .topLeft, .topRight: return .crosshair
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onPointerDown?()
        let point = clamp(convert(event.locationInWindow, from: nil))
        guard let current = selection else {
            beginCreating(at: point)
            return
        }
        if let handle = handle(at: point, in: current) {
            endTextEditing()
            begin(.resizing(handle, current))
            return
        }
        if current.contains(point) {
            if currentTool == .select, !annotations.contains(where: { $0.hitTest(point: point) }) {
                endTextEditing()
                begin(.moving(point))
                return
            }
            super.mouseDown(with: event)
            return
        }
        // Outside the selection a new one starts only while nothing is drawn, so a stray click can't discard work.
        if annotations.isEmpty {
            beginCreating(at: point)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = clamp(convert(event.locationInWindow, from: nil))
        switch drag {
        case .none:
            super.mouseDragged(with: event)
        case .creating(let start):
            var rect = NSRect(x: min(start.x, point.x), y: min(start.y, point.y),
                              width: abs(point.x - start.x), height: abs(point.y - start.y))
            if NSEvent.modifierFlags.contains(.shift) {
                let side = max(rect.width, rect.height)
                rect.size = NSSize(width: side, height: side)
            }
            selection = rect.intersection(bounds)
            onSelectionChanged?()
        case .moving(let last):
            guard var rect = selection else { return }
            rect.origin.x = min(max(rect.origin.x + point.x - last.x, 0), bounds.width - rect.width)
            rect.origin.y = min(max(rect.origin.y + point.y - last.y, 0), bounds.height - rect.height)
            selection = rect
            drag = .moving(point)
            onSelectionChanged?()
        case .resizing(let handle, let original):
            selection = Self.resized(original, handle: handle, to: point)
            onSelectionChanged?()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .none = drag {
            super.mouseUp(with: event)
            return
        }
        drag = .none
        isAdjustingSelection = false
        if let s = selection, s.width < Self.minimumSide || s.height < Self.minimumSide {
            selection = nil
        }
        onSelectionChanged?()
    }

    /// Scroll changes stroke thickness, as in flameshot.
    override func scrollWheel(with event: NSEvent) {
        scrollAccumulator += event.scrollingDeltaY
        guard abs(scrollAccumulator) >= 4 else { return }
        currentLineWidth = InlineToolSettings.clamp(currentLineWidth + (scrollAccumulator > 0 ? 1 : -1),
                                                    to: InlineToolSettings.lineWidthRange)
        scrollAccumulator = 0
        onLineWidthChanged?(currentLineWidth)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.type == .keyDown, flags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c":
            onCopy?()
            return true
        case "s":
            onSave?()
            return true
        case "z":
            endTextEditing()
            if flags.contains(.shift) { performRedo() } else { performUndo() }
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onCancel?()      // Esc
        case 36, 76: onCopy?()    // Return, keypad Enter
        case 48: onSwitchDisplay?() // Tab
        default: super.keyDown(with: event)
        }
    }

    /// Carries a selection over from another display, which may be smaller than the one it was drawn on.
    func restoreSelection(_ rect: NSRect) {
        let clamped = rect.intersection(bounds)
        selection = clamped.width < Self.minimumSide || clamped.height < Self.minimumSide ? nil : clamped
        onSelectionChanged?()
    }

    private func beginCreating(at point: NSPoint) {
        endTextEditing()
        selection = NSRect(origin: point, size: .zero)
        begin(.creating(point))
    }

    private func begin(_ newDrag: Drag) {
        drag = newDrag
        isAdjustingSelection = true
        onSelectionChanged?()
    }

    private func handle(at point: NSPoint, in rect: NSRect) -> SelectionHandle? {
        Self.handlePoints(rect).first { hypot($0.1.x - point.x, $0.1.y - point.y) <= Self.handleRadius }?.0
    }

    private func clamp(_ p: NSPoint) -> NSPoint {
        NSPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    fileprivate static func resized(_ r: NSRect, handle: SelectionHandle, to p: NSPoint) -> NSRect {
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        switch handle {
        case .bottomLeft: minX = p.x; minY = p.y
        case .bottom: minY = p.y
        case .bottomRight: maxX = p.x; minY = p.y
        case .right: maxX = p.x
        case .topRight: maxX = p.x; maxY = p.y
        case .top: maxY = p.y
        case .topLeft: minX = p.x; maxY = p.y
        case .left: minX = p.x
        }
        return NSRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY))
    }
}

// MARK: - Dim layer

/// Dims everything outside the selection and draws its border, handles and pixel size. Never takes mouse events.
final class SelectionDimView: NSView {
    var selection: NSRect? { didSet { needsDisplay = true } }
    var pixelScale: CGFloat = 1

    // Not the system monospaced font: on macOS 27.2.1 measuring with it intermittently throws inside CoreText
    // (ApplyFont, "attempt to insert nil object") and the uncaught ObjC exception kills the app mid-selection.
    private static let labelAttributes: [NSAttributedString.Key: Any] = [
        .foregroundColor: NSColor.white,
        .font: NSFont(name: "Menlo", size: 11) ?? NSFont.userFixedPitchFont(ofSize: 11) ?? NSFont.systemFont(ofSize: 11),
    ]

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dim = NSColor.black.withAlphaComponent(0.45)
        guard let selection, selection.width > 0, selection.height > 0 else {
            dim.setFill()
            bounds.fill()
            return
        }
        let mask = NSBezierPath(rect: bounds)
        mask.append(NSBezierPath(rect: selection))
        mask.windingRule = .evenOdd
        dim.setFill()
        mask.fill()

        InlineToolbar.accent.setStroke()
        let border = NSBezierPath(rect: selection)
        border.lineWidth = 1.5
        border.stroke()

        InlineToolbar.accent.setFill()
        for (_, point) in InlineCanvas.handlePoints(selection) {
            NSBezierPath(ovalIn: NSRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)).fill()
        }

        let label = "\(Int((selection.width * pixelScale).rounded())) × \(Int((selection.height * pixelScale).rounded()))"
        let attrs = Self.labelAttributes
        let size = (label as NSString).size(withAttributes: attrs)
        var origin = NSPoint(x: selection.minX, y: selection.maxY + 6)
        if origin.y + size.height > bounds.maxY { origin.y = selection.maxY - size.height - 6 }
        let background = NSRect(x: origin.x, y: origin.y, width: size.width + 10, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: background, xRadius: 4, yRadius: 4).fill()
        (label as NSString).draw(at: NSPoint(x: origin.x + 5, y: origin.y + 2), withAttributes: attrs)
    }
}
