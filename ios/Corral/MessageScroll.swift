import SwiftUI
import UIKit

/// Messages that open at their end and follow new ones, with `top` above the first (the loader of earlier ones, made
/// only when it comes near). Further up what is read stays where it is, whatever comes in above or below; a button
/// leads back to the end.
struct MessageScroll<Message: Identifiable & Equatable, Top: View, Row: View, Bottom: View>: View {
    let messages: [Message]
    /// Another number: the user opened or closed a row, and what is on screen stays, also at the end.
    var stay = 0
    @ViewBuilder let top: () -> Top
    @ViewBuilder let row: (Message) -> Row
    @ViewBuilder let bottom: () -> Bottom
    @State private var atEnd = true
    @State private var toEnd = 0

    var body: some View {
        // What bars, the message field and the keyboard cover: UIKit isn't told of all of it.
        GeometryReader { g in
            MessageList(messages: messages, stay: stay, top: top, row: row, bottom: bottom, covered: g.safeAreaInsets, toEnd: toEnd, atEnd: $atEnd)
                .ignoresSafeArea()
        }
            .overlay(alignment: .bottomTrailing) {
                if !atEnd {
                    Button { toEnd += 1 } label: {
                        Image(systemName: "arrow.down").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .padding(12)
                    .accessibilityLabel("Go to the latest message")
                    .accessibilityIdentifier("to-end")
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: atEnd)
    }
}

private struct MessageList<Message: Identifiable & Equatable, Top: View, Row: View, Bottom: View>: UIViewRepresentable {
    let messages: [Message]
    let stay: Int
    let top: () -> Top
    let row: (Message) -> Row
    let bottom: () -> Bottom
    let covered: EdgeInsets
    let toEnd: Int
    @Binding var atEnd: Bool

    @MainActor final class Coordinator {
        var messages: [Message] = []
        var toEnd = 0
        var stay = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MessageListView<Message.ID> {
        let v = MessageListView<Message.ID>()
        v.accessibilityIdentifier = "messages"
        return v
    }

    func updateUIView(_ v: MessageListView<Message.ID>, context: Context) {
        let c = context.coordinator, env = context.environment
        // Not from inside this update.
        v.onAtEnd = { now in DispatchQueue.main.async { if atEnd != now { atEnd = now } } }
        v.slides = !env.accessibilityReduceMotion
        v.content = { [messages] item in
            func made(_ view: some View) -> AnyView {
                AnyView(view.frame(maxWidth: .infinity, alignment: .leading).environment(\.self, env))
            }
            return switch item {
            case .top: made(top())
            case .message(_, let i): made(row(messages[i]))
            case .bottom: made(bottom())
            }
        }
        if stay != c.stay {
            c.stay = stay
            v.stay()
        }
        if messages != c.messages {
            let old = Dictionary(c.messages.map { ($0.id, $0) }) { $1 }
            v.show(messages.map(\.id), changed: Set(messages.filter { m in old[m.id].map { $0 != m } ?? false }.map(\.id)))
            c.messages = messages
        } else {
            v.refresh()
        }
        // After the rows: laid out with those of before, `content` would look up messages that are gone.
        let insets = UIEdgeInsets(top: covered.top, left: covered.leading, bottom: covered.bottom, right: covered.trailing)
        if v.covered != insets {
            // Along with the keyboard.
            if v.window == nil { v.covered = insets } else {
                context.animate {
                    v.covered = insets
                    v.layoutIfNeeded()
                }
            }
        }
        if toEnd != c.toEnd {
            c.toEnd = toEnd
            v.goToEnd()
        }
    }
}

/// The rows of a chat, those near the view made and measured, the others an estimate. One layout pass places them, sizes the
/// content and sets the offset, so nothing on screen moves but by the user's hand: SwiftUI's scroll views settle
/// these one after the other, and what is read jumps.
final class MessageListView<ID: Hashable>: UIScrollView, UIScrollViewDelegate {
    enum Item: Hashable {
        case top
        /// With its place in the list.
        case message(ID, Int)
        case bottom
    }

    enum Key: Hashable { case top, message(ID), bottom }

    private final class Row {
        let host: UIHostingController<AnyView>
        var view: UIView { host.view }
        init(_ content: AnyView) {
            host = UIHostingController(rootView: content)
            // Made off screen, a row would else count the bars it may lie under to its height.
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
        }
    }

    var content: (Item) -> AnyView = { _ in AnyView(EmptyView()) }
    var onAtEnd: (Bool) -> Void = { _ in }
    /// New messages move in.
    var slides = true
    var covered = UIEdgeInsets.zero {
        didSet {
            contentInset = UIEdgeInsets(top: covered.top, left: 0, bottom: covered.bottom, right: 0)
            verticalScrollIndicatorInsets = covered
            setNeedsLayout()
        }
    }

    private var items: [Item] = [.top, .bottom]
    private var order: [Key: Int] = [:]
    /// `starts` go with `items` and `heights`.
    private var isPlaced = false
    /// As measured for `width`; the ones not in it have an old height, or none.
    private var measured: Set<Key> = []
    private(set) var heights: [Key: CGFloat] = [:]
    /// Where each item begins, and where the last ends.
    private var starts: [CGFloat] = [0, 0, 0]
    private var rows: [Key: Row] = [:]
    private let holder = UIView()
    private var width: CGFloat = 0
    /// At the end, by the user's last move: kept there.
    private(set) var follows = true { didSet { if follows != oldValue { onAtEnd(follows) } } }
    /// What was in view after the last pass, with its place there: the first one still there holds the rest.
    private var held: [(key: Key, y: CGFloat)] = []
    /// The offset this view set last: another one is the user's.
    private var placed: CGFloat = 0
    private var arrived = false
    private var stays = false
    private var laying = false

    private static var spacing: CGFloat { 14 }
    private static var margin: CGFloat { 16 }
    private static var padding: CGFloat { 12 }
    private static var maxWidth: CGFloat { 760 }
    /// Rows this far out of view are made, and let go at twice that.
    private static var ahead: CGFloat { 700 }
    private static var nearEnd: CGFloat { 40 }

    init() {
        super.init(frame: .zero)
        order = [.top: 0, .bottom: 1]
        delegate = self
        alwaysBounceVertical = true
        contentInsetAdjustmentBehavior = .never
        keyboardDismissMode = .interactive
        addSubview(holder)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: What is shown

    private static func key(_ item: Item) -> Key {
        switch item {
        case .top: .top
        case .message(let id, _): .message(id)
        case .bottom: .bottom
        }
    }

    /// `changed`: those whose content did.
    func show(_ ids: [ID], changed: Set<ID>) {
        if isPlaced, abs(contentOffset.y - placed) > 0.01 { hold(contentOffset.y) }
        isPlaced = false
        let last = items.dropLast().last.map(Self.key)
        items = [.top] + ids.enumerated().map { .message($1, $0) } + [.bottom]
        order = Dictionary(items.enumerated().map { (Self.key($1), $0) }) { $1 }
        for id in changed { measured.remove(.message(id)) }
        heights = heights.filter { order[$0.key] != nil }
        measured = measured.filter { order[$0] != nil }
        for (key, row) in rows where order[key] == nil {
            row.view.removeFromSuperview()
            rows[key] = nil
        }
        // Not when the chat opens, or a whole other one comes.
        arrived = last != nil && last != .top && last != items.dropLast().last.map(Self.key) && order[last!] != nil
        refresh()
    }

    /// The rows there are, with what they show now; one that takes another height says so itself.
    func refresh() {
        for (key, row) in rows { if let i = order[key] { row.host.rootView = made(items[i]) } }
        // What it shows isn't among the messages, and a size it takes during a layout pass goes unheard (`grew`).
        measured.remove(.bottom)
        setNeedsLayout()
    }

    func goToEnd() {
        follows = true
        // Stops where it was heading.
        setContentOffset(contentOffset, animated: false)
        arrived = true
        setNeedsLayout()
    }

    /// A row is about to change by the user's hand: the next layout doesn't follow the end.
    func stay() {
        follows = false
        stays = true
        setNeedsLayout()
    }

    private func made(_ item: Item) -> AnyView {
        let key = Self.key(item)
        return AnyView(content(item)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGSize.self, of: \.size) { [weak self] in self?.grew(key, $0) })
    }

    /// A row changed by itself (a button's spinner, an error).
    private func grew(_ key: Key, _ size: CGSize) {
        guard !laying, let row = rows[key], abs(size.width - row.view.bounds.width) < 1, let was = heights[key], abs(was - size.height) > 0.5 else { return }
        measured.remove(key)
        setNeedsLayout()
    }

    // MARK: Layout

    private func measure(_ item: Item) {
        let key = Self.key(item)
        let row = rows[key] ?? {
            let row = Row(made(item))
            rows[key] = row
            holder.addSubview(row.view)
            return row
        }()
        guard !measured.contains(key) else { return }
        let fit = row.host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        heights[key] = ceil(fit.height * traitCollection.displayScale) / traitCollection.displayScale
        measured.insert(key)
        isPlaced = false
    }

    private func place() {
        guard !isPlaced else { return }
        isPlaced = true
        let known = measured.isEmpty ? 80 : measured.reduce(0) { $0 + heights[$1, default: 0] } / CGFloat(measured.count)
        // Whole points: rows between pixels are drawn blurred.
        let guess = known.rounded()
        var y = Self.padding
        starts.removeAll(keepingCapacity: true)
        for item in items {
            starts.append(y)
            let key = Self.key(item)
            // Nothing in them, no gap: the top's is known once it comes into view.
            let h = heights[key] ?? (key == .top || key == .bottom ? 0 : guess)
            if h > 0 { y += h + Self.spacing }
        }
        starts.append(max(Self.padding, y - Self.spacing))
    }

    private var end: CGFloat { max(-contentInset.top, starts.last! + Self.padding + contentInset.bottom - bounds.height) }

    /// The item at `y`.
    private func index(at y: CGFloat) -> Int {
        var low = 0, high = items.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= y { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private var isDragged = false
    private var isMoving: Bool { isDragged || isTracking || isDecelerating }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, !laying else { return }
        laying = true
        defer { laying = false }
        let now = min(bounds.width - covered.left - covered.right - Self.margin * 2, Self.maxWidth)
        guard now > 0 else { return }
        if now != width {
            // The old heights are good guesses until a row comes near.
            width = now
            measured = []
        }
        var y = contentOffset.y
        if isPlaced, abs(y - placed) > 0.01 { hold(y) }
        let before = starts.last ?? 0
        place()
        // A row's height moves the others, which brings more into view: a few rounds, each with less left to do.
        for _ in 0..<12 {
            y = wanted(y)
            let shown = index(at: y - Self.ahead)...index(at: y + bounds.height + Self.ahead)
            let new = shown.filter { !measured.contains(Self.key(items[$0])) || rows[Self.key(items[$0])] == nil }
            guard !new.isEmpty else { break }
            new.forEach { measure(items[$0]) }
            place()
        }
        y = wanted(y)
        let size = CGSize(width: bounds.width, height: starts.last! + Self.padding)
        if contentSize != size { contentSize = size }
        if abs(contentOffset.y - y) > 0.01 { contentOffset.y = y }
        placed = contentOffset.y
        arrange(y)
        hold(y)
        if arrived, follows, slides, window != nil, before > 0 { slide(min(starts.last! - before, bounds.height * 0.6)) }
        arrived = false
        if stays {
            stays = false
            follows = end - y <= Self.nearEnd
        }
    }

    /// Where the view belongs with the heights known now.
    private func wanted(_ y: CGFloat) -> CGFloat {
        if follows, !isMoving { return end }
        let kept = held.lazy.compactMap { h in self.order[h.key].map { self.starts[$0] - h.y } }.first
        guard !isMoving else { return kept ?? y }
        // Nothing of what was read is left: another conversation, or one that started over.
        if kept == nil, !held.isEmpty {
            follows = true
            return end
        }
        return min(max(kept ?? y, -contentInset.top), end)
    }

    private func hold(_ y: CGFloat) {
        held = (index(at: y)...index(at: y + bounds.height)).compactMap { i in
            let key = Self.key(items[i])
            // The loader goes, and what it made room for comes above the first message.
            return key == .top || key == .bottom && items.count > 2 ? nil : (key, starts[i] - y)
        }
    }

    private func arrange(_ y: CGFloat) {
        holder.frame = CGRect(x: covered.left + (bounds.width - covered.left - covered.right - width) / 2, y: 0, width: width, height: contentSize.height)
        let far = (y - Self.ahead * 2)...(y + bounds.height + Self.ahead * 2)
        for (key, row) in rows {
            guard let i = order[key] else { continue }
            let frame = CGRect(x: 0, y: starts[i], width: width, height: heights[key, default: 0])
            guard frame.maxY >= far.lowerBound, frame.minY <= far.upperBound else {
                row.view.removeFromSuperview()
                rows[key] = nil
                continue
            }
            if row.view.frame != frame { row.view.frame = frame }
            row.view.layoutIfNeeded()
        }
    }

    /// What came in moves up from below: only drawn so, everything is in its place already.
    private func slide(_ by: CGFloat) {
        guard by > 1 else { return }
        let a = CASpringAnimation(perceptualDuration: 0.3, bounce: 0)
        a.keyPath = "transform.translation.y"
        a.fromValue = by
        a.toValue = 0
        a.isAdditive = true
        a.duration = a.settlingDuration
        holder.layer.add(a, forKey: nil)
    }

    // MARK: The user's hand

    func scrollViewDidScroll(_ s: UIScrollView) {
        // Only the user leaves the end or comes back to it.
        guard isMoving, !laying, isPlaced else { return }
        follows = end - contentOffset.y <= Self.nearEnd
    }

    func scrollViewShouldScrollToTop(_ s: UIScrollView) -> Bool {
        follows = false
        return true
    }

    func scrollViewWillBeginDragging(_ s: UIScrollView) { isDragged = true }
    func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate: Bool) {
        isDragged = false
        setNeedsLayout()
    }
    func scrollViewDidEndDecelerating(_ s: UIScrollView) { setNeedsLayout() }
}
