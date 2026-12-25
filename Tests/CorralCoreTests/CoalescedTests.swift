import CorralCore
import Foundation
import Testing

struct CoalescedTests {
    /// Asked for several times it runs once; asked for from its own run, or after, it runs again.
    @Test func runsOnceForManyAsks() async {
        let queue = DispatchQueue(label: "coalesced"), work = Coalesced()
        nonisolated(unsafe) var runs = 0
        for delay in [0, 0.02] {
            queue.sync {
                runs = 0
                for _ in 0..<5 {
                    work.run(on: queue, after: delay) {
                        runs += 1
                        if runs == 1 { work.run(on: queue, after: delay) { runs += 1 } }
                    }
                }
            }
            let end = Date().addingTimeInterval(5)
            while queue.sync(execute: { runs }) < 2, Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
            try? await Task.sleep(for: .milliseconds(60))
            #expect(queue.sync { runs } == 2)
        }
    }
}
