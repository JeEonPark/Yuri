import SwiftUI
import AppKit

/// One page of tabs per profile. Two-finger horizontal swipes on the trackpad
/// drag the pages and switch profile on release.
struct ProfilePager: View {
    @Environment(BrowserStore.self) private var store
    @State private var dragOffset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let index = store.profiles.firstIndex { $0.id == store.activeProfileID } ?? 0

            ZStack(alignment: .topLeading) {
                SwipeCatcher(
                    onChange: { translation in
                        dragOffset = resisted(translation, index: index, width: width)
                    },
                    onEnd: { translation, velocity in
                        finishSwipe(translation, velocity: velocity, index: index, width: width)
                    }
                )

                HStack(spacing: 0) {
                    ForEach(Array(store.profiles.enumerated()), id: \.element.id) { offset, profile in
                        // Only the current page and its neighbours are drawn; the rest are
                        // empty placeholders, so the pager never rasterizes every profile at once.
                        if abs(offset - index) <= 1 {
                            ProfilePage(profile: profile)
                                .frame(width: width)
                        } else {
                            Color.clear
                                .frame(width: width)
                        }
                    }
                }
                .frame(width: width, alignment: .leading)
                .offset(x: -CGFloat(index) * width + dragOffset)
            }
        }
        .clipped()
    }

    /// Rubber-band past the first and last profile.
    private func resisted(_ translation: CGFloat, index: Int, width: CGFloat) -> CGFloat {
        let atStart = index == 0 && translation > 0
        let atEnd = index == store.profiles.count - 1 && translation < 0
        return atStart || atEnd ? translation * 0.25 : max(-width, min(width, translation))
    }

    /// A slow drag switches past 12% of the width; a quick flick switches however short it is
    /// (as in Arc and iOS), unless it ends flicking back.
    private func finishSwipe(_ translation: CGFloat, velocity: CGFloat, index: Int, width: CGFloat) {
        let threshold = width * 0.12
        let flick: CGFloat = 300 // points per second
        var target = index
        if translation < -threshold && velocity < flick || velocity < -flick && translation < -6 { target = index + 1 }
        if translation > threshold && velocity > -flick || velocity > flick && translation > 6 { target = index - 1 }
        target = max(0, min(store.profiles.count - 1, target))

        // One transaction: settling the drag and switching profile animate together,
        // instead of two animations fighting over the same offset.
        withAnimation(.smooth(duration: 0.18)) {
            dragOffset = 0
            if target != index {
                store.activateProfile(store.profiles[target].id)
            }
        }
    }
}

/// One profile's sidebar: Favorites, then (scrolling) bookmarks and the tabs.
struct ProfilePage: View {
    let profile: Profile
    @Environment(BrowserStore.self) private var store
    /// Something is dragged over the empty space below the tabs (it would go last).
    @State private var isEndTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FavoritesGrid(profile: profile)
                .padding(.bottom, 4)

            ProfileHeader(profile: profile)

            GeometryReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        BookmarkTree(profile: profile)
                        BookmarkSeparator(profile: profile)
                        ForEach(profile.looseTabs) { tab in
                            TabRow(tab: tab)
                        }
                        // Where a drop on the empty space below lands: after the last tab.
                        Color.clear
                            .frame(height: 0)
                            .insertionIndicator(isEndTargeted, edge: .top, gap: SidebarRowMetrics.gap)
                        if profile.looseTabs.isEmpty {
                            Text("No tabs yet — ⌘T")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 8)
                        }
                    }
                    // Closing, opening or moving a row: it fades and the rows around it slide,
                    // instead of everything jumping into place.
                    .animation(.smooth(duration: 0.15), value: profile.looseTabs.map(\.id))
                    .animation(.smooth(duration: 0.15), value: profile.bookmarks.flatMap(\.bookmarks).map(\.id) + profile.allFolders.map(\.id))
                    // At least the visible height, so the empty space below the tabs is part of
                    // the content and takes drops for the tab list.
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                    .dropDestination(for: SidebarDragItem.self) { items, _ in
                        store.drop(items, on: .tabs(before: nil), in: profile)
                    } isTargeted: { isEndTargeted = $0 }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The profile's name over its bookmarks, with a New Folder button on hover.
/// Dropping onto it bookmarks the item (at the top), which also works before any
/// bookmark exists, without the sidebar changing shape mid-drag.
struct ProfileHeader: View {
    let profile: Profile
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    @State private var isTargeted = false

    var body: some View {
        HStack(spacing: 6) {
            Text(profile.name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            if isTargeted {
                Label("Bookmark", systemImage: "bookmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.trailing, 8)
            } else {
                IconButton(systemName: "folder.badge.plus", help: "New Folder") {
                    store.newFolder(of: profile)
                }
                .opacity(isHovering ? 1 : 0)
                .allowsHitTesting(isHovering)
            }
        }
        .padding(.leading, 8)
        .frame(height: 26)
        .background {
            ConcentricRectangle.concentric(minimum: 8)
                .fill(Color.accentColor.opacity(isTargeted ? 0.14 : 0))
        }
        .onHover { isHovering = $0 }
        .dropDestination(for: SidebarDragItem.self) { items, _ in
            store.drop(items, on: .bookmarks(.root, before: profile.bookmarks.first?.id), in: profile)
        } isTargeted: { isTargeted = $0 }
    }
}

// MARK: - Trackpad swipes

/// Watches two-finger scroll gestures over its bounds. A gesture that starts mostly
/// horizontal is claimed (and kept from the views underneath); vertical ones pass through,
/// so the tab list still scrolls normally.
struct SwipeCatcher: NSViewRepresentable {
    var onChange: (CGFloat) -> Void
    var onEnd: (CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> SwipeCatcherView {
        SwipeCatcherView()
    }

    func updateNSView(_ view: SwipeCatcherView, context: Context) {
        view.onChange = onChange
        view.onEnd = onEnd
    }
}

final class SwipeCatcherView: NSView {
    var onChange: ((CGFloat) -> Void)?
    /// The total translation and the finger's speed at release (points per second).
    var onEnd: ((CGFloat, CGFloat) -> Void)?
    /// Recent (time, translation) samples, for the speed at release.
    private var samples: [(time: TimeInterval, translation: CGFloat)] = []

    private var monitor: Any?
    private var isTracking = false
    private var hasDecided = false
    private var isClaimed = false
    private var translation: CGFloat = 0
    private var swallowsMomentum = false
    /// Ends a claimed swipe if its "ended" event never arrives, so the pages can't stay stuck mid-drag.
    private var watchdog: DispatchWorkItem?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard event.window === window else { return event }

        // Inertia after a claimed swipe would otherwise scroll whatever is underneath.
        if !event.momentumPhase.isEmpty {
            guard swallowsMomentum else { return event }
            if event.momentumPhase == .ended || event.momentumPhase == .cancelled { swallowsMomentum = false }
            return nil
        }
        // Anything else (a new gesture anywhere in the window, a mouse wheel) means the
        // swipe's inertia is over, or never came (fingers stopped before lifting): the next
        // scroll's own inertia must go through. A claimed swipe's end sets it again below.
        swallowsMomentum = false

        switch event.phase {
        case .began:
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return event }
            isTracking = true
            hasDecided = false
            isClaimed = false
            translation = 0
            samples = []
            swallowsMomentum = false
            return event

        case .changed where isTracking:
            let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
            if !hasDecided {
                guard abs(dx) + abs(dy) > 1.5 else { return event }
                hasDecided = true
                isClaimed = abs(dx) > abs(dy) * 1.3
            }
            guard isClaimed else { return event }
            translation += dx
            samples.append((event.timestamp, translation))
            samples.removeAll { event.timestamp - $0.time > 0.1 }
            onChange?(translation)
            armWatchdog()
            return nil

        case .ended where isTracking, .cancelled where isTracking:
            isTracking = false
            guard isClaimed else { return event }
            finishClaimedSwipe()
            swallowsMomentum = true
            return nil

        default:
            return event
        }
    }

    private func finishClaimedSwipe() {
        watchdog?.cancel()
        watchdog = nil
        guard isClaimed else { return }
        isClaimed = false
        isTracking = false
        onEnd?(translation, velocity)
    }

    /// Speed over the last tenth of a second before the fingers lifted.
    private var velocity: CGFloat {
        guard let first = samples.first, let last = samples.last, last.time - first.time > 0.005 else { return 0 }
        return (last.translation - first.translation) / CGFloat(last.time - first.time)
    }

    private func armWatchdog() {
        watchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.finishClaimedSwipe() }
        watchdog = item
        // Trackpads send nothing while the fingers rest: a pause mid-swipe isn't its end.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }
}
