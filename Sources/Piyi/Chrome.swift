import SwiftUI
import Tokens

extension View {
    /// Interface floating over the canvas (sidebar, buttons, search bar, notices): frosted fill, a hairline, and a thin shadow hugging the edge.
    /// Not the system glass: its shadow spreads into a gray haze all around, and can't be adjusted
    func chrome<S: InsettableShape>(in shape: S) -> some View {
        background {
            ZStack {
                // The shadow is drawn only outside the shape: the frosted fill is translucent, so a shadow underneath would show through and muddy it
                shape.fill(Self.shadowColor)
                    .offset(y: Chrome.shadow.y)
                    .blur(radius: Chrome.shadow.radius)
                    // The cut-out must keep the shape's own size: put it beside the enlarged rectangle in a ZStack, not as an overlay on the enlarged one
                    .mask {
                        ZStack {
                            Rectangle().padding(-Chrome.shadowBleed)
                            shape.blendMode(.destinationOut)
                        }
                        .compositingGroup()
                    }
                shape.fill(.regularMaterial)
            }
        }
        .overlay { shape.strokeBorder(Hairline.color.color, lineWidth: Hairline.width).allowsHitTesting(false) }
    }

    private static var shadowColor: Color {
        Themed(light: RGBA(0, 0, 0, Chrome.shadow.opacity.light), dark: RGBA(0, 0, 0, Chrome.shadow.opacity.dark)).color
    }
}

/// The sidebar floats on the canvas's left. Without auto-hide, it stays while open and the canvas and search bar make room; with auto-hide it waits outside the window,
/// slides out over the canvas (which doesn't move) when the mouse touches the left edge or a card is dragged over, and slides back a moment after the mouse leaves
struct SidebarPanel: View {
    @Bindable var model: AppModel
    @State private var hovering = false
    @State private var leaving: Task<Void, Never>?
    /// The sidebar's frame in the window: after a menu closes, the mouse's actual position decides whether it has left
    @State private var frame: CGRect = .zero

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Chrome.panelCorner, style: .continuous)
        Sidebar(model: model)
            // Leave the top strip for the window buttons and the sidebar button
            .padding(.top, Chrome.topBar - Chrome.sidebarMargin)
            .frame(width: Chrome.sidebarWidth)
            .frame(maxHeight: .infinity)
            .chrome(in: shape)
            .padding(Chrome.sidebarMargin)
            // The margin around it counts as part of the sidebar: when it slides out from the left edge, a mouse still on that edge is already inside
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
            .onHover { inside in
                hovering = inside
                inside ? stay() : leave()
            }
            // Stays open the whole way while a card is dragged over; after the drop (or a drag back to the canvas) it closes if the mouse isn't on it
            .onChange(of: model.dragging) { _, dragging in if !dragging, !hovering { leave() } }
            // Slid out by touching the edge but the mouse never came in (it just brushed the edge): still close after a moment
            .onChange(of: model.sidebarRevealed) { _, revealed in if revealed, !hovering { leave() } }
            // Slide the whole thing out of the window, shadow and all
            .offset(x: model.sidebarVisible ? 0 : -(Chrome.sidebarWidth + Chrome.sidebarMargin * 2 + Chrome.shadowBleed))
            .animation(.spring(Motion.place), value: model.sidebarVisible)
            .ignoresSafeArea()
    }

    private var mouseInside: Bool {
        guard let window = NSApp.keyWindow, let height = window.contentView?.bounds.height else { return false }
        let p = window.mouseLocationOutsideOfEventStream
        return frame.contains(CGPoint(x: p.x, y: height - p.y))
    }

    private func stay() {
        leaving?.cancel()
        leaving = nil
    }

    /// Close a moment after leaving: passing by, or a shaky hand slipping out and back, doesn't count as leaving
    private func leave() {
        guard model.autoHidesSidebar else { return }
        leaving?.cancel()
        leaving = Task {
            try? await Task.sleep(for: .seconds(Motion.dwell))
            guard !Task.isCancelled, !hovering, !model.dragging else { return }
            // While a context menu is open the mouse is on the menu, which doesn't count as leaving; nor does a mouse still on the sidebar after the menu closes (before hover reports again)
            if RunLoop.main.currentMode == .eventTracking || mouseInside { return leave() }
            model.sidebarRevealed = false
        }
    }
}

/// The thin strip on the window's left edge when auto-hiding: touching it slides the sidebar out
struct SidebarReach: View {
    let model: AppModel

    var body: some View {
        Color.clear
            .frame(width: Chrome.edgeReach)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .onHover { if $0 { model.sidebarRevealed = true } }
            // The top strip is left for the window buttons
            .padding(.top, Chrome.topBar)
            .ignoresSafeArea()
    }
}

/// Measures its own x position in the window (from the left). The system lays out the toolbar, and positions differ with or without the window buttons (full screen), so it has to be measured
struct WindowX: NSViewRepresentable {
    let measured: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe(measured: measured) }
    func updateNSView(_ view: Probe, context: Context) { view.measured = measured }

    final class Probe: NSView {
        var measured: (CGFloat) -> Void
        private var observers: [NSObjectProtocol] = []

        init(measured: @escaping (CGFloat) -> Void) {
            self.measured = measured
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            // Entering or leaving full screen and resizing relay out the toolbar: measure after that
            observers = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification].map {
                NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.measureSoon() }
                }
            }
            measureSoon()
        }

        override func layout() {
            super.layout()
            measureSoon()
        }

        private func measureSoon() {
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                let x = convert(bounds.origin, to: nil).x
                measured(x)
            }
        }
    }
}
