@testable import AgentsMate

/// Numbers for a store's variants, counting up from 1,000,002, so a test can name them.
@MainActor
func countingVariants(from first: Int = 1_000_002) -> () -> Int {
    var next = first - 1
    return { next += 1; return next }
}
