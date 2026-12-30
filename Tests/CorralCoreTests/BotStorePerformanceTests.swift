@testable import CorralCore
import Foundation
import Testing

/// Long bot chats: the first read, each message added and one place's messages, all on the main thread in the app.
extension CorePerformanceTests {
    /// A channel's file: short questions, answers of 0.2 to 6 KB, every fifth message in a thread.
    private func writeRoom(_ root: URL, _ room: UUID, messages: Int = .max, bytes: Int = .max) throws -> (count: Int, thread: UUID) {
        let bot = UUID(), thread = UUID(), answers = [200, 700, 1_500, 400, 6_000, 900, 2_500, 300]
        let words = "The cache is read before the index is open, so \"walrus\" misses. Ünïcode → fine.\n"
        var data = Data(), n = 0
        while n < messages, data.count < bytes {
            let said = n % 2 == 1, size = said ? answers[n / 2 % answers.count] : 90
            let text = String(String(repeating: words, count: size / words.count + 1).prefix(size))
            let m = BotMessage(id: n == 0 ? thread : UUID(), bot: said ? bot : nil, name: said ? "Heron" : nil, text: text,
                               date: Date(timeIntervalSince1970: 1_790_000_000 + Double(n) * 60), thread: n > 0 && n % 5 == 0 ? thread : nil)
            data.append(try WorkspaceStore.encoder.encode(m))
            data.append(0x0A)
            n += 1
        }
        let dir = root.appendingPathComponent("rooms")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent("\(room.uuidString).jsonl"))
        return (n, thread)
    }

    private func footprint() -> Double {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ok == KERN_SUCCESS ? Double(info.phys_footprint) / 1e6 : 0
    }

    /// Median, with the fastest and slowest printed.
    private func median(_ name: String, _ xs: [Double]) -> Double {
        let s = xs.sorted()
        print("PERF   \(name): min \(String(format: "%.4f", s[0])), max \(String(format: "%.4f", s[s.count - 1])), n \(s.count)")
        return s[s.count / 2]
    }

    @Test(arguments: [(name: "4 MB", messages: Int.max, bytes: (4 << 20) - 8_000, load: 1_000.0, step: 5.0),
                      (name: "200 messages", messages: 200, bytes: Int.max, load: 100.0, step: 2.0)])
    func botChats(_ c: (name: String, messages: Int, bytes: Int, load: Double, step: Double)) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let room = UUID(), made = try writeRoom(root, room, messages: c.messages, bytes: c.bytes)
        let label = "\(c.name), \(made.count) messages"

        let before = footprint()
        let held = BotStore(root: root)
        #expect(held.messages(room).count == made.count)
        print("PERF   bot chat memory MB (\(label)): \(String(format: "%.1f", footprint() - before))")

        var loads: [Double] = []
        for _ in 0..<15 {
            let store = BotStore(root: root)
            loads.append(ms { _ = store.messages(room) })
        }
        budget("bot chat first load ms (\(label))", median("load", loads), below: c.load)
        budget("bot chat last message ms (\(label))", median("last", (0..<15).map { _ in
            let store = BotStore(root: root)
            return ms { _ = store.last(room) }
        }), below: c.load)

        var main: [Double] = [], thread: [Double] = [], found: [Double] = []
        for _ in 0..<200 {
            main.append(ms { _ = held.messages(BotPlace(room: room)) })
            thread.append(ms { _ = held.messages(BotPlace(room: room, thread: made.thread)) })
            found.append(ms { _ = held.messages(BotPlace(room: room)).contains { $0.id == room } })
        }
        budget("bot chat place ms (\(label))", median("place", main), below: c.step)
        budget("bot chat thread ms (\(label))", median("thread", thread), below: c.step)
        budget("bot chat id lookup ms (\(label))", median("lookup", found), below: c.step)

        var unsaved: [Double] = [], saved: [Double] = []
        for i in 0..<200 {
            let m = BotMessage(text: "Message \(i) with a few words in it")
            unsaved.append(ms { held.append(m, to: room, saved: false) })
            held.drop(m.id, from: room)
            saved.append(ms { held.append(m, to: room) })
        }
        budget("bot chat append ms, memory only (\(label))", median("append unsaved", unsaved), below: c.step)
        budget("bot chat append ms (\(label))", median("append", saved), below: c.step)
        #expect(held.messages(room).count == made.count + 200)
    }
}
