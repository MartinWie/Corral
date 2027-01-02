import AVKit
import SwiftUI
import UIKit

/// The session's images and videos, newest first; a tap opens them full screen.
struct MediaGrid: View {
    let store: MediaStore
    @Environment(\.dismiss) private var dismiss
    @Namespace private var zoom
    @State private var shown: MediaFile?
    /// Where the viewer is: closing zooms back to that tile.
    @State private var current: String?

    private var footnote: String? {
        if let error = store.error { return error }
        if store.listing.incomplete { return "The folder is large: some of it wasn’t searched." }
        if store.listing.truncated { return "Showing the newest \(store.files.count)." }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if !store.loaded {
                    ProgressView().containerRelativeFrame(.vertical)
                } else if store.files.isEmpty, let note = store.listing.note {
                    ContentUnavailableView("No Images or Videos", systemImage: "folder", description: Text(note))
                        .containerRelativeFrame(.vertical)
                } else if store.files.isEmpty, let error = store.error {
                    ContentUnavailableView {
                        Label("Can’t Load", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await store.refresh() } }
                    }
                    .containerRelativeFrame(.vertical)
                } else if store.files.isEmpty {
                    ContentUnavailableView("No Images or Videos", systemImage: "photo.on.rectangle.angled",
                                           description: Text("The images and videos this session works on show up here."))
                        .containerRelativeFrame(.vertical)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 2)], spacing: 2) {
                        ForEach(store.files) { f in
                            Button { shown = f } label: { MediaTile(store: store, file: f) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("media-" + f.name)
                                .matchedTransitionSource(id: f.id, in: zoom)
                        }
                    }
                    if let footnote {
                        Text(footnote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding()
                    }
                }
            }
            .navigationTitle("Images and Videos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", systemImage: "xmark", role: .close) { dismiss() }
                        .tint(Color.primary)
                }
            }
            .refreshable { await store.refresh() }
            .fullScreenCover(item: $shown) { f in
                MediaViewer(store: store, files: store.files, start: f, current: $current)
                    .navigationTransition(.zoom(sourceID: current ?? f.id, in: zoom))
            }
        }
        .task {
            await store.refresh()
            store.markSeen()
        }
        .onChange(of: store.files.first?.id) { store.markSeen() }
    }
}

private struct MediaTile: View {
    let store: MediaStore
    let file: MediaFile
    @State private var image: UIImage?

    private var size: String { file.size.formatted(.byteCount(style: .file)) }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .transition(.opacity)
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay {
                            Image(systemName: file.isVideo ? "play.circle" : "photo")
                                .font(.title)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .overlay(alignment: .bottomLeading) {
                // Videos and images too big to load on their own: what a tap would fetch.
                if file.isVideo || file.size > MediaStore.autoLoad {
                    Text(size)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
            }
            .clipped()
            .contentShape(.rect)
            .animation(.easeOut(duration: 0.2), value: image != nil)
            .task(id: file.id) { if let i = await store.thumbnail(file) { image = i } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(file.isVideo ? "Video" : "Image"), \(file.name), \(file.date.formatted(.relative(presentation: .named)))")
            .accessibilityAddTraits([.isButton, .isImage])
    }
}

/// Full screen, swiping between them; pinch or double-tap zooms images.
struct MediaViewer: View {
    let store: MediaStore
    /// As it was when opened: a refresh underneath doesn't move the pages.
    @State private var files: [MediaFile]
    @Binding var current: String?
    @State private var selection: String
    @State private var urls: [String: URL] = [:]

    init(store: MediaStore, files: [MediaFile], start: MediaFile, current: Binding<String?>) {
        self.store = store
        _files = State(initialValue: files)
        _current = current
        _selection = State(initialValue: start.id)
    }

    private var file: MediaFile? { files.first { $0.id == selection } }

    var body: some View {
        FullScreenPages(ids: files.map(\.id), selection: $selection, title: file?.name ?? "",
                        subtitle: file.map { $0.date.formatted(.relative(presentation: .named)) } ?? "", share: urls[selection]) { id in
            if let f = files.first(where: { $0.id == id }) {
                MediaPage(store: store, file: f, isCurrent: id == selection) { urls[id] = $0 }
            }
        }
        .onAppear { current = selection }
        .onChange(of: selection) { _, now in current = now }
        .onDisappear {
            VideoAudio.end()
            current = nil
        }
    }
}

/// What every full screen image or video is shown in: pages on black that close with a swipe, Close and Share.
struct FullScreenPages<Page: View>: View {
    let ids: [String]
    @Binding var selection: String
    var title = ""
    var subtitle = ""
    /// Once it is there.
    let share: URL?
    @ViewBuilder let page: (String) -> Page
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            MediaPager(ids: ids, selection: $selection, close: { dismiss() }, page: page)
                .background(Color.black.ignoresSafeArea())
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", systemImage: "xmark", role: .close) { dismiss() }
                            .tint(Color.primary)
                    }
                    if let share {
                        ToolbarItem(placement: .primaryAction) {
                            ShareLink(item: share) { Label("Share", systemImage: "square.and.arrow.up") }
                                .tint(Color.primary)
                        }
                    }
                }
        }
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape) { dismiss() }
    }
}

/// Instead of a page's image or video.
struct CantOpen: View {
    let error: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Can’t Open", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error)
        } actions: {
            Button("Try Again", action: retry)
        }
    }
}

/// The zoom transition closes a viewer on any swipe nothing in it takes. This pan takes those that mean something
/// else (`takes`, by velocity): recognizers around its view wait for it, a pager's scrolling doesn't.
private final class KeepOpen: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    private let takes: (CGPoint) -> Bool

    init(_ takes: @escaping (CGPoint) -> Bool) {
        self.takes = takes
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delegate = self
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { takes(velocity(in: view)) }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let view, let around = other.view else { return false }
        return !around.isDescendant(of: view) && !(around is UIScrollView)
    }
}

/// The zoom transition closes a viewer on a swipe straight down only, and not when that is over at once. This pan takes the
/// others a thumb makes, upwards, slanted and quick: the page follows the finger, then the viewer closes or it goes back.
private final class SwipeAway: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    private let close: () -> Void
    /// Points per second. iOS's own gesture drops a flick this fast that ends within about 90 points.
    private static let quick: CGFloat = 600

    init(_ close: @escaping () -> Void) {
        self.close = close
        super.init(target: nil, action: nil)
        maximumNumberOfTouches = 1
        delegate = self
        addTarget(self, action: #selector(moved))
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        let v = velocity(in: view?.superview)
        return abs(v.y) > abs(v.x) && (v.y < 0 || v.y > Self.quick || abs(v.x) > v.y * 0.2)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard let view, let around = other.view else { return false }
        return !around.isDescendant(of: view) && !(around is UIScrollView)
    }

    @objc private func moved() {
        guard let view else { return }
        let by = translation(in: view.superview), v = velocity(in: view.superview)
        switch state {
        case .changed: view.transform = CGAffineTransform(translationX: by.x, y: by.y)
        case .ended where abs(by.y + v.y * 0.15) > 90 && by.y * v.y >= 0: close()
        case .ended, .cancelled, .failed:
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) { view.transform = .identity }
        default: break
        }
    }
}

/// One page at a time, swiped sideways. UIKit's: SwiftUI's paging TabView stopped between two pages when
/// something changed under a swipe (the title does with every page).
private struct MediaPager<Page: View>: UIViewControllerRepresentable {
    let ids: [String]
    @Binding var selection: String
    let close: () -> Void
    @ViewBuilder let page: (String) -> Page

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal, options: [.interPageSpacing: 16])
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        pager.view.backgroundColor = .clear
        // A swipe to the right the pager doesn't take would close the viewer, also when it only has no page there
        // yet (a quick second swipe). Only the first page's may.
        pager.view.addGestureRecognizer(KeepOpen { [weak c = context.coordinator] v in
            abs(v.x) > abs(v.y) && (v.x < 0 || c?.parent.selection != c?.parent.ids.first)
        })
        pager.view.addGestureRecognizer(SwipeAway { [weak c = context.coordinator] in c?.parent.close() })
        pager.setViewControllers([context.coordinator.host(selection)], direction: .forward, animated: false)
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        context.coordinator.parent = self
        // The pages there are take what changed; the pager itself is left alone.
        for (id, host) in context.coordinator.hosts { host.rootView = page(id) }
    }

    final class Host: UIHostingController<Page> {
        let id: String

        init(_ id: String, _ page: Page) {
            self.id = id
            super.init(rootView: page)
            view.backgroundColor = .clear
            // The pager sits inside the safe area already.
            safeAreaRegions = []
        }

        required init?(coder: NSCoder) { fatalError("not used") }
    }

    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: MediaPager
        /// The page shown and its neighbours.
        private(set) var hosts: [String: Host] = [:]

        init(_ parent: MediaPager) { self.parent = parent }

        func host(_ id: String) -> Host {
            if let h = hosts[id] { return h }
            let h = Host(id, parent.page(id))
            hosts[id] = h
            return h
        }

        private func neighbour(_ of: UIViewController, _ step: Int) -> UIViewController? {
            guard let id = (of as? Host)?.id, let i = parent.ids.firstIndex(of: id), parent.ids.indices.contains(i + step) else { return nil }
            return host(parent.ids[i + step])
        }

        func pageViewController(_ p: UIPageViewController, viewControllerBefore v: UIViewController) -> UIViewController? { neighbour(v, -1) }
        func pageViewController(_ p: UIPageViewController, viewControllerAfter v: UIViewController) -> UIViewController? { neighbour(v, 1) }

        func pageViewController(_ p: UIPageViewController, didFinishAnimating finished: Bool, previousViewControllers: [UIViewController],
                                transitionCompleted completed: Bool) {
            guard completed, let id = (p.viewControllers?.first as? Host)?.id, let i = parent.ids.firstIndex(of: id) else { return }
            let near = Set(parent.ids[max(0, i - 1)...min(parent.ids.count - 1, i + 1)])
            hosts = hosts.filter { near.contains($0.key) }
            parent.selection = id
        }
    }
}

private struct MediaPage: View {
    let store: MediaStore
    let file: MediaFile
    let isCurrent: Bool
    let loaded: (URL) -> Void
    @State private var url: URL?
    @State private var error: String?
    /// Past `autoLoad` it waits for a tap.
    @State private var asked = false
    @State private var attempt = 0

    private struct Load: Equatable {
        let wanted: Bool
        let attempt: Int
    }

    private var wanted: Bool { isCurrent && (asked || file.size <= MediaStore.autoLoad) }

    var body: some View {
        Group {
            if let url {
                if file.isVideo {
                    VideoPage(url: url, playing: isCurrent)
                } else {
                    ZoomableImage(url: url)
                        .accessibilityElement()
                        .accessibilityLabel(file.name)
                        .accessibilityAddTraits(.isImage)
                }
            } else if let error {
                CantOpen(error: error) { attempt += 1 }
            } else if let p = store.progress[file.id] {
                ProgressView(value: p) { Text(file.size.formatted(.byteCount(style: .file))) }
                    .frame(maxWidth: 200)
                    .tint(.white)
            } else if file.size > MediaStore.autoLoad, !asked {
                Button("Load \(file.size.formatted(.byteCount(style: .file)))", systemImage: "arrow.down.circle") {
                    asked = true
                }
                .buttonStyle(.glass)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Only the page shown loads (the pager builds neighbours early); swiping away stops the fetch.
        .task(id: Load(wanted: wanted, attempt: attempt)) {
            if wanted { await load() }
        }
    }

    private func load() async {
        guard url == nil else { return }
        error = nil
        do {
            let u = try await store.local(file)
            url = u
            loaded(u)
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? SSHLink.describe(error)
        }
    }
}

/// Plays while its page is the one shown.
private struct VideoPage: View {
    let url: URL
    let playing: Bool
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear {
                if player == nil { player = AVPlayer(url: url) }
                if playing { play() }
            }
            .onChange(of: playing) { _, now in if now { play() } else { player?.pause() } }
            .onDisappear {
                player?.pause()
                player = nil
            }
    }

    private func play() {
        VideoAudio.begin()
        player?.play()
    }
}

/// Sound with the ringer off while a video plays, as in Photos; others' audio resumes after.
private enum VideoAudio {
    private static var active = false

    static func begin() {
        guard !active else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback)
        active = (try? session.setActive(true)) != nil
    }

    static func end() {
        guard active else { return }
        active = false
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.soloAmbient)
    }
}

/// Pinch, pan and double-tap like Photos: the image fits, stays centred while zoomed, and a new size
/// (rotation) starts over. Decoded off the main thread, at most `MediaStore.maxPixels` on a side.
struct ZoomableImage: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> ZoomView {
        let view = ZoomView()
        let url = url
        view.loading = Task { [weak view] in
            let image = await MediaStore.downsample(url, to: MediaStore.maxPixels)
            if !Task.isCancelled { view?.image = image }
        }
        return view
    }

    func updateUIView(_ view: ZoomView, context: Context) {}

    static func dismantleUIView(_ view: ZoomView, coordinator: ()) { view.loading?.cancel() }

    final class ZoomView: UIScrollView, UIScrollViewDelegate {
        private let imageView = UIImageView()
        private var laidOutFor: CGSize = .zero
        var loading: Task<Void, Never>?

        var image: UIImage? {
            didSet {
                imageView.image = image
                laidOutFor = .zero
                setNeedsLayout()
            }
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            delegate = self
            maximumZoomScale = 5
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            decelerationRate = .fast
            isScrollEnabled = false
            addSubview(imageView)
            let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
            // Zoomed in, a drag moves the image, past its edge too.
            addGestureRecognizer(KeepOpen { [weak self] _ in (self?.zoomScale ?? 1) > 1.001 })
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = image?.size, size.width > 0, size.height > 0, bounds.width > 0 else { return }
            if laidOutFor != bounds.size {
                // Fit, at zoom 1.
                laidOutFor = bounds.size
                zoomScale = 1
                let fit = min(bounds.width / size.width, bounds.height / size.height)
                imageView.frame = CGRect(origin: .zero, size: CGSize(width: size.width * fit, height: size.height * fit))
                contentSize = imageView.frame.size
                center()
                contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
            } else {
                center()
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

        /// Fingers that hardly pinched: it looks as before, so a swipe has to close it as before.
        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            if scale > 1, scale < 1.08 { setZoomScale(1, animated: true) }
        }

        private func center() {
            let x = max(0, (bounds.width - contentSize.width) / 2), y = max(0, (bounds.height - contentSize.height) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if contentInset != inset { contentInset = inset }
            // Fitting, there is nothing to pan: the swipe is the pager's.
            isScrollEnabled = zoomScale > 1.001
        }

        @objc private func doubleTap(_ g: UITapGestureRecognizer) {
            if zoomScale > 1 {
                setZoomScale(1, animated: true)
            } else {
                let at = g.location(in: imageView)
                let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
                zoom(to: CGRect(x: at.x - size.width / 2, y: at.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}
