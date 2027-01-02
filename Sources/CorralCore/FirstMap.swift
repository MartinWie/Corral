extension Sequence {
    /// The first result that isn't nil, each worked out once and none after it. (`lazy.compactMap { … }.first` works its
    /// result out twice: to find it and to return it.)
    public func firstMap<T>(_ transform: (Element) throws -> T?) rethrows -> T? {
        for element in self { if let found = try transform(element) { return found } }
        return nil
    }
}
