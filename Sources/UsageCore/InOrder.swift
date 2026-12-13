/// Swift compiles its sort, about 3 KB of it, again for every type it's used on. Lists that are short or rarely sorted
/// share this one instead, which sorts their places. Long ones that people wait for keep their own.
extension Sequence {
    public func inOrder(_ isBefore: (Element, Element) -> Bool) -> [Element] {
        let all = Array(self)
        return places(all.count) { isBefore(all[$0], all[$1]) }.map { all[$0] }
    }
}

@inline(never)
private func places(_ count: Int, _ isBefore: (Int, Int) -> Bool) -> [Int] {
    (0..<count).sorted(by: isBefore)
}
