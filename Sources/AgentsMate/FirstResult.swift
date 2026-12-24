extension Sequence {
    /// The first result that is not nil, asking each element once and none
    /// after it. `lazy.compactMap(_:).first` asks the element it finds twice
    /// and crashes when the second answer is nil, so a question whose answer
    /// can change between the two, such as one that reads a file, is asked here.
    func firstResult<Result>(_ ask: (Element) throws -> Result?) rethrows -> Result? {
        for element in self {
            if let result = try ask(element) { return result }
        }
        return nil
    }
}
