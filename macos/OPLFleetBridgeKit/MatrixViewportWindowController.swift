#if os(macOS)
import AppKit
import Foundation
import WebKit

public enum MatrixViewportBridgeAction: Equatable, Sendable {
    case toggleFullscreen
    case enterFullscreen
    case exitFullscreen
    case copyText(String)
    case openExternal(URL)
}

public enum MatrixViewportHostPolicy {
    public static func isAllowedInAppNavigationURL(_ url: URL) -> Bool {
        if url.absoluteString.lowercased() == "about:blank" {
            return true
        }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        guard let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public static func parseBridgeAction(body: Any) -> MatrixViewportBridgeAction? {
        guard let dict = body as? [String: Any],
              let action = dict["action"] as? String
        else {
            return nil
        }

        switch action {
        case "toggleFullscreen":
            return .toggleFullscreen
        case "enterFullscreen":
            return .enterFullscreen
        case "exitFullscreen":
            return .exitFullscreen
        case "copyText":
            guard let text = dict["text"] as? String, !text.isEmpty else {
                return nil
            }
            return .copyText(text)
        case "openExternal":
            guard let rawURL = dict["url"] as? String,
                  let url = URL(string: rawURL),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.host != nil
            else {
                return nil
            }
            return .openExternal(url)
        default:
            return nil
        }
    }

    public static func fullscreenSafeTopInset(screenSafeTop: CGFloat) -> CGFloat {
        guard screenSafeTop.isFinite, screenSafeTop > 0 else {
            return 0
        }
        return ceil(screenSafeTop)
    }

    public static let legacyBridgeFallbackScript = """
(() => {
  if (typeof window.__oplMatrixSetFullscreenState === 'function') return;
  const host = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.matrixHost;
  if (!host) return;
  let nativeFs = false;
  const styleId = 'opl-native-fs-fallback-style';
  if (!document.getElementById(styleId) && document.head) {
    const style = document.createElement('style');
    style.id = styleId;
    style.textContent = 'html[data-native-fs="1"] #topbar{height:calc(38px + var(--native-safe-top,0px));padding-top:var(--native-safe-top,0px);}';
    document.head.appendChild(style);
  }
  const fsBtn = document.getElementById('btn-fs');
  const syncBtn = (isFull) => {
    if (!fsBtn) return;
    fsBtn.textContent = isFull ? '⤢ EXIT' : '⛶ FULL';
    fsBtn.classList.toggle('primary', Boolean(isFull));
    fsBtn.title = isFull ? '退出全屏 (F / Esc)' : '全屏模式 (F)';
  };
  window.__oplMatrixSetFullscreenState = (isFull, safeTopPx = 0) => {
    nativeFs = Boolean(isFull);
    const safeTop = nativeFs && Number(safeTopPx) > 0 ? Math.round(Number(safeTopPx)) : 0;
    document.documentElement.dataset.nativeFs = nativeFs ? '1' : '0';
    document.documentElement.style.setProperty('--native-safe-top', safeTop + 'px');
    syncBtn(nativeFs);
    requestAnimationFrame(() => window.dispatchEvent(new Event('resize')));
  };
  try {
    Object.defineProperty(document, 'fullscreenElement', {
      configurable: true,
      get: () => (nativeFs ? document.documentElement : null),
    });
  } catch {}
  document.documentElement.requestFullscreen = () => {
    host.postMessage({ action: 'enterFullscreen' });
    return Promise.resolve();
  };
  document.exitFullscreen = () => {
    host.postMessage({ action: 'exitFullscreen' });
    return Promise.resolve();
  };
  if (fsBtn) {
    fsBtn.onclick = () => host.postMessage({ action: 'toggleFullscreen' });
  }
  const linkBtn = document.getElementById('btn-link');
  if (linkBtn) {
    linkBtn.onclick = () => {
      const tok = sessionStorage.getItem('opl_matrix_token') || '';
      const targetUrl = tok
        ? (location.origin + location.pathname + '?token=' + encodeURIComponent(tok))
        : (location.origin + location.pathname);
      host.postMessage({ action: 'copyText', text: targetUrl });
      linkBtn.textContent = 'COPIED ✓';
      setTimeout(() => { linkBtn.textContent = '🔗 LINK'; }, 1500);
    };
  }
  window.addEventListener('keydown', (e) => {
    if (e.target && e.target.closest && e.target.closest('input, textarea, select')) return;
    if (e.key === 'Escape' && nativeFs) {
      e.preventDefault();
      host.postMessage({ action: 'exitFullscreen' });
    }
  }, true);
})();
"""

    public static func defaultWindowFrame(visibleFrame: NSRect) -> NSRect {
        let safeWidth = max(1, visibleFrame.width)
        let safeHeight = max(1, visibleFrame.height)
        let minWidth = min(960, safeWidth)
        let maxWidth = min(1520, safeWidth)
        let minHeight = min(600, safeHeight)
        let maxHeight = min(940, safeHeight)
        let width = min(max(safeWidth * 0.84, minWidth), maxWidth)
        let height = min(max(safeHeight * 0.84, minHeight), maxHeight)
        let originX = visibleFrame.origin.x + floor((visibleFrame.width - width) / 2.0)
        let originY = visibleFrame.origin.y + floor((visibleFrame.height - height) / 2.0)
        return NSRect(x: originX, y: originY, width: width, height: height)
    }
}

private final class MatrixViewportWindow: NSWindow {
    var onEscapeWhenFullscreen: (() -> Bool)?
    var onToggleFullscreen: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        if onEscapeWhenFullscreen?() == true {
            return
        }
        super.cancelOperation(sender)
    }

    override func toggleFullScreen(_ sender: Any?) {
        onToggleFullscreen?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if flags == .command && chars == "w" {
            performClose(nil)
            return true
        }
        if (flags == [.control, .command] || flags == [.shift, .command]) && chars == "f" {
            onToggleFullscreen?()
            return true
        }
        if event.keyCode == 53 && flags.isEmpty && onEscapeWhenFullscreen?() == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class WeakMatrixScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var controller: MatrixViewportWindowController?

    init(controller: MatrixViewportWindowController) {
        self.controller = controller
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        controller?.handleBridgeMessage(body: message.body)
    }
}

@MainActor
public final class MatrixViewportWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    public static let shared = MatrixViewportWindowController()
    public static let messageHandlerName = "matrixHost"

    private static let windowedStyleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
    private static let matrixBackgroundColor = NSColor(
        srgbRed: 4.0 / 255.0,
        green: 8.0 / 255.0,
        blue: 7.0 / 255.0,
        alpha: 1.0
    )

    private var window: MatrixViewportWindow?
    private var webView: WKWebView?
    private var loadedURL: URL?
    private var isBorderlessFullscreen = false
    private var savedWindowedFrame: NSRect?
    private var promotedToRegularPolicy = false
    private var observers: [NSObjectProtocol] = []

    public var isWindowOpen: Bool {
        window?.isVisible == true
    }

    private override init() {
        super.init()
    }

    public func show(url: URL) {
        if NSApp.activationPolicy() == .accessory {
            promotedToRegularPolicy = true
            NSApp.setActivationPolicy(.regular)
        }

        let (matrixWindow, matrixWebView) = ensureWindowAndWebView()
        if loadedURL != url {
            loadedURL = url
            matrixWebView.load(URLRequest(url: url))
        }

        matrixWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        matrixWindow.makeFirstResponder(matrixWebView)

        if isBorderlessFullscreen {
            applyBorderlessFullscreenGeometryAndChrome()
        }
    }

    public func enterBorderlessFullscreen() {
        guard !isBorderlessFullscreen, let window else { return }
        savedWindowedFrame = window.frame
        if NSApp.activationPolicy() != .regular {
            promotedToRegularPolicy = true
            NSApp.setActivationPolicy(.regular)
        }
        isBorderlessFullscreen = true
        applyBorderlessFullscreenGeometryAndChrome()

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isBorderlessFullscreen, NSApp.isActive else { return }
            self.applyBorderlessFullscreenGeometryAndChrome()
        }
    }

    public func exitBorderlessFullscreen() {
        guard isBorderlessFullscreen, let window else { return }
        isBorderlessFullscreen = false
        NSApp.presentationOptions = []

        window.styleMask = Self.windowedStyleMask
        window.title = "OPL Fleet Matrix"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Self.matrixBackgroundColor
        window.appearance = NSAppearance(named: .darkAqua)
        window.hasShadow = true
        window.collectionBehavior = [.fullScreenNone]

        let targetFrame = savedWindowedFrame ?? Self.preferredInitialWindowFrame(for: window.screen)
        window.setFrame(targetFrame, display: true, animate: false)
        window.makeKeyAndOrderFront(nil)
        if let webView {
            window.makeFirstResponder(webView)
        }
        syncWebFullscreenState(isFullscreen: false, safeTop: 0)
    }

    public func toggleBorderlessFullscreen() {
        if isBorderlessFullscreen {
            exitBorderlessFullscreen()
        } else {
            enterBorderlessFullscreen()
        }
    }

    public func closeIfOpen() {
        isBorderlessFullscreen = false
        NSApp.presentationOptions = []
        if let window {
            window.close()
        }
    }

    fileprivate func handleBridgeMessage(body: Any) {
        guard let action = MatrixViewportHostPolicy.parseBridgeAction(body: body) else { return }
        switch action {
        case .toggleFullscreen:
            toggleBorderlessFullscreen()
        case .enterFullscreen:
            enterBorderlessFullscreen()
        case .exitFullscreen:
            exitBorderlessFullscreen()
        case .copyText(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case .openExternal(let url):
            NSWorkspace.shared.open(url)
        }
    }

    private func ensureWindowAndWebView() -> (MatrixViewportWindow, WKWebView) {
        if let window, let webView {
            return (window, webView)
        }

        let contentController = WKUserContentController()
        let bootstrapScript = WKUserScript(
            source: "window.__OPL_MATRIX_NATIVE_HOST__ = true; document.documentElement?.setAttribute('data-native-host', '1');",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        let fallbackScript = WKUserScript(
            source: MatrixViewportHostPolicy.legacyBridgeFallbackScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(bootstrapScript)
        contentController.addUserScript(fallbackScript)
        contentController.add(WeakMatrixScriptMessageHandler(controller: self), name: Self.messageHandlerName)

        let config = WKWebViewConfiguration()
        config.userContentController = contentController

        let initialFrame = Self.preferredInitialWindowFrame(for: NSScreen.main ?? NSScreen.screens.first)
        let webView = WKWebView(frame: NSRect(origin: .zero, size: initialFrame.size), configuration: config)
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.autoresizingMask = [.width, .height]

        let window = MatrixViewportWindow(
            contentRect: initialFrame,
            styleMask: Self.windowedStyleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "OPL Fleet Matrix"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = Self.matrixBackgroundColor
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone]
        window.minSize = NSSize(width: 720, height: 460)
        window.contentView = webView
        window.delegate = self
        window.onEscapeWhenFullscreen = { [weak self] in
            guard let self, self.isBorderlessFullscreen else { return false }
            self.exitBorderlessFullscreen()
            return true
        }
        window.onToggleFullscreen = { [weak self] in
            self?.toggleBorderlessFullscreen()
        }

        installApplicationObservers()

        self.window = window
        self.webView = webView
        return (window, webView)
    }

    private static func preferredInitialWindowFrame(for screen: NSScreen?) -> NSRect {
        let visibleFrame = screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 80, y: 80, width: 1280, height: 800)
        return MatrixViewportHostPolicy.defaultWindowFrame(visibleFrame: visibleFrame)
    }

    private func applyBorderlessFullscreenGeometryAndChrome() {
        guard let window, let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first else {
            return
        }

        if window.styleMask != [.borderless] {
            window.styleMask = [.borderless]
        }
        if window.hasShadow {
            window.hasShadow = false
        }
        if window.level != .normal {
            window.level = .normal
        }
        if window.collectionBehavior != [.fullScreenNone] {
            window.collectionBehavior = [.fullScreenNone]
        }
        if window.frame != screen.frame {
            window.setFrame(screen.frame, display: true, animate: false)
        }
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        let targetOptions: NSApplication.PresentationOptions = [.hideMenuBar, .hideDock]
        if NSApp.presentationOptions != targetOptions {
            NSApp.presentationOptions = targetOptions
        }
        if !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        if let webView, window.firstResponder !== webView {
            window.makeFirstResponder(webView)
        }

        let safeTop = MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: screen.safeAreaInsets.top)
        syncWebFullscreenState(isFullscreen: true, safeTop: safeTop)
    }

    private func installApplicationObservers() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isBorderlessFullscreen else { return }
                    NSApp.presentationOptions = []
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isBorderlessFullscreen, self.window?.isVisible == true else { return }
                    self.applyBorderlessFullscreenGeometryAndChrome()
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isBorderlessFullscreen, self.window?.isVisible == true else { return }
                    self.applyBorderlessFullscreenGeometryAndChrome()
                }
            }
        )
    }

    private func removeApplicationObservers() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func syncWebFullscreenState(isFullscreen: Bool, safeTop: CGFloat) {
        guard let webView else { return }
        let flag = isFullscreen ? "true" : "false"
        let inset = Int(max(0, safeTop))
        webView.evaluateJavaScript("window.__oplMatrixSetFullscreenState?.(\(flag), \(inset));", completionHandler: nil)
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_ notification: Notification) {
        guard isBorderlessFullscreen, window?.isVisible == true, NSApp.isActive else { return }
        applyBorderlessFullscreenGeometryAndChrome()
    }

    public func windowWillClose(_ notification: Notification) {
        isBorderlessFullscreen = false
        NSApp.presentationOptions = []
        removeApplicationObservers()

        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        if let window {
            window.delegate = nil
            window.onEscapeWhenFullscreen = nil
            window.onToggleFullscreen = nil
        }

        webView = nil
        window = nil
        loadedURL = nil
        savedWindowedFrame = nil

        if promotedToRegularPolicy {
            promotedToRegularPolicy = false
            if !FleetConsoleWindowController.shared.isWindowOpen {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isBorderlessFullscreen, let screen = window?.screen ?? NSScreen.main ?? NSScreen.screens.first {
            let safeTop = MatrixViewportHostPolicy.fullscreenSafeTopInset(screenSafeTop: screen.safeAreaInsets.top)
            syncWebFullscreenState(isFullscreen: true, safeTop: safeTop)
        } else {
            syncWebFullscreenState(isFullscreen: false, safeTop: 0)
        }
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        if MatrixViewportHostPolicy.isAllowedInAppNavigationURL(url) {
            decisionHandler(.allow)
            return
        }
        NSWorkspace.shared.open(url)
        decisionHandler(.cancel)
    }
}
#endif
