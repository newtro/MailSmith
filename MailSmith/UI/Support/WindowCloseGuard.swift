import SwiftUI
import AppKit

/// Lets a view veto its window closing (the red button, ⌘W), so a compose
/// window can ask before throwing a draft away. SwiftUI has no API for this;
/// the window's delegate is wrapped by a proxy that answers
/// `windowShouldClose` and forwards everything else to the original.
struct WindowCloseGuard: NSViewRepresentable {
    /// Return `false` to keep the window open.
    let shouldClose: () -> Bool

    func makeNSView(context: Context) -> GuardView {
        let view = GuardView()
        view.shouldClose = shouldClose
        return view
    }

    func updateNSView(_ view: GuardView, context: Context) {
        view.shouldClose = shouldClose
        view.install()
    }

    final class GuardView: NSView {
        var shouldClose: () -> Bool = { true }
        private var proxy: CloseDelegateProxy?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // SwiftUI may assign its own delegate after the view is attached.
            DispatchQueue.main.async { [weak self] in self?.install() }
        }

        func install() {
            guard let window else { return }
            if let proxy, window.delegate === proxy { return }
            let proxy = CloseDelegateProxy(original: window.delegate) { [weak self] in
                self?.shouldClose() ?? true
            }
            self.proxy = proxy
            window.delegate = proxy
        }
    }
}

final class CloseDelegateProxy: NSObject, NSWindowDelegate {
    private weak var original: NSWindowDelegate?
    private let shouldClose: () -> Bool

    init(original: NSWindowDelegate?, shouldClose: @escaping () -> Bool) {
        self.original = original
        self.shouldClose = shouldClose
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        original
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard shouldClose() else { return false }
        return original?.windowShouldClose?(sender) ?? true
    }
}
