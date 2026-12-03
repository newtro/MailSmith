import SwiftUI
import WebKit

/**
 One message body in a web view.

 Three layers keep this safe, and none is sufficient alone:

 1. `HTMLSanitizer` removes scripts, event handlers, frames and unsafe URL
    schemes before the markup gets anywhere near a web view.
 2. The web view runs with content JavaScript off, so anything the sanitizer
    somehow missed has nothing to execute with.
 3. The document carries a CSP that forbids script, frames and form actions,
    and — until the reader asks — any image source but `data:`.

 The one script that runs is the app's own, in an isolated content world the
 page cannot see: it measures the content so the view can size itself, and
 scales down mail laid out wider than the column.

 The view never navigates. A clicked link opens in the default browser.
 */
struct MessageWebView: NSViewRepresentable {
    /// A cheap identity for everything the document is built from, so an
    /// update that changes nothing does not rebuild a multi-megabyte string.
    let documentKey: String
    let makeDocument: () -> String
    let surface: HTMLSanitizer.Surface
    let dark: Bool
    /// A `mailto:` link belongs in this app's composer.
    let onComposeTo: (URL) -> Void
    @Binding var measuredHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> PassthroughWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.suppressesIncrementalRendering = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // An ephemeral store: no cookies or storage survive one message.
        configuration.websiteDataStore = .nonPersistent()

        let webView = PassthroughWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        webView.allowsLinkPreview = false
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.onWidthChange = { [weak coordinator = context.coordinator] in
            coordinator?.scheduleMeasure()
        }
        context.coordinator.webView = webView
        return webView
    }

    func updateNSView(_ webView: PassthroughWebView, context: Context) {
        context.coordinator.parent = self
        // A paper page is always told it is light, so a `prefers-color-scheme`
        // rule in mail that never claimed dark support does not fire.
        webView.appearance = NSAppearance(named: surface == .paper || !dark ? .aqua : .darkAqua)
        let paperOnDark = surface == .paper && dark
        webView.layer?.cornerRadius = paperOnDark ? 8 : 0
        webView.layer?.masksToBounds = paperOnDark
        guard context.coordinator.lastKey != documentKey else { return }
        context.coordinator.lastKey = documentKey
        // No base URL: relative references resolve to nothing, which is what
        // a mail body's relative references deserve.
        webView.loadHTMLString(makeDocument(), baseURL: nil)
    }

    /// A web view that sizes to its content and so never scrolls itself:
    /// wheel events go on to the conversation's scroll view.
    final class PassthroughWebView: WKWebView {
        var onWidthChange: (() -> Void)?
        private var lastWidth: CGFloat = 0

        override func scrollWheel(with event: NSEvent) {
            nextResponder?.scrollWheel(with: event)
        }

        override func layout() {
            super.layout()
            if abs(bounds.width - lastWidth) > 0.5 {
                lastWidth = bounds.width
                onWidthChange?()
            }
        }

        /// The stock menu offers to open links in a window of this view,
        /// download things and reload; none of that applies to a message.
        override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
            let unwanted = ["OpenLinkInNewWindow", "OpenImageInNewWindow", "OpenFrameInNewWindow",
                            "DownloadLinkedFile", "DownloadImage", "DownloadMedia", "Reload",
                            "GoBack", "GoForward", "OpenLink", "ToggleEnhancedFullScreen",
                            "OpenMediaInNewWindow", "EnterVideoFullscreen", "TogglePictureInPicture"]
            for item in menu.items {
                guard let identifier = item.identifier?.rawValue else { continue }
                if unwanted.contains(where: { identifier.hasSuffix($0) }) { menu.removeItem(item) }
            }
            super.willOpenMenu(menu, with: event)
        }
    }

    /// Measures the content and scales it to fit. Resets any earlier scale
    /// first, so a wider window can undo it.
    static let measureScript = """
    (() => {
      const root = document.getElementById('\(HTMLSanitizer.rootElementID)');
      if (!root) { return null; }
      root.style.zoom = '';
      const available = root.clientWidth;
      const needed = Math.max(root.scrollWidth, available);
      let scale = 1;
      if (available > 0 && needed > available + 1) {
        scale = Math.max(0.3, available / needed);
        root.style.zoom = String(scale);
      }
      const body = document.body;
      const style = getComputedStyle(body);
      const padding = parseFloat(style.paddingBottom) || 0;
      const bottom = root.getBoundingClientRect().bottom + window.scrollY;
      return { scale: scale, height: Math.ceil(bottom + padding), width: needed };
    })()
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: MessageWebView
        weak var webView: WKWebView?
        var lastKey: String?
        private var measurePending = false

        init(_ parent: MessageWebView) { self.parent = parent }

        func scheduleMeasure() {
            guard !measurePending else { return }
            measurePending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.measurePending = false
                self?.measure()
            }
        }

        private func measure() {
            guard let webView else { return }
            webView.evaluateJavaScript(MessageWebView.measureScript, in: nil, in: .defaultClient) { [weak self] result in
                guard let self else { return }
                guard case .success(let value) = result,
                      let values = value as? [String: Any],
                      let measured = values["height"] as? Double else { return }
                let resolved = max(24, min(CGFloat(measured), 150_000))
                if abs(self.parent.measuredHeight - resolved) > 1 {
                    self.parent.measuredHeight = resolved
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // The only navigation this view ever performs is its own
            // `loadHTMLString`; everything else is a link the reader clicked.
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.navigationType == .other, url.absoluteString == "about:blank" {
                decisionHandler(.allow)
                return
            }
            if navigationAction.navigationType == .linkActivated {
                let scheme = url.scheme?.lowercased() ?? ""
                if scheme == "mailto" {
                    parent.onComposeTo(url)
                } else if scheme == "http" || scheme == "https" {
                    NSWorkspace.shared.open(url)
                }
            }
            decisionHandler(.cancel)
        }

        /// `target="_blank"` asks for a new web view. There is never one.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            measure()
            // Late layout (images decoding, fonts) settles over a moment.
            for delay in [0.3, 1.0, 2.5, 6.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.measure() }
            }
        }
    }
}
