import Foundation

extension Array where Element: Sendable {
    /// Stops starting once `take` answers false or on cancelling, still taking those under way, returns those unstarted
    @discardableResult
    func concurrently<Answer: Sendable>(
        _ width: Int, _ work: @escaping @Sendable (Element) async -> Answer, take: (Answer) async -> Bool
    ) async -> ArraySlice<Element> {
        await withTaskGroup(of: Answer.self, returning: ArraySlice<Element>.self) { group in
            var next = startIndex, running = 0, going = true
            while going, next < endIndex, !Task.isCancelled {
                if running == width, let answer = await group.next() {
                    running -= 1
                    going = await take(answer)
                } else {
                    let item = self[next]
                    group.addTask { await work(item) }
                    next += 1
                    running += 1
                }
            }
            while let answer = await group.next() { _ = await take(answer) }
            return self[next...]
        }
    }
}
