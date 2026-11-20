import Foundation

/// Deterministic random numbers (SplitMix64), so that a dataset can be
/// regenerated exactly from its seed.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func chance(_ probability: Double) -> Bool {
        Double.random(in: 0..<1, using: &self) < probability
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[Int.random(in: 0..<values.count, using: &self)]
    }

    /// Log-uniform, for sizes and scales.
    mutating func logUniform(_ range: ClosedRange<Double>) -> Double {
        let value = Double.random(in: log(range.lowerBound)...log(range.upperBound), using: &self)
        return exp(value)
    }
}
