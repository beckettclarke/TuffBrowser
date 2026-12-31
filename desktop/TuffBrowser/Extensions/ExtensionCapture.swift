import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import WebKit

/// Native backing for Chrome's `chrome.tabCapture` (`capture`, `getCapturedTabs`,
/// `getMediaStreamId`, `onStatusChanged`) and `chrome.desktopCapture` (`chooseDesktopMedia`,
/// `cancelChooseDesktopMedia`).
///
/// - Source selection uses Tuff's custom `Prompt` card with selectable choices (never a native
///   dialog), and `cancelChooseDesktopMedia` withdraws the active prompt immediately.
/// - Streams produce live frames from the selected tab (`WKWebView.takeSnapshot`) or
///   screen/window (`ScreenCaptureKit`), which the compatibility shim (and consumer-tab bridge)
///   paints onto an offscreen canvas exposed as a real `MediaStream` via `canvas.captureStream()`.
final class ExtensionCapture: NSObject, WKScriptMessageHandlerWithReply {
    static let shared = ExtensionCapture()
    static let handlerName = "tuffCapture"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    enum Source {
        case tab(Tab)
        case screen(CGDirectDisplayID)
        case window(CGWindowID)

        var isTab: Bool {
            if case .tab = self { return true }
            return false
        }
    }

    struct StreamToken {
        let id: String
        let source: Source
        let extensionID: String
        let consumerTab: Tab?
        let canRequestAudioTrack: Bool
        let createdAt: Date
    }

    final class ActiveCapture {
        let id: String
        let extensionID: String
        let source: Source
        weak var tab: Tab?
        let maxWidth: Int
        let maxHeight: Int
        var status: String = "active"
        var fullscreen: Bool = false

        init(id: String, extensionID: String, source: Source, maxWidth: Int, maxHeight: Int) {
            self.id = id
            self.extensionID = extensionID
            self.source = source
            if case .tab(let t) = source { self.tab = t }
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
        }
    }

    /// Minted `streamId` tokens waiting to be consumed by `getUserMedia`.
    private var tokens: [String: StreamToken] = [:]
    /// Live capture sessions keyed by capture ID.
    private var captures: [String: ActiveCapture] = [:]
    /// Open `desktopCapture.chooseDesktopMedia` prompts keyed by `(extensionID, requestID)`.
    private var pendingDesktopPrompts: [String: UUID] = [:]

    func hasActiveCapture(extensionID: String) -> Bool {
        captures.values.contains { $0.extensionID == extensionID }
            || pendingDesktopPrompts.keys.contains { $0.hasPrefix(extensionID + ":") }
    }
    private let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private var consumerScript: WKUserScript?
    private static let removeSelector = NSSelectorFromString("_removeUserScript:")
    private static let encodingQueue = DispatchQueue(label: "Tuff.ExtensionCapture.encoding", qos: .userInitiated)

    // MARK: Consumer-tab getUserMedia bridge

    /// Attaches the message handler to web tabs; injects the tiny `getUserMedia` wrapper only when
    /// a consumer-tab token is active (zero overhead on normal browsing).
    func attach(_ controller: WKUserContentController) {
        controllers.add(controller)
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
        if let consumerScript { controller.addUserScript(consumerScript) }
    }

    private func ensureConsumerScriptInstalled(on tab: Tab?) {
        if consumerScript == nil {
            let script = ExtensionContentScripts.makeScript(
                source: Self.consumerPageScript,
                time: .atDocumentStart,
                mainFrameOnly: false,
                include: WebEngine.secureWebURLPatterns,
                exclude: [],
                world: .page
            )
            consumerScript = script
            for controller in controllers.allObjects {
                controller.addUserScript(script)
            }
        }
        // Also install into an already-loaded target tab right away.
        if let webView = tab?.webView {
            webView.evaluateJavaScript(Self.consumerPageScript + "\nvoid 0;") { _, _ in }
        }
    }

    private func cleanupExpiredTokens() {
        let cutoff = Date().addingTimeInterval(-120)
        tokens = tokens.filter { $0.value.createdAt > cutoff }
    }

    // MARK: tabCapture

    func mintTabStreamID(
        targetTabIndex: Int?,
        consumerTabIndex: Int?,
        context: WKWebExtensionContext
    ) throws -> String {
        let tab = try ExtensionFind.tab(targetTabIndex)
        try Self.checkTabCapture(tab, context: context)
        let consumerTab: Tab? = try consumerTabIndex.map { try ExtensionFind.tab($0) }
        return mintTabStreamID(targetTab: tab, consumerTab: consumerTab, extensionID: context.uniqueIdentifier)
    }

    /// Chrome's rule for `tabCapture`: only a tab the extension was invoked on (its button, its
    /// shortcut or its menu item, until the tab goes to another site), never an Incognito tab,
    /// and never Tuff's own or another extension's page. (`desktopCapture` has the user pick.)
    static func checkTabCapture(_ tab: Tab, context: WKWebExtensionContext) throws {
        guard tab.browser === BrowserState.shared, !(tab.browser?.isPrivate ?? true) else {
            throw Failure("Cannot capture a private tab.")
        }
        guard !ExtensionFind.isOffLimits(tab.webView?.url ?? tab.url, for: context) else {
            throw Failure("This page cannot be captured.")
        }
        guard context.hasActiveUserGesture(in: tab) else {
            throw Failure("Extension has not been invoked for the current page (see activeTab permission).")
        }
    }

    func mintTabStreamID(targetTab: Tab, consumerTab: Tab?, extensionID: String) -> String {
        cleanupExpiredTokens()
        let tokenID = "tuff-tab-\(UUID().uuidString)"
        tokens[tokenID] = StreamToken(
            id: tokenID,
            source: .tab(targetTab),
            extensionID: extensionID,
            consumerTab: consumerTab,
            canRequestAudioTrack: true,
            createdAt: Date()
        )
        if let consumerTab {
            ensureConsumerScriptInstalled(on: consumerTab)
        }
        return tokenID
    }

    func startActiveTabCapture(options: [String: Any], context: WKWebExtensionContext) throws -> [String: Any] {
        let tab = try ExtensionFind.tab(options["tabIndex"])
        try Self.checkTabCapture(tab, context: context)
        return startCapture(source: .tab(tab), extensionID: context.uniqueIdentifier, constraints: options)
    }

    func startActiveTabCapture(tab: Tab, options: [String: Any], extensionID: String) -> [String: Any] {
        startCapture(source: .tab(tab), extensionID: extensionID, constraints: options)
    }

    func startStreamCapture(streamID: String, constraints: [String: Any], extensionID: String?, callerWebView: WKWebView? = nil) throws -> [String: Any] {
        cleanupExpiredTokens()
        guard let token = tokens.removeValue(forKey: streamID) else {
            throw Failure("Invalid or expired media stream id.")
        }
        if let extensionID, token.extensionID != extensionID {
            throw Failure("Media stream id does not belong to this extension.")
        }
        if let consumerTab = token.consumerTab, let callerWebView, consumerTab.webView !== callerWebView {
            throw Failure("Media stream id is restricted to another tab.")
        }
        return startCapture(source: token.source, extensionID: token.extensionID, constraints: constraints)
    }

    private func startCapture(source: Source, extensionID: String, constraints: [String: Any]) -> [String: Any] {
        let (maxW, maxH, fps) = Self.parseConstraints(constraints)
        let id = "cap-\(UUID().uuidString)"
        let session = ActiveCapture(id: id, extensionID: extensionID, source: source, maxWidth: maxW, maxHeight: maxH)
        captures[id] = session
        if case .tab(let tab) = source {
            emitStatusChanged(tab: tab, status: "active", fullscreen: false, to: extensionID)
        }
        return [
            "captureId": id,
            "width": maxW,
            "height": maxH,
            "fps": fps,
        ]
    }

    func stopCapture(captureID: String, extensionID: String? = nil) {
        guard let session = captures[captureID] else { return }
        if let extensionID, session.extensionID != extensionID { return }
        captures.removeValue(forKey: captureID)
        session.status = "stopped"
        if let tab = session.tab {
            emitStatusChanged(tab: tab, status: "stopped", fullscreen: session.fullscreen, to: session.extensionID)
        }
    }

    func capturedTabs(for extensionID: String, in allTabs: [Tab] = BrowserState.shared.allTabs) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var seen: Set<UUID> = []
        for session in captures.values where session.extensionID == extensionID {
            guard let tab = session.tab, seen.insert(tab.id).inserted,
                  let index = allTabs.firstIndex(where: { $0 === tab }) else { continue }
            result.append([
                "tabIndex": index,
                "status": session.status,
                "fullscreen": session.fullscreen,
            ])
        }
        return result
    }

    func captureFrame(captureID: String, extensionID: String?, finish: @escaping (Any?) -> Void, fail: @escaping (Error) -> Void) {
        guard let session = captures[captureID] else {
            return fail(Failure("Capture session is no longer active."))
        }
        if let extensionID, session.extensionID != extensionID {
            return fail(Failure("Capture session does not belong to this extension."))
        }

        switch session.source {
        case .tab(let tab):
            guard tab.webView != nil || tab.pdf?.isReady == true else {
                return finish(nil)
            }
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = false
            tab.captureSnapshot(configuration: config) { image, error in
                guard let image else {
                    if let error { return fail(error) }
                    return finish(nil)
                }
                Self.encodingQueue.async {
                    let dataURL = Self.encodeFrame(image: image, maxWidth: session.maxWidth, maxHeight: session.maxHeight)
                    DispatchQueue.main.async { finish(dataURL) }
                }
            }

        case .screen(let displayID):
            captureScreenKit(displayID: displayID, windowID: nil, maxWidth: session.maxWidth, maxHeight: session.maxHeight, finish: finish, fail: fail)

        case .window(let windowID):
            captureScreenKit(displayID: nil, windowID: windowID, maxWidth: session.maxWidth, maxHeight: session.maxHeight, finish: finish, fail: fail)
        }
    }

    private func captureScreenKit(
        displayID: CGDirectDisplayID?,
        windowID: CGWindowID?,
        maxWidth: Int,
        maxHeight: Int,
        finish: @escaping (Any?) -> Void,
        fail: @escaping (Error) -> Void
    ) {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let filter: SCContentFilter
                if let displayID, let display = content.displays.first(where: { $0.displayID == displayID }) {
                    filter = SCContentFilter(display: display, excludingWindows: [])
                } else if let windowID, let window = content.windows.first(where: { $0.windowID == windowID }) {
                    filter = SCContentFilter(desktopIndependentWindow: window)
                } else {
                    await MainActor.run { finish(nil) }
                    return
                }
                let config = SCStreamConfiguration()
                config.width = maxWidth
                config.height = maxHeight
                config.showsCursor = true
                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                Self.encodingQueue.async {
                    let dataURL = Self.encodeCGImage(cgImage)
                    DispatchQueue.main.async { finish(dataURL) }
                }
            } catch {
                await MainActor.run { fail(error) }
            }
        }
    }

    // MARK: desktopCapture

    struct PickerCandidate {
        let choice: Prompt.Choice
        let source: Source
    }

    /// Enumerates shareable screens, windows, and browser tabs matching `sources`.
    static func enumerateDesktopSources(
        _ sources: [String],
        tabs: [Tab] = BrowserState.shared.allTabs.filter { $0.browser === BrowserState.shared && !($0.browser?.isPrivate ?? true) }
    ) -> [PickerCandidate] {
        let wanted = Set(sources)
        var list: [PickerCandidate] = []

        if wanted.contains("screen") {
            for (index, screen) in NSScreen.screens.enumerated() {
                let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
                guard displayID != 0 else { continue }
                let size = "\(Int(screen.frame.width))×\(Int(screen.frame.height))"
                let name = screen.localizedName.isEmpty ? "Display \(index + 1)" : screen.localizedName
                list.append(PickerCandidate(
                    choice: Prompt.Choice(id: "screen:\(displayID)", symbol: "display", title: name, subtitle: "Entire screen · \(size)"),
                    source: .screen(displayID)
                ))
            }
        }

        if wanted.contains("tab") {
            for tab in tabs {
                let title = tab.displayTitle.isEmpty ? "Untitled Tab" : tab.displayTitle
                let subtitle = tab.url?.host(percentEncoded: false) ?? tab.url?.absoluteString
                list.append(PickerCandidate(
                    choice: Prompt.Choice(id: "tab:\(tab.id.uuidString)", symbol: "macwindow", title: title, subtitle: subtitle),
                    source: .tab(tab)
                ))
            }
        }

        if wanted.contains("window") {
            let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            if let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] {
                for info in infoList {
                    guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                          let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                          let owner = info[kCGWindowOwnerName as String] as? String, !owner.isEmpty,
                          let bounds = info[kCGWindowBounds as String] as? [String: Any],
                          let width = (bounds["Width"] as? NSNumber)?.doubleValue, width >= 80,
                          let height = (bounds["Height"] as? NSNumber)?.doubleValue, height >= 80 else { continue }
                    let rawTitle = (info[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let title = rawTitle.isEmpty ? owner : rawTitle
                    let subtitle = rawTitle.isEmpty ? "Window" : owner
                    list.append(PickerCandidate(
                        choice: Prompt.Choice(id: "window:\(windowID)", symbol: "macwindow.on.rectangle", title: title, subtitle: subtitle),
                        source: .window(windowID)
                    ))
                    if list.count >= 40 { break }
                }
            }
        }

        return list
    }

    func chooseDesktopMedia(
        requestID: Int,
        sources: [String],
        targetTabIndex: Int?,
        extensionID: String,
        extensionName: String,
        extensionIcon: NSImage?,
        finish: @escaping (Any?) -> Void
    ) {
        let validSources = Set(["screen", "window", "tab", "audio"])
        let filtered = sources.filter { validSources.contains($0) }
        guard !filtered.isEmpty else {
            return finish(["streamId": "", "options": ["canRequestAudioTrack": false]])
        }
        let candidates = Self.enumerateDesktopSources(filtered)
        guard !candidates.isEmpty else {
            return finish(["streamId": "", "options": ["canRequestAudioTrack": false]])
        }
        let targetTab = try? targetTabIndex.map { try ExtensionFind.tab($0) }
        let wantsAudio = filtered.contains("audio")
        let key = "\(extensionID):\(requestID)"

        let prompt = Prompt(
            icon: extensionIcon,
            symbol: "rectangle.dashed.badge.record",
            title: "Choose what to share with \(extensionName)",
            subtitle: "Screen, window, or browser tab",
            confirmTitle: "Share",
            cancelTitle: "Cancel",
            checkbox: wantsAudio ? "Share audio" : nil,
            checked: wantsAudio,
            choices: candidates.map(\.choice),
            selectedChoiceID: candidates.first?.choice.id
        )
        pendingDesktopPrompts[key] = prompt.id

        Task { @MainActor in
            let result = await PromptPresenter.ask(prompt)
            self.pendingDesktopPrompts.removeValue(forKey: key)
            guard result.confirmed,
                  let chosenID = result.selectedChoiceID,
                  let picked = candidates.first(where: { $0.choice.id == chosenID }) else {
                finish(["streamId": "", "options": ["canRequestAudioTrack": false]])
                return
            }
            let canAudio = wantsAudio && result.checked && (picked.source.isTab || filtered.contains("screen"))
            let tokenID = "tuff-desktop-\(UUID().uuidString)"
            self.tokens[tokenID] = StreamToken(
                id: tokenID,
                source: picked.source,
                extensionID: extensionID,
                consumerTab: targetTab,
                canRequestAudioTrack: canAudio,
                createdAt: Date()
            )
            if let targetTab {
                self.ensureConsumerScriptInstalled(on: targetTab)
            }
            finish(["streamId": tokenID, "options": ["canRequestAudioTrack": canAudio]])
        }
    }

    func cancelChooseDesktopMedia(requestID: Int, extensionID: String) {
        let key = "\(extensionID):\(requestID)"
        guard let promptID = pendingDesktopPrompts.removeValue(forKey: key) else { return }
        Task { @MainActor in
            PromptPresenter.withdraw(promptID)
        }
    }

    // MARK: Lifecycle

    func tabClosed(_ tab: Tab) {
        for (id, session) in captures where session.tab === tab {
            captures.removeValue(forKey: id)
            session.status = "stopped"
            emitStatusChanged(tab: tab, status: "stopped", fullscreen: session.fullscreen, to: session.extensionID)
        }
        tokens = tokens.filter { _, token in
            if case .tab(let t) = token.source, t === tab { return false }
            if token.consumerTab === tab { return false }
            return true
        }
    }

    func extensionUnloaded(_ extensionID: String) {
        for (id, session) in captures where session.extensionID == extensionID {
            captures.removeValue(forKey: id)
            session.status = "stopped"
        }
        tokens = tokens.filter { $0.value.extensionID != extensionID }
        let prefix = "\(extensionID):"
        for (key, promptID) in pendingDesktopPrompts where key.hasPrefix(prefix) {
            pendingDesktopPrompts.removeValue(forKey: key)
            Task { @MainActor in PromptPresenter.withdraw(promptID) }
        }
    }

    private func emitStatusChanged(tab: Tab, status: String, fullscreen: Bool, to extensionID: String) {
        ExtensionEventPush.shared.emit(
            "tabCapture.onStatusChanged",
            details: ["status": status, "fullscreen": fullscreen],
            tab: tab,
            to: extensionID
        )
    }

    // MARK: WKScriptMessageHandlerWithReply (consumer tab getUserMedia)

    @MainActor
    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return (nil, "Invalid capture request.")
        }
        switch op {
        case "start":
            guard let streamID = body["streamId"] as? String else { return (nil, "streamId is required.") }
            do {
                let info = try startStreamCapture(
                    streamID: streamID,
                    constraints: body["constraints"] as? [String: Any] ?? [:],
                    extensionID: nil,
                    callerWebView: message.webView
                )
                return (info, nil)
            } catch {
                return (nil, error.localizedDescription)
            }
        case "frame":
            guard let captureID = body["captureId"] as? String else { return (nil, "captureId is required.") }
            return await withCheckedContinuation { cont in
                captureFrame(captureID: captureID, extensionID: nil, finish: { cont.resume(returning: ($0, nil)) }, fail: { cont.resume(returning: (nil, $0.localizedDescription)) })
            }
        case "stop":
            if let captureID = body["captureId"] as? String { stopCapture(captureID: captureID) }
            return (["ok": true], nil)
        default:
            return (nil, "Unknown capture operation.")
        }
    }

    // MARK: Helpers

    static func parseConstraints(_ constraints: [String: Any]) -> (width: Int, height: Int, fps: Int) {
        let video = constraints["videoConstraints"] as? [String: Any]
            ?? (constraints["video"] as? [String: Any])
            ?? [:]
        let mandatory = video["mandatory"] as? [String: Any] ?? video
        func number(_ keys: [String]) -> Int? {
            for key in keys {
                if let n = mandatory[key] as? NSNumber { return n.intValue }
                if let dict = mandatory[key] as? [String: Any] {
                    if let ideal = dict["ideal"] as? NSNumber { return ideal.intValue }
                    if let max = dict["max"] as? NSNumber { return max.intValue }
                }
            }
            return nil
        }
        let width = max(64, min(1920, number(["maxWidth", "width", "minWidth"]) ?? 1280))
        let height = max(64, min(1080, number(["maxHeight", "height", "minHeight"]) ?? 720))
        let fps = max(1, min(30, number(["maxFrameRate", "frameRate", "minFrameRate"]) ?? 15))
        return (width, height, fps)
    }

    private static func encodeFrame(image: NSImage, maxWidth: Int, maxHeight: Int) -> String? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, min(Double(maxWidth) / Double(size.width), Double(maxHeight) / Double(size.height)))
        let width = max(2, Int((Double(size.width) * scale).rounded()))
        let height = max(2, Int((Double(size.height) * scale).rounded()))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        bitmap.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    private static func encodeCGImage(_ image: CGImage) -> String? {
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.72]) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    /// Tiny page-world wrapper injected only into tabs that received a `desktopCapture` or
    /// `tabCapture` stream ID, so `navigator.mediaDevices.getUserMedia` honours `chromeMediaSource`.
    private static let consumerPageScript = #"""
    (() => {
      if (window.__tuffCaptureHooked) return;
      const md = navigator.mediaDevices;
      const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffCapture;
      if (!md || typeof md.getUserMedia !== 'function' || !bridge) return;
      window.__tuffCaptureHooked = true;
      const orig = md.getUserMedia.bind(md);
      const extractStreamId = (constraints) => {
        if (!constraints || typeof constraints !== 'object') return null;
        for (const key of ['video', 'audio']) {
          const part = constraints[key];
          if (!part || typeof part !== 'object') continue;
          const m = part.mandatory || part;
          const src = m.chromeMediaSource;
          if ((src === 'desktop' || src === 'tab') && typeof m.chromeMediaSourceId === 'string' && m.chromeMediaSourceId) {
            return m.chromeMediaSourceId;
          }
        }
        return null;
      };
      md.getUserMedia = async function (constraints) {
        const streamId = extractStreamId(constraints);
        if (!streamId) return orig(constraints);
        const info = await bridge.postMessage({ op: 'start', streamId, constraints });
        const canvas = document.createElement('canvas');
        canvas.width = (info && info.width) || 1280;
        canvas.height = (info && info.height) || 720;
        const ctx = canvas.getContext('2d');
        const fps = (info && info.fps) || 15;
        const stream = canvas.captureStream(fps);
        const captureId = info.captureId;
        let stopped = false;
        const stopAll = () => {
          if (stopped) return;
          stopped = true;
          bridge.postMessage({ op: 'stop', captureId }).catch(() => {});
        };
        for (const track of stream.getTracks()) {
          const origStop = track.stop.bind(track);
          track.stop = () => { stopAll(); return origStop(); };
          track.addEventListener('ended', stopAll, { once: true });
        }
        const interval = Math.max(33, Math.round(1000 / fps));
        const pump = async () => {
          while (!stopped) {
            const started = Date.now();
            try {
              const dataURL = await bridge.postMessage({ op: 'frame', captureId });
              if (stopped) break;
              if (typeof dataURL === 'string' && ctx) {
                await new Promise((resolve) => {
                  const img = new Image();
                  img.onload = () => {
                    try { ctx.drawImage(img, 0, 0, canvas.width, canvas.height); } catch (e) {}
                    resolve();
                  };
                  img.onerror = resolve;
                  img.src = dataURL;
                });
              }
            } catch (e) {
              stopAll();
              break;
            }
            const wait = Math.max(10, interval - (Date.now() - started));
            await new Promise((r) => setTimeout(r, wait));
          }
        };
        pump();
        return stream;
      };
    })();
    """#
}
