import AppKit
import CoreServices
import Darwin
import Foundation
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

// ShotPin: keeps the newest screenshot pinned in the bottom-right corner of the
// screen until you actually do something with it. Replaces the native macOS
// thumbnail, which disappears after a few seconds.

private enum Style {
    static let maxDimension: CGFloat = 220
    static let padding: CGFloat = 12
    static let corner: CGFloat = 8
    static let screenMargin: CGFloat = 18
    static let stackSpacing: CGFloat = 10
}

// MARK: - The pinned card

final class ShotView: NSView, NSDraggingSource {
    private static let copyQueue = DispatchQueue(label: "app.shotpin.copy-loader", qos: .userInitiated)

    private let file: CaptureFile
    private var url: URL { file.url }
    private var isRecording: Bool { file.isRecording }
    private let imageView = NSImageView()
    private let card = NSView()
    private let closeButton = NSButton()
    private let errorLabel = NSTextField(labelWithString: "")
    private var hideErrorWorkItem: DispatchWorkItem?
    private var mouseDownPoint: NSPoint?
    weak var panel: PinPanel?

    init(file: CaptureFile, image: NSImage, cardSize: NSSize) {
        self.file = file
        let total = NSSize(width: cardSize.width + Style.padding * 2,
                           height: cardSize.height + Style.padding * 2)
        super.init(frame: NSRect(origin: .zero, size: total))
        wantsLayer = true

        card.frame = NSRect(x: Style.padding, y: Style.padding,
                            width: cardSize.width, height: cardSize.height)
        card.wantsLayer = true
        if let layer = card.layer {
            layer.cornerRadius = Style.corner
            layer.backgroundColor = NSColor.windowBackgroundColor.cgColor
            layer.borderWidth = 1
            layer.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.35
            layer.shadowRadius = 7
            layer.shadowOffset = CGSize(width: 0, height: -2)
            layer.masksToBounds = false
        }
        addSubview(card)

        imageView.frame = card.bounds
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = Style.corner
        imageView.layer?.masksToBounds = true
        card.addSubview(imageView)

        if isRecording {
            let playBadge = NSImageView(frame: NSRect(
                x: (card.bounds.width - 44) / 2,
                y: (card.bounds.height - 44) / 2,
                width: 44,
                height: 44
            ))
            playBadge.image = NSImage(systemSymbolName: "play.circle.fill",
                                      accessibilityDescription: "Screen Recording")
            playBadge.contentTintColor = .white
            playBadge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 38,
                                                                          weight: .regular)
            playBadge.wantsLayer = true
            playBadge.layer?.shadowColor = NSColor.black.cgColor
            playBadge.layer?.shadowOpacity = 0.6
            playBadge.layer?.shadowRadius = 3
            card.addSubview(playBadge)
        }

        errorLabel.alignment = .center
        errorLabel.font = .systemFont(ofSize: 11, weight: .medium)
        errorLabel.textColor = .white
        errorLabel.maximumNumberOfLines = 2
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.frame = NSRect(x: 6, y: 6, width: card.bounds.width - 12, height: 34)
        errorLabel.wantsLayer = true
        errorLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        errorLabel.layer?.cornerRadius = 5
        errorLabel.isHidden = true
        card.addSubview(errorLabel)

        let deleteDescription = isRecording ? "Delete Recording" : "Delete Screenshot"
        let glyph = NSImage(systemSymbolName: "xmark.circle.fill",
                            accessibilityDescription: deleteDescription)
        closeButton.image = glyph
        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.contentTintColor = NSColor.systemRed
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.frame = NSRect(x: 2, y: total.height - 22, width: 20, height: 20)
        closeButton.target = self
        closeButton.action = #selector(trashFile)
        closeButton.isHidden = true
        addSubview(closeButton)

        let tracking = NSTrackingArea(rect: bounds,
                                      options: [.mouseEnteredAndExited, .activeAlways],
                                      owner: self,
                                      userInfo: nil)
        addTrackingArea(tracking)
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    /// Pins normally belong to an inactive, nonactivating panel. Accept the
    /// initial press so a single click-drag can start a cross-app file drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// ShotView is transparent, which otherwise lets AppKit treat its drag as a
    /// window move. The card owns the gesture and turns it into a file drag.
    override var mouseDownCanMoveWindow: Bool { false }

    /// The card and image view are visual-only. Keep the close button interactive,
    /// but route the rest of the thumbnail's mouse sequence through ShotView so its
    /// click and drag handling cannot be swallowed by an NSImageView/NSControl.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0, bounds.contains(point) else { return nil }
        let closePoint = closeButton.convert(point, from: self)
        if !closeButton.isHidden, closeButton.bounds.contains(closePoint) {
            return closeButton
        }
        return self
    }

    override func mouseEntered(with event: NSEvent) { closeButton.isHidden = false }
    override func mouseExited(with event: NSEvent) { closeButton.isHidden = true }

    @objc private func dismissPin() {
        guard let panel else { return }
        PinManager.shared.remove(panel)
    }

    // MARK: click to open, drag to hand the file to another app

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = event.locationInWindow
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        let now = event.locationInWindow
        if abs(now.x - start.x) < 4 && abs(now.y - start.y) < 4 { return }
        mouseDownPoint = nil
        guard file.isCurrent else { return showError("The file no longer exists") }

        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let dragImage = imageView.image ?? NSImage(size: card.bounds.size)
        item.setDraggingFrame(card.frame, contents: dragImage)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let shouldOpen = mouseDownPoint != nil && bounds.contains(point)
        mouseDownPoint = nil
        if shouldOpen {
            openFile()
        }
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    // MARK: context menu

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open", action: #selector(openFile), keyEquivalent: "")
        if !isRecording {
            menu.addItem(withTitle: "Copy Image", action: #selector(copyImage), keyEquivalent: "")
        }
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(revealInFinder), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: isRecording ? "Delete Recording" : "Delete Screenshot",
                     action: #selector(trashFile),
                     keyEquivalent: "")
        menu.addItem(withTitle: "Dismiss", action: #selector(dismissPin), keyEquivalent: "")
        menu.addItem(withTitle: "Dismiss All", action: #selector(dismissAll), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ShotPin", action: #selector(quitApp), keyEquivalent: "")
        for item in menu.items where item.action != nil { item.target = self }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func openFile() {
        guard file.isCurrent else {
            showError("The file no longer exists")
            return
        }
        if !NSWorkspace.shared.open(url) {
            showError(isRecording ? "Couldn't open the recording" : "Couldn't open the screenshot")
        }
    }

    @objc private func copyImage() {
        guard file.isCurrent,
              let contentType = UTType(filenameExtension: url.pathExtension),
              contentType.conforms(to: .image) || contentType.conforms(to: .pdf) else {
            showError("Couldn't read the screenshot")
            return
        }

        let url = url
        Self.copyQueue.async { [weak self] in
            let data = try? Data(contentsOf: url, options: .mappedIfSafe)
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.file.isCurrent, let data else {
                    self.showError("Couldn't read the screenshot")
                    return
                }

                let item = NSPasteboardItem()
                let type = NSPasteboard.PasteboardType(contentType.identifier)
                guard item.setData(data, forType: type) else {
                    self.showError("Couldn't copy the screenshot")
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                if !pasteboard.writeObjects([item]) {
                    self.showError("Couldn't copy the screenshot")
                }
            }
        }
    }

    @objc private func revealInFinder() {
        guard file.isCurrent else {
            showError("The file no longer exists")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func trashFile() {
        do {
            try file.delete()
            dismissPin()
        } catch {
            showError(isRecording ? "Couldn't delete the recording" : "Couldn't delete the screenshot")
        }
    }

    private func showError(_ message: String) {
        hideErrorWorkItem?.cancel()
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        errorLabel.superview?.addSubview(errorLabel, positioned: .above, relativeTo: nil)

        let workItem = DispatchWorkItem { [weak self] in
            self?.errorLabel.isHidden = true
        }
        hideErrorWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: workItem)
    }

    @objc private func dismissAll() { PinManager.shared.dismissAll() }

    @objc private func quitApp() { NSApp.terminate(nil) }
}

// MARK: - Floating panel

final class PinPanel: NSPanel {
    var targetDisplayID: CGDirectDisplayID

    init(file: CaptureFile, image: NSImage, screen: NSScreen) {
        self.targetDisplayID = screen.displayID

        var fit = image.size
        if fit.width <= 0 || fit.height <= 0 { fit = NSSize(width: 160, height: 100) }
        let scale = min(Style.maxDimension / fit.width, Style.maxDimension / fit.height, 1.0)
        let cardSize = NSSize(width: max(60, (fit.width * scale).rounded()),
                              height: max(48, (fit.height * scale).rounded()))
        let total = NSSize(width: cardSize.width + Style.padding * 2,
                           height: cardSize.height + Style.padding * 2)

        super.init(contentRect: NSRect(origin: .zero, size: total),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)

        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = false
        sharingType = .none

        let view = ShotView(file: file, image: image, cardSize: cardSize)
        view.panel = self
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Stack of pins

final class PinManager {
    static let shared = PinManager()
    private var panels: [PinPanel] = []

    func add(file: CaptureFile, image: NSImage, targetDisplayID: CGDirectDisplayID) {
        let screen = NSScreen.screens.first(where: { $0.displayID == targetDisplayID })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let panel = PinPanel(file: file, image: image, screen: screen)
        panels.append(panel)
        panel.alphaValue = 0
        layout()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    func remove(_ panel: PinPanel) {
        guard let index = panels.firstIndex(of: panel) else { return }
        panels.remove(at: index)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.orderOut(nil)
            self.layout()
        })
    }

    func dismissAll() {
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
    }

    /// Oldest pin sits on the bottom, newer ones stack upward. If the column runs
    /// out of room the newest ones pile on top of each other rather than walking
    /// off the top of the screen.
    func layout() {
        let availableScreens = NSScreen.screens
        guard !availableScreens.isEmpty else { return }
        let fallbackScreen = NSScreen.main ?? availableScreens[0]

        for panel in panels where !availableScreens.contains(where: { $0.displayID == panel.targetDisplayID }) {
            panel.targetDisplayID = fallbackScreen.displayID
        }

        for screen in availableScreens {
            let area = screen.visibleFrame
            var y = area.minY + Style.screenMargin
            for panel in panels where panel.targetDisplayID == screen.displayID {
                let size = panel.frame.size
                let clampedY = min(y, area.maxY - size.height - Style.screenMargin)
                let x = area.maxX - size.width - Style.screenMargin
                panel.setFrameOrigin(NSPoint(x: x, y: clampedY))
                y = clampedY + size.height + Style.stackSpacing
            }
        }
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

// MARK: - Thumbnail decoding

private enum ThumbnailLoader {
    private static let queue = DispatchQueue(label: "app.shotpin.thumbnail-loader", qos: .userInitiated)
    private static let maxPixelDimension = Int(Style.maxDimension * 2)

    static func load(_ url: URL, completion: @escaping (NSImage?) -> Void) {
        if recordingExtensions.contains(url.pathExtension.lowercased()) {
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: CGSize(width: maxPixelDimension, height: maxPixelDimension),
                scale: 1,
                representationTypes: .thumbnail
            )
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { thumbnail, _ in
                DispatchQueue.main.async { completion(thumbnail?.nsImage) }
            }
            return
        }
        queue.async {
            let image: NSImage? = autoreleasepool {
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
                    ]
                    if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                        return displayImage(from: cgImage)
                    }
                }
                return pdfThumbnail(url)
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private static func pdfThumbnail(_ url: URL) -> NSImage? {
        guard url.pathExtension.lowercased() == "pdf",
              let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: 1) else { return nil }
        let bounds = page.getBoxRect(.mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(CGFloat(maxPixelDimension) / bounds.width,
                        CGFloat(maxPixelDimension) / bounds.height,
                        1)
        let width = max(1, Int((bounds.width * scale).rounded(.up)))
        let height = max(1, Int((bounds.height * scale).rounded(.up)))
        guard let context = CGContext(data: nil,
                                      width: width,
                                      height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.concatenate(page.getDrawingTransform(.mediaBox,
                                                     rect: target,
                                                     rotate: 0,
                                                     preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let cgImage = context.makeImage() else { return nil }
        return displayImage(from: cgImage)
    }

    private static func displayImage(from cgImage: CGImage) -> NSImage {
        let pixelSize = NSSize(width: cgImage.width, height: cgImage.height)
        let scale = min(Style.maxDimension / pixelSize.width,
                        Style.maxDimension / pixelSize.height,
                        1)
        let displaySize = NSSize(width: pixelSize.width * scale,
                                 height: pixelSize.height * scale)
        return NSImage(cgImage: cgImage, size: displaySize)
    }
}

// MARK: - Directory watching

private func watcherCallback(stream: ConstFSEventStreamRef,
                             info: UnsafeMutableRawPointer?,
                             numEvents: Int,
                             eventPaths: UnsafeMutableRawPointer,
                             flags: UnsafePointer<FSEventStreamEventFlags>,
                             ids: UnsafePointer<FSEventStreamEventId>) {
    guard let info else { return }
    let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
    guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
    let events = (0..<min(numEvents, paths.count)).map {
        DirectoryWatcher.Event(path: paths[$0], flags: flags[$0])
    }
    watcher.receive(events)
}

final class DirectoryWatcher {
    struct Event {
        let path: String
        let flags: FSEventStreamEventFlags

        var isFile: Bool { flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 }
        var isRemovedOrRenamed: Bool {
            flags & UInt32(kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed) != 0
        }
        var isCreatedOrUpdated: Bool {
            flags & UInt32(kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemModified) != 0
        }
        var requiresRescan: Bool {
            flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
                | kFSEventStreamEventFlagEventIdsWrapped
                | kFSEventStreamEventFlagRootChanged) != 0
        }
    }

    enum WatchError: LocalizedError {
        case creationFailed(String)
        case startFailed(String)

        var errorDescription: String? {
            switch self {
            case .creationFailed(let path): return "Could not create an FSEvents stream for \(path)"
            case .startFailed(let path): return "Could not start the FSEvents stream for \(path)"
            }
        }
    }

    let handler: ([Event]) -> Void
    private var stream: FSEventStreamRef?

    init(path: String, handler: @escaping ([Event]) -> Void) throws {
        self.handler = handler
        var context = FSEventStreamContext(version: 0,
                                          info: Unmanaged.passUnretained(self).toOpaque(),
                                          retain: nil,
                                          release: nil,
                                          copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagWatchRoot)
        guard let created = FSEventStreamCreate(kCFAllocatorDefault,
                                               watcherCallback,
                                               &context,
                                               [path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               0.15,
                                               flags) else { throw WatchError.creationFailed(path) }
        stream = created
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            stream = nil
            throw WatchError.startFailed(path)
        }
    }

    fileprivate func receive(_ events: [Event]) { handler(events) }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var watcher: DirectoryWatcher?
    private var watchedDirectory: URL?
    private var watcherRefreshTimer: Timer?
    private var terminationSignalSources: [DispatchSourceSignal] = []
    private var terminationPending = false
    private var pending = Set<CaptureFile>()
    private var handled = HandledCaptures()
    private let recordingQueue = DispatchQueue(label: "app.shotpin.recording-check", qos: .utility)

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try CaptureWorkspace.shared.begin()
        } catch {
            NSLog("ShotPin: could not create private capture workspace: %@", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        installTerminationSignalHandlers()
        guard configureWatcher(force: true) else {
            NSApp.terminate(nil)
            return
        }
        do {
            try CaptureWorkspace.shared.activate()
        } catch {
            NSLog("ShotPin: could not redirect screenshots: %@", error.localizedDescription)
            NSApp.terminate(nil)
            return
        }
        CaptureWorkspace.shared.cleanupStaleWorkspaces()
        watcherRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard CaptureWorkspace.shared.maintainRedirect() else {
                NSApp.terminate(nil)
                return
            }
            CaptureWorkspace.shared.cleanupStaleWorkspaces()
            self?.configureWatcher(force: false)
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { _ in
            DispatchQueue.main.async { PinManager.shared.layout() }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminationPending else { return .terminateLater }
        terminationPending = true
        watcherRefreshTimer?.invalidate()
        watcher = nil
        pending.removeAll()
        CaptureWorkspace.shared.end {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// launchctl normally stops agents with SIGTERM. Convert that signal into a
    /// normal AppKit termination so the capture location is always restored.
    private func installTerminationSignalHandlers() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            terminationSignalSources.append(source)
        }
    }

    @discardableResult
    private func configureWatcher(force: Bool) -> Bool {
        guard let directory = CaptureWorkspace.shared.directory?.standardizedFileURL else { return false }
        guard force || directory != watchedDirectory || watcher == nil else { return true }
        watcher = nil
        watchedDirectory = directory
        do {
            watcher = try DirectoryWatcher(path: directory.path) { [weak self] events in
                self?.receive(events)
            }
            NSLog("ShotPin: watching %@", directory.path)
            // The stream starts at "now", so scan after it is live to close the
            // redirect-to-watcher startup gap without losing intervening captures.
            rescanWatchedDirectory()
            return true
        } catch {
            NSLog("ShotPin: watcher unavailable for %@: %@; retrying", directory.path, error.localizedDescription)
            return false
        }
    }

    private func receive(_ events: [DirectoryWatcher.Event]) {
        if events.contains(where: \DirectoryWatcher.Event.requiresRescan) {
            NSLog("ShotPin: FSEvents reported dropped or invalidated events; rescanning")
            if !configureWatcher(force: true) { rescanWatchedDirectory() }
        }
        for event in events where event.isFile {
            if event.isRemovedOrRenamed {
                handled.forgetIfStale(URL(fileURLWithPath: event.path).standardizedFileURL)
            }
            if event.isCreatedOrUpdated { consider(path: event.path) }
        }
    }

    private func rescanWatchedDirectory() {
        guard let directory = watchedDirectory,
              let contents = try? shotFileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
              ) else { return }
        handled.retainPaths(Set(contents.map { $0.standardizedFileURL }))
        for url in contents { consider(path: url.path) }
    }

    private func consider(path: String) {
        guard let directory = watchedDirectory else { return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // FSEvents watches directory trees. Screenshots only land directly in the
        // configured destination, so accepting descendants catches unrelated files.
        guard url.deletingLastPathComponent() == directory else { return }
        let name = url.lastPathComponent
        guard !name.hasPrefix("."), watchedExtensions.contains(url.pathExtension.lowercased()) else { return }
        guard let file = CaptureFile(url), !handled.contains(file),
              pending.insert(file).inserted else { return }
        let pointer = NSEvent.mouseLocation
        let targetDisplayID = NSScreen.screens.first(where: { $0.frame.contains(pointer) })?.displayID
            ?? NSScreen.main?.displayID
            ?? NSScreen.screens.first?.displayID
            ?? 0
        check(file, display: targetDisplayID)
    }

    private func check(_ file: CaptureFile, display: CGDirectDisplayID,
                       lastSize: Int = -1, stable: Int = 0, attempt: Int = 0) {
        guard pending.contains(file) else { return }
        guard file.isCurrent,
              let size = try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            pending.remove(file)
            return
        }
        let samples = size > 0 && size == lastSize ? stable + 1 : 0
        if samples >= 2 {
            if !file.isRecording {
                decode(file, display: display)
                return
            }
            // lsof can take hundreds of milliseconds. Never wait for it on AppKit's queue.
            recordingQueue.async { [weak self] in
                let closed = isFileOpen(file.url) == false
                DispatchQueue.main.async {
                    guard let self, self.pending.contains(file) else { return }
                    if closed {
                        self.decode(file, display: display)
                    } else {
                        self.retry(file, display: display, lastSize: size, stable: samples, attempt: attempt)
                    }
                }
            }
        } else if attempt >= 20 && (size == 0 || !file.isRecording) {
            // A later write will generate another event, including for empty movies.
            pending.remove(file)
        } else {
            retry(file, display: display, lastSize: size, stable: samples, attempt: attempt)
        }
    }

    private func retry(_ file: CaptureFile, display: CGDirectDisplayID,
                       lastSize: Int, stable: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.check(file, display: display, lastSize: lastSize, stable: stable, attempt: attempt + 1)
        }
    }

    private func decode(_ file: CaptureFile, display: CGDirectDisplayID, attempt: Int = 0) {
        guard pending.contains(file), file.isCurrent else {
            pending.remove(file)
            return
        }
        ThumbnailLoader.load(file.url) { [weak self] image in
            guard let self, self.pending.contains(file) else { return }
            guard file.isCurrent else {
                self.pending.remove(file)
                return
            }
            if let image, image.size.width > 0, image.size.height > 0 {
                self.pending.remove(file)
                self.handled.insert(file)
                PinManager.shared.add(file: file, image: image, targetDisplayID: display)
            } else if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.decode(file, display: display, attempt: attempt + 1)
                }
            } else {
                self.pending.remove(file)
            }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
