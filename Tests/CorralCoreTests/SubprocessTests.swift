@testable import CorralCore
import Foundation
import Testing

struct SubprocessTests {
    @Test func deadlineIncludesDescendantsAfterParentExit() async {
        let start = ContinuousClock.now
        let r = await Subprocess.run(["/bin/sh", "-c", "(trap '' TERM; sleep 12) >&2 & echo ready"], environment: [:], timeout: 4)
        #expect(r.timedOut && r.status != 0)
        #expect(String(decoding: r.out, as: UTF8.self) == "ready\n")
        #expect(start.duration(to: .now) < .seconds(9), "not the 12 s the descendant takes")
    }

    @Test func cancellationStopsTermIgnoringPipeline() async {
        let start = ContinuousClock.now
        let task = Task { await Subprocess.run(["/bin/sh", "-c", "trap '' TERM; cat"], environment: [:], timeout: 20,
            input: (["/bin/sh", "-c", "trap '' TERM; sleep 12"], [:])) }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let r = await task.value
        #expect(!r.timedOut && r.status != 0)
        #expect(start.duration(to: .now) < .seconds(9), "not the 12 s the feeder takes")
    }

    @Test func keepsLimitedOutputAndFeederFailure() async {
        let r = await Subprocess.run(["/bin/cat"], environment: [:], timeout: 5,
            input: (["/bin/sh", "-c", "dd if=/dev/zero bs=8192 count=64 2>/dev/null; echo broken >&2; exit 3"], [:]), limit: 31)
        #expect(r.status == 0 && r.inputFailure == "broken" && r.out.count == 31)
    }
}
