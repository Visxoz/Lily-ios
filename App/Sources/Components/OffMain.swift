/// For work too slow for the main actor
@concurrent
func offMain<T: Sendable>(_ work: @Sendable () throws -> T) async rethrows -> T {
    try work()
}
