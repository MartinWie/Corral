@testable import CorralCore
import Foundation
import Testing

/// What a connection hands the main queue: in order, and a flood of hooks keeps the newest.
@MainActor
struct MainMailboxTests {
    @Test func orderAndHookLimit() async {
        let box = MainMailbox(hookLimit: 3)
        var seen: [String] = []
        // Posted while the main queue is ours: all wait for the one hop.
        let done = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            box.post(hook: true) { seen.append("h1") }
            box.post { seen.append("reply") }
            for i in 2...5 { box.post(hook: true) { seen.append("h\(i)") } }
            box.post { c.resume(returning: true) }
        }
        #expect(done)
        #expect(seen == ["reply", "h3", "h4", "h5"])
    }

    @Test func aGoneLinksHooksAreDropped() async {
        let box = MainMailbox()
        var seen: [String] = []
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            box.post(hook: true) { seen.append("old hook") }
            box.post { seen.append("reply") }
            box.dropHooks()
            box.post { c.resume() }
        }
        #expect(seen == ["reply"])
    }
}
