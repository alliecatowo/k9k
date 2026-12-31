import AppKit
import SwiftUI

/// Configures the owning NSWindow's preferred minimum size and display
/// reachability once on attach and on screen-parameter changes without
/// snapping the user's window back during unrelated SwiftUI re-renders.
struct WindowSizeConfigurator: NSViewRepresentable {
    let preferredMinimumSize: NSSize
    var isDisposableOnly: Bool = false

    func makeNSView(context: Context) -> WindowSizeObserverView {
        let view = WindowSizeObserverView(frame: .zero)
        view.preferredMinimumSize = preferredMinimumSize
        view.isDisposableOnly = isDisposableOnly
        return view
    }

    func updateNSView(_ view: WindowSizeObserverView, context: Context) {
        view.preferredMinimumSize = preferredMinimumSize
        view.isDisposableOnly = isDisposableOnly
    }
}

final class WindowSizeObserverView: NSView {
    var preferredMinimumSize: NSSize = .zero
    var isDisposableOnly = false

    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var displayParametersObserver: NSObjectProtocol?
    private weak var observedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard observedWindow !== window else { return }
        detachObservers()
        observedWindow = window
        guard let window else { return }

        if isDisposableOnly {
            window.setFrameAutosaveName("")
            window.isRestorable = false
        }
        DispatchQueue.main.async { [weak self, weak window] in
            self?.configure(window)
        }

        let center = NotificationCenter.default
        screenObserver = center.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.configure(window)
            }
        }
        displayParametersObserver = center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: NSApp,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                self?.configure(window)
            }
        }
    }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let displayParametersObserver { NotificationCenter.default.removeObserver(displayParametersObserver) }
    }

    private func detachObservers() {
        let center = NotificationCenter.default
        if let screenObserver {
            center.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let displayParametersObserver {
            center.removeObserver(displayParametersObserver)
            self.displayParametersObserver = nil
        }
    }

    @MainActor
    private func configure(_ window: NSWindow?) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        if isDisposableOnly {
            window.setFrameAutosaveName("")
            window.isRestorable = false
        }
        guard let screen = window.screen ?? NSScreen.main else {
            window.minSize = preferredMinimumSize
            return
        }

        let visibleFrame = screen.visibleFrame
        window.minSize = NSSize(
            width: min(preferredMinimumSize.width, visibleFrame.width),
            height: min(preferredMinimumSize.height, visibleFrame.height)
        )

        let normalized = WorkspaceGeometry.normalizedWindowFrame(
            window.frame,
            visibleFrame: visibleFrame,
            preferredMinimumSize: preferredMinimumSize
        )
        let constrained = window.constrainFrameRect(normalized, to: screen)
        if !window.frame.equalTo(constrained) {
            window.setFrame(constrained, display: true)
        }
    }
}
