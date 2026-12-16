/// Inputs are successive AB / BA pairs. A tie or mixed direction is not a sweep.
package enum TrialOrder {
    package static func warning(_ times: [Double]) -> String? {
        guard times.count >= 4, times.count.isMultiple(of: 2) else { return nil }
        let pairs = stride(from: 0, to: times.count, by: 2)
        if pairs.allSatisfy({ times[$0] > times[$0 + 1] }) {
            return "First run slower in every pair"
        }
        if pairs.allSatisfy({ times[$0] < times[$0 + 1] }) {
            return "Second run slower in every pair"
        }
        return nil
    }
}
