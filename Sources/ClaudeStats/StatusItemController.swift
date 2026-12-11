import AppKit
import ClaudeStatsCore
import Combine
import SwiftUI

/// Owns the `NSStatusItem` and its popover.
///
/// The button shows the ``MenuBarGlyph`` template image (Claude mark + three
/// thin window bars: 5-hour, 7-day, scoped weekly, plus a fourth hatched one
/// while usage credits are reported) and is redrawn whenever ``AppModel``
/// publishes a new snapshot. The status item is `variableLength`, so a glyph
/// that gains or loses that fourth bar resizes the item with it.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    /// Diameter of the dev-build indicator dot — see ``addDevBuildIndicator``.
    private static let devDotDiameter: CGFloat = 6

    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let model: AppModel
    /// Ticks only while the popover is on screen — see ``PopoverClock``.
    private let clock = PopoverClock()
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel) {
        self.model = model
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = MenuBarGlyph.image(for: model.snapshot)
            button.imagePosition = .imageOnly
            button.toolTip = "Claude Stats" + (BuildEnvironment.isDevelopmentBuild ? BuildEnvironment.devBuildSuffix : "")
            button.target = self
            button.action = #selector(togglePopover(_:))

            if BuildEnvironment.isDevelopmentBuild {
                addDevBuildIndicator(to: button)
            }
        }

        popover.behavior = .transient
        popover.delegate = self
        // No explicit contentSize: the hosting controller reports the SwiftUI
        // layout's fitting size, so the popover tracks the real content height.
        popover.contentViewController = NSHostingController(
            rootView: PopoverView(model: model, clock: clock)
        )

        observeModel()
    }

    deinit {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    /// Redraw the glyph on every new quota reading, and re-fit the open
    /// popover on any change to its accounts layout. That covers a switch
    /// between one and two columns and height changes at the same column
    /// count, such as a dimmed line or a third block appearing. A changed
    /// reading inside a block also re-fits, which just sets the same size
    /// again. The end of the first history scan re-fits too, since the
    /// loading lines turn into charts and tables.
    private func observeModel() {
        model.$cswapAccounts
            .map { AccountsLayout($0) }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refitShownPopover()
                }
            }
            .store(in: &cancellables)

        model.$isLoadingLocalHistory
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refitShownPopover()
                }
            }
            .store(in: &cancellables)

        model.$snapshot
            .removeDuplicates()
            .sink { [weak self] snapshot in
                MainActor.assumeIsolated {
                    self?.updateGlyph(for: snapshot)
                }
            }
            .store(in: &cancellables)
    }

    /// Re-measures the popover after its content changed while it is open.
    ///
    /// A new account can turn the popover into two columns, which is twice as
    /// wide, and a closed account can turn it back. A new block or dimmed line
    /// changes its height at the same width. `NSPopover` keeps its
    /// anchor on the status item when `contentSize` changes, but only when it
    /// is handed the new size: the hosting controller's own report can lag the
    /// SwiftUI update by a run-loop turn, so the size is read after one.
    private func refitShownPopover() {
        guard popover.isShown else { return }
        DispatchQueue.main.async { [weak self] in
            self?.fitPopoverToContent()
        }
    }

    /// Hands `NSPopover` the SwiftUI layout's real size. Forces the layout
    /// first, so a size read right after a model change is the new one.
    private func fitPopoverToContent() {
        guard let hostingView = popover.contentViewController?.view else { return }
        hostingView.layoutSubtreeIfNeeded()
        popover.contentSize = hostingView.fittingSize
    }

    private func updateGlyph(for snapshot: QuotaSnapshot?) {
        statusItem.button?.image = MenuBarGlyph.image(for: snapshot)
    }

    /// Overlays a small colored dot on the status item's top-left corner.
    ///
    /// The glyph itself is a template `NSImage` — macOS strips any color it
    /// contains and renders it monochrome, so a colored dev-build marker has
    /// to live outside the image, as a real subview on the button.
    private func addDevBuildIndicator(to button: NSStatusBarButton) {
        let bounds = button.bounds
        // Positioned against the fixed no-credits width, per MenuBarGlyph's
        // documented contract — the dot never moves even when the glyph gains
        // or loses its fourth (credits) bar and grows wider than this.
        let imageOrigin = CGPoint(
            x: (bounds.width - MenuBarGlyph.width) / 2,
            y: (bounds.height - MenuBarGlyph.height) / 2
        )
        let dot = DevBuildDotView(frame: CGRect(
            x: imageOrigin.x,
            y: imageOrigin.y + MenuBarGlyph.height - Self.devDotDiameter,
            width: Self.devDotDiameter,
            height: Self.devDotDiameter
        ))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = Self.devDotDiameter / 2
        dot.updateBackgroundColor()
        dot.autoresizingMask = [.maxXMargin, .minYMargin]
        button.addSubview(dot)
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard statusItem.button != nil else { return }
        // An `.accessory`-policy app never otherwise activates; without this,
        // NSPopover's anchor math for a status-item button is unreliable and
        // the popover can render overlapping the menu bar instead of below it.
        // Activation is asynchronous — showing the popover on the same
        // run-loop turn still sees pre-activation window-server state, so the
        // actual `show` is deferred to the next tick.
        NSApp.activate(ignoringOtherApps: true)
        model.refresh()
        clock.resume()
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = self.statusItem.button else { return }
            // NSHostingController's fitting size isn't reliably ready the
            // instant the popover is asked to show — `show()` can anchor
            // using a stale/undersized layout and never re-anchor once
            // SwiftUI's real size lands, leaving the window's top edge
            // wherever the wrong size put it (observed: overlapping the menu
            // bar). Forcing layout and handing NSPopover the real size first
            // makes the anchor math correct from the first frame.
            self.fitPopoverToContent()
            self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            self.popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// Fires for every dismissal path — the button, Escape, and clicking away
    /// from a `.transient` popover.
    func popoverDidClose(_ notification: Notification) {
        clock.suspend()
    }
}

/// The dev-build indicator dot, in the app's one brand colour rather than
/// `.systemOrange` — see ``PopoverMetrics/brandColor``: one alert colour
/// everywhere, so the dot beside the glyph and the warning line inside the
/// popover are visibly the same app speaking.
///
/// `.cgColor` on a dynamic `NSColor` resolves once, against whatever appearance
/// is current at the call site — a plain `NSView`'s layer would keep that
/// light/dark snapshot forever. This re-resolves on every effective-appearance
/// change instead, which matters more here than it did for a system colour:
/// the two brand literals differ by more than the system's orange pair does.
///
/// Internal rather than file-private so a test can build one and read the
/// colour back: nothing else constructs it, and the dot is never composited
/// into ``MenuBarGlyph``'s image, so this is the only seam that can catch it
/// drifting back to a hardcoded system colour.
final class DevBuildDotView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackgroundColor()
    }

    func updateBackgroundColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = PopoverMetrics.brandNSColor.cgColor
        }
    }
}
