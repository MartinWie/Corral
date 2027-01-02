import CorralCore
import Testing

@Test func theFirstMatchIsWorkedOutOnce() {
    var asked: [Int] = []
    func half(_ n: Int) -> Int? { asked.append(n); return n % 2 == 0 ? n / 2 : nil }
    #expect([1, 3, 4, 6].firstMap(half) == 2 && asked == [1, 3, 4])
    #expect([1, 3].firstMap(half) == nil && [Int]().firstMap(half) == nil)
}
