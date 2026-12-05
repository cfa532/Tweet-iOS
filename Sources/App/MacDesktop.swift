import SwiftUI

// The same refresh/recovery action is presented as a desktop command on Mac and
// a pull gesture on iOS. Focused scene values keep commands in the active window.
extension View {
    // Catalyst's automatic style adds a second bezel around our custom labels.
    // Apply at each SwiftUI hosting boundary as UIKit does not pass the environment.
    @ViewBuilder
    func desktopButtonStyle() -> some View {
        #if targetEnvironment(macCatalyst)
        buttonStyle(.plain)
        #else
        self
        #endif
    }

    // These presentations contain one page, not a sidebar and a detail column.
    // Catalyst's automatic NavigationView style otherwise hides the page and its
    // Cancel/Save controls in a collapsed sidebar, including UIKit-hosted sheets.
    @ViewBuilder
    func desktopPresentationStyle() -> some View {
        #if targetEnvironment(macCatalyst)
        desktopButtonStyle().navigationViewStyle(.stack)
        #else
        self
        #endif
    }

    @ViewBuilder
    func appButtonStyle<S: PrimitiveButtonStyle>(_ mobileStyle: S) -> some View {
        #if targetEnvironment(macCatalyst)
        buttonStyle(.plain)
        #else
        buttonStyle(mobileStyle)
        #endif
    }

    // Sheets and full-screen covers create new hosting roots, so install the
    // desktop style inside their content rather than relying on the presenter.
    func appSheet<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content().desktopPresentationStyle()
        }
    }

    func appSheet<Item: Identifiable, Content: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                                    @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        sheet(item: item, onDismiss: onDismiss) { item in
            content(item).desktopPresentationStyle()
        }
    }

    func appFullScreenCover<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                          @ViewBuilder content: @escaping () -> Content) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss) {
            content().desktopPresentationStyle()
        }
    }

    // Navigation-bar glass is independent of SwiftUI's ButtonStyle.
    @ViewBuilder
    func appToolbar<Content: ToolbarContent>(@ToolbarContentBuilder content: () -> Content) -> some View {
        #if targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            toolbar { content().sharedBackgroundVisibility(.hidden) }
        } else {
            toolbar(content: content)
        }
        #else
        toolbar(content: content)
        #endif
    }

    // Sheet actions must live in the content on Catalyst: UIKit-presented sheets
    // cannot rely on SwiftUI installing a native title-bar toolbar. This also
    // keeps sheet actions separate from the main window's custom NSToolbar.
    @ViewBuilder
    func appSheetControls<Leading: View, Title: View, Trailing: View>(
        leading: Leading, title: Title, trailing: Trailing
    ) -> some View {
        #if targetEnvironment(macCatalyst)
        safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                HStack {
                    // These text labels need native button chrome, unlike the
                    // custom controls that use the app-wide plain style.
                    leading
                        .buttonStyle(.bordered)
                    Spacer()
                    title
                    Spacer()
                    trailing
                        .buttonStyle(.borderedProminent)
                }
                .controlSize(.regular)
                .padding()
                Divider()
            }
            .background(Color.themeBackground)
        }
        #else
        appToolbar {
            ToolbarItem(placement: .cancellationAction) { leading }
            ToolbarItem(placement: .principal) { title }
            ToolbarItem(placement: .confirmationAction) { trailing }
        }
        #endif
    }

    @ViewBuilder
    func appNavigationBarItems<Leading: View, Trailing: View>(leading: Leading, trailing: Trailing) -> some View {
        #if targetEnvironment(macCatalyst)
        appSheetControls(leading: leading, title: EmptyView(), trailing: trailing)
        #else
        navigationBarItems(leading: leading, trailing: trailing)
        #endif
    }

    @ViewBuilder
    func appNavigationBarItems<Trailing: View>(trailing: Trailing) -> some View {
        #if targetEnvironment(macCatalyst)
        appNavigationBarItems(leading: EmptyView(), trailing: trailing)
        #else
        navigationBarItems(trailing: trailing)
        #endif
    }

    @ViewBuilder
    func appRefreshable(action: @escaping @MainActor () async -> Void) -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(MacRefreshModifier(action: action))
        #else
        refreshable(action: action)
        #endif
    }

    @ViewBuilder
    func desktopBackNavigation(path: Binding<NavigationPath>) -> some View {
        #if targetEnvironment(macCatalyst)
        modifier(MacBackNavigationModifier(path: path))
        #else
        self
        #endif
    }
}

#if targetEnvironment(macCatalyst)
import UIKit

// Stable objects are essential here: fresh closures in focused values on each
// render continuously invalidate SwiftUI's focus graph and can stall the UI.
@MainActor
final class MacWindowActions: ObservableObject {
    @Published var title = "Home"
    var home: () -> Void = {}
    var chats: () -> Void = {}
    var search: () -> Void = {}
    var profile: () -> Void = {}
    var compose: () -> Void = {}
    var settings: () -> Void = {}
    var toggleSidebar: () -> Void = {}
    var pageUp: () -> Void = {}
    var pageDown: () -> Void = {}
    weak var scrollAnchor: UIView?
    // The toolbar's host view can detach during navigation; the window outlives it.
    weak var window: UIWindow?

    func scrollPage(_ direction: CGFloat) {
        if let scrollAnchor { MacPageScrolling.page(from: scrollAnchor, direction: direction) }
    }

    // Registered callbacks capture the window's view state; release those
    // captures when the root disappears so a closed window can be deallocated.
    func disconnect() {
        home = {}; chats = {}; search = {}; profile = {}
        compose = {}; settings = {}; toggleSidebar = {}
        pageUp = {}; pageDown = {}
    }
}

@MainActor
final class MacBackAction: ObservableObject {
    @Published var isEnabled = false
    var perform: () -> Void = {}
}

@MainActor
final class MacRefreshAction: ObservableObject {
    @Published private(set) var isRefreshing = false
    private let operation: @MainActor () async -> Void

    init(operation: @escaping @MainActor () async -> Void) { self.operation = operation }

    func perform() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await operation()
    }
}

private struct MacBackNavigationModifier: ViewModifier {
    @Binding var path: NavigationPath
    @StateObject private var action = MacBackAction()

    func body(content: Content) -> some View {
        content.focusedSceneObject(action)
            .onAppear {
                let navigationPath = $path
                action.perform = { navigationPath.wrappedValue.removeLast() }
                action.isEnabled = !path.isEmpty
            }
            .onChange(of: path.count) { _, count in action.isEnabled = count > 0 }
    }
}

private struct MacRefreshModifier: ViewModifier {
    @StateObject private var action: MacRefreshAction

    init(action: @escaping @MainActor () async -> Void) {
        _action = StateObject(wrappedValue: MacRefreshAction(operation: action))
    }

    func body(content: Content) -> some View { content.focusedSceneObject(action) }
}

struct MacAppCommands: Commands {
    @FocusedObject private var actions: MacWindowActions?
    @FocusedObject private var back: MacBackAction?
    @FocusedObject private var refresh: MacRefreshAction?

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Tweet") { actions?.compose() }
                .keyboardShortcut("n")
                .disabled(actions == nil)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { actions?.settings() }
                .keyboardShortcut(",")
                .disabled(actions == nil)
        }
        CommandMenu("Navigate") {
            Button("Back") { back?.perform() }
                .keyboardShortcut("[")
                .disabled(back?.isEnabled != true)
            Divider()
            Button("Home") { actions?.home() }.keyboardShortcut("1")
            Button("Chats") { actions?.chats() }.keyboardShortcut("2")
            Button("Search") { actions?.search() }.keyboardShortcut("f")
            Button("Profile") { actions?.profile() }.keyboardShortcut("4")
            Divider()
            Button("Refresh") { Task { await refresh?.perform() } }
                .keyboardShortcut("r")
                .disabled(refresh == nil || refresh?.isRefreshing == true)
            Divider()
            Button("Page Up") { actions?.pageUp() }
                .keyboardShortcut(.pageUp, modifiers: [])
                .disabled(actions == nil)
            Button("Page Down") { actions?.pageDown() }
                .keyboardShortcut(.pageDown, modifiers: [])
                .disabled(actions == nil)
            Divider()
            Button("Toggle Sidebar") { actions?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .option])
        }
    }
}

// Observe the visible screen's command objects separately from the root shell.
struct MacToolbarAttachment: View {
    @ObservedObject var actions: MacWindowActions
    @FocusedObject private var refresh: MacRefreshAction?

    var body: some View {
        MacWindowToolbar(actions: actions, refresh: refresh)
    }
}

@MainActor
protocol MacPageScrollDelegate: AnyObject {
    func scrollPage(_ direction: CGFloat)
}

@MainActor
protocol MacMouseWheelScrollDelegate: AnyObject {
    func mouseWheelScrollBegan()
    func mouseWheelScrollEnded()
}

/// Handles discrete wheel input once per window. Continuous trackpad gestures and
/// touch drags stay with UIKit; the wheel targets the scroll view under the pointer.
@MainActor
private final class MacMouseWheelScrolling: NSObject, UIGestureRecognizerDelegate {
    private let pan = UIPanGestureRecognizer()
    private weak var scrollView: UIScrollView?

    override init() {
        super.init()
        pan.allowedScrollTypesMask = .discrete
        pan.allowedTouchTypes = []
        pan.delegate = self
        pan.addTarget(self, action: #selector(scrollWheel(_:)))
    }

    func attach(to window: UIWindow) {
        guard pan.view !== window else { return }
        detach()
        window.addGestureRecognizer(pan)
    }

    func detach() {
        finishScrolling()
        pan.view?.removeGestureRecognizer(pan)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let translation = pan.translation(in: pan.view)
        guard abs(translation.y) > abs(translation.x), let window = pan.view else { return false }
        var candidate = window.hitTest(pan.location(in: window), with: nil)
        while let view = candidate {
            if let scroll = view as? UIScrollView,
               scroll.isScrollEnabled, scroll.panGestureRecognizer.isEnabled {
                let inset = scroll.adjustedContentInset
                if scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height {
                    scrollView = scroll
                    return true
                }
            }
            candidate = view.superview
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // Wheel input must have one owner, rather than also scrolling at native speed.
        guard let scroll = otherGestureRecognizer.view as? UIScrollView else { return false }
        return otherGestureRecognizer === scroll.panGestureRecognizer
    }

    @objc private func scrollWheel(_ gesture: UIPanGestureRecognizer) {
        guard let scrollView else { return }
        switch gesture.state {
        case .began:
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            (scrollView.delegate as? MacMouseWheelScrollDelegate)?.mouseWheelScrollBegan()
            fallthrough
        case .changed:
            let distance = -gesture.translation(in: scrollView).y * 2
            gesture.setTranslation(.zero, in: scrollView)
            MacPageScrolling.scroll(scrollView, by: distance)
        case .ended, .cancelled, .failed:
            finishScrolling()
        default:
            break
        }
    }

    private func finishScrolling() {
        let target = scrollView
        scrollView = nil
        (target?.delegate as? MacMouseWheelScrollDelegate)?.mouseWheelScrollEnded()
    }
}

@MainActor
enum MacPageScrolling {
    static func page(from anchor: UIView, direction: CGFloat) {
        guard let scene = anchor.window?.windowScene,
              let window = scene.windows.first(where: \.isKeyWindow) else { return }
        // The anchor occupies the content pane, excluding the sidebar. A sheet
        // uses its own key window and scroll area instead of the covered page.
        let area = window === anchor.window ? anchor.convert(anchor.bounds, to: window) : window.bounds
        var target: UIScrollView?
        var largestArea: CGFloat = 0
        func visit(_ view: UIView) {
            guard !view.isHidden, view.alpha > 0 else { return }
            if let scroll = view as? UIScrollView, scroll.isScrollEnabled {
                let visible = scroll.convert(scroll.bounds, to: window).intersection(area)
                let inset = scroll.adjustedContentInset
                let canScroll = scroll.contentSize.height + inset.top + inset.bottom > scroll.bounds.height
                if canScroll, !visible.isNull {
                    let size = visible.width * visible.height
                    if size > largestArea {
                        target = scroll
                        largestArea = size
                    }
                }
            }
            view.subviews.forEach(visit)
        }
        visit(window)
        guard let target else { return }
        if let delegate = target.delegate as? MacPageScrollDelegate {
            delegate.scrollPage(direction)
        } else {
            scroll(target, direction: direction)
        }
    }

    static func scroll(_ scrollView: UIScrollView, direction: CGFloat) {
        let inset = scrollView.adjustedContentInset
        let pageHeight = max(1, scrollView.bounds.height - inset.top - inset.bottom - 40)
        scroll(scrollView, by: direction * pageHeight)
    }

    static func scroll(_ scrollView: UIScrollView, by distance: CGFloat) {
        let inset = scrollView.adjustedContentInset
        let top = -inset.top
        let bottom = max(top, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        let target = min(bottom, max(top, scrollView.contentOffset.y + distance))
        scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target), animated: false)
    }
}

/// Catalyst's title-bar toolbar, rather than another navigation bar inside the
/// content. Its actions are updated from the current window's SwiftUI state.
struct MacWindowToolbar: UIViewRepresentable {
    let actions: MacWindowActions
    let refresh: MacRefreshAction?

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.coordinator = context.coordinator
        actions.scrollAnchor = view
        return view
    }
    func updateUIView(_ view: HostView, context: Context) {
        context.coordinator.configuration = self
        context.coordinator.update()
    }

    static func dismantleUIView(_ view: HostView, coordinator: Coordinator) {
        coordinator.detachMouseWheelScrolling()
    }

    final class HostView: UIView {
        var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { coordinator?.attach(to: window) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency NSToolbarDelegate {
        var configuration: MacWindowToolbar
        private weak var scene: UIWindowScene?
        private let mouseWheelScrolling = MacMouseWheelScrolling()
        private var items: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
        private let sidebarID = NSToolbarItem.Identifier("Tweet.sidebar")
        private let refreshID = NSToolbarItem.Identifier("Tweet.refresh")
        private let searchID = NSToolbarItem.Identifier("Tweet.search")
        private let composeID = NSToolbarItem.Identifier("Tweet.compose")

        init(_ configuration: MacWindowToolbar) { self.configuration = configuration }

        func attach(to window: UIWindow) {
            guard let scene = window.windowScene else { return }
            configuration.actions.window = window
            mouseWheelScrolling.attach(to: window)
            guard self.scene !== scene else { return }
            self.scene = scene
            let toolbar = NSToolbar(identifier: "Tweet.main")
            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = true
            scene.titlebar?.toolbar = toolbar
            scene.titlebar?.titleVisibility = .hidden
            scene.titlebar?.toolbarStyle = .unified
            scene.titlebar?.separatorStyle = .line
            update()
        }

        func detachMouseWheelScrolling() {
            mouseWheelScrolling.detach()
        }

        func update() {
            if scene?.title != configuration.actions.title {
                scene?.title = configuration.actions.title
            }
            items[refreshID]?.isEnabled = configuration.refresh != nil && configuration.refresh?.isRefreshing != true
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [sidebarID, .flexibleSpace, refreshID, searchID, composeID]
        }
        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [sidebarID, .flexibleSpace, refreshID, searchID, composeID]
        }
        func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                     willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
            let label: String
            let symbol: String
            let action: Selector
            switch id {
            case sidebarID: (label, symbol, action) = ("Toggle Sidebar", "sidebar.left", #selector(toggleSidebar))
            case refreshID: (label, symbol, action) = ("Refresh", "arrow.clockwise", #selector(refreshContent))
            case searchID: (label, symbol, action) = ("Search", "magnifyingglass", #selector(search))
            case composeID: (label, symbol, action) = ("New Tweet", "square.and.pencil", #selector(compose))
            default: return nil
            }
            let button = UIBarButtonItem(image: UIImage(systemName: symbol), style: .plain, target: self, action: action)
            button.accessibilityLabel = NSLocalizedString(label, comment: "Mac toolbar action")
            let item = NSToolbarItem(itemIdentifier: id, barButtonItem: button)
            item.label = NSLocalizedString(label, comment: "Mac toolbar action")
            item.toolTip = item.label
            // Enablement is owned by the visible SwiftUI navigation/recovery action.
            item.autovalidates = false
            if id == refreshID { item.isEnabled = configuration.refresh != nil && configuration.refresh?.isRefreshing != true }
            items[id] = item
            return item
        }

        @objc private func toggleSidebar() { configuration.actions.toggleSidebar() }
        @objc private func search() { configuration.actions.search() }
        @objc private func compose() { configuration.actions.compose() }
        @objc private func refreshContent() { Task { await configuration.refresh?.perform() } }
    }
}
#endif
