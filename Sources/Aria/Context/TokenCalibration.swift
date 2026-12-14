import Foundation

// MARK: - TokenCalibration

/// Learns how far a token estimate is from what the model counts (A1).
///
/// Core carries no vendor tokenizer, so `HeuristicTokenCounter` guesses
/// from characters. On FoundationModels the guess was off in both
/// directions (S15c): one tool cost twice the estimate, 200 tools 0.69×,
/// and every request paid a fixed cost the heuristic does not model. A
/// provider that reports usage, or counts with the model's own tokenizer,
/// says what each request really cost. Each such report is a sample;
/// the calibration fits `actual ≈ scale × estimate + overhead` to the
/// most recent ones and `CalibratedTokenCounter` applies it, so the
/// assembler's next request is budgeted in the model's tokens.
///
/// One calibration per model, held for as long as the app talks to it:
/// a calibration learned on one tokenizer says nothing about another.
public final class TokenCalibration: @unchecked Sendable {
    // MARK: Lifecycle

    /// - Parameters:
    ///   - samples: How many recent requests the fit uses.
    ///   - scales: The range a fitted scale is held to, so one odd
    ///     report cannot make the budget useless.
    ///   - maximumOverhead: The largest fixed per-request cost the fit
    ///     may claim.
    public init(samples: Int = 16, scales: ClosedRange<Double> = 0.5...3.0, maximumOverhead: Int = 400) {
        self.capacity = max(1, samples)
        self.scales = scales
        self.maximumOverhead = max(0, maximumOverhead)
    }

    // MARK: Public

    /// What a calibrated counter applies.
    public struct Fit: Sendable, Equatable {
        // MARK: Lifecycle

        public init(scale: Double, overhead: Int, samples: Int) {
            self.scale = scale
            self.overhead = overhead
            self.samples = samples
        }

        // MARK: Public

        /// No samples yet: the estimate as it is.
        public static let identity = Fit(scale: 1, overhead: 0, samples: 0)

        /// Model tokens per estimated token.
        public let scale: Double

        /// Model tokens every request costs on top (template, markers).
        public let overhead: Int

        /// Requests the fit was made from.
        public let samples: Int

        /// `estimate` in model tokens.
        public func apply(_ estimate: Int) -> Int {
            Int((Double(estimate) * self.scale).rounded(.up)) + self.overhead
        }
    }

    /// The current fit.
    public var fit: Fit {
        self.lock.withLock { self.current }
    }

    /// Record one request: `estimate` is what the uncalibrated counter
    /// made of it, `actual` what the model counted.
    public func record(estimate: Int, actual: Int) {
        guard estimate > 0, actual > 0 else {
            return
        }
        self.lock.withLock {
            self.pairs.append((Double(estimate), Double(actual)))
            if self.pairs.count > self.capacity {
                self.pairs.removeFirst(self.pairs.count - self.capacity)
            }
            self.current = self.refit()
        }
    }

    /// Record a request the assembler priced with a calibrated counter:
    /// `calibrated` is its figure under `fit`, which is undone so the
    /// sample is in the uncalibrated counter's terms.
    public func record(calibrated: Int, under fit: Fit, actual: Int) {
        let estimate = Double(max(0, calibrated - fit.overhead)) / max(fit.scale, 0.01)
        self.record(estimate: Int(estimate.rounded()), actual: actual)
    }

    // MARK: Private

    private static let minimumSamples = 3
    private static let minimumLineSamples = 8

    private let capacity: Int
    private let scales: ClosedRange<Double>
    private let maximumOverhead: Int
    private let lock = NSLock()
    private var pairs: [(estimate: Double, actual: Double)] = []
    private var current = Fit.identity

    /// The median ratio of model to estimate, unless a straight line
    /// through the samples does clearly better.
    ///
    /// A line (scale plus a fixed per-request cost) needs at least
    /// `minimumLineSamples` requests spanning sizes at least 30% of
    /// their mean apart, must stay in bounds, and must miss the samples
    /// by at most three quarters of what the ratio misses. On the Mac a
    /// line fitted from four or five requests of similar size flipped
    /// between 1.5× + 0 and 0.92× + 396 from one run to the next, and a
    /// request priced right after a flip missed by up to half (A1b).
    ///
    /// Few samples move it only in the safe direction. The first
    /// request of a chat on the Mac counted 176 or 714 against an
    /// estimate of 328, and a ratio of 0.54 taken from it priced the
    /// second request 72% low. So the estimate stands until
    /// `minimumSamples` requests, and the scale goes below 1 only from
    /// `minimumLineSamples`.
    private func refit() -> Fit {
        guard self.pairs.count >= Self.minimumSamples else {
            return Fit(scale: 1, overhead: 0, samples: self.pairs.count)
        }
        let ratios = self.pairs.map { $0.actual / $0.estimate }.sorted()
        let floor = self.pairs.count >= Self.minimumLineSamples
            ? self.scales.lowerBound
            : max(1, self.scales.lowerBound)
        let median = min(max(ratios[ratios.count / 2], floor), self.scales.upperBound)
        let ratioFit = Fit(scale: median, overhead: 0, samples: self.pairs.count)
        guard let line = self.lineFit(), self.miss(line) <= self.miss(ratioFit) * 0.75 else {
            return ratioFit
        }
        return line
    }

    /// Least squares through the samples, when they allow one in bounds.
    private func lineFit() -> Fit? {
        let count = Double(self.pairs.count)
        let estimates = self.pairs.map(\.estimate)
        let meanEstimate = estimates.reduce(0, +) / count
        let meanActual = self.pairs.map(\.actual).reduce(0, +) / count
        let spread = (estimates.max() ?? 0) - (estimates.min() ?? 0)
        guard self.pairs.count >= Self.minimumLineSamples, spread >= meanEstimate * 0.3 else {
            return nil
        }
        var covariance = 0.0
        var variance = 0.0
        for pair in self.pairs {
            covariance += (pair.estimate - meanEstimate) * (pair.actual - meanActual)
            variance += (pair.estimate - meanEstimate) * (pair.estimate - meanEstimate)
        }
        let slope = covariance / variance
        let intercept = meanActual - slope * meanEstimate
        guard self.scales.contains(slope), intercept >= 0, intercept <= Double(self.maximumOverhead) else {
            return nil
        }
        return Fit(scale: slope, overhead: Int(intercept.rounded()), samples: self.pairs.count)
    }

    /// Mean of |fit(estimate) − actual| ÷ actual over the samples.
    private func miss(_ fit: Fit) -> Double {
        let total = self.pairs.reduce(0.0) { sum, pair in
            sum + abs(Double(fit.apply(Int(pair.estimate))) - pair.actual) / pair.actual
        }
        return total / Double(self.pairs.count)
    }
}

// MARK: - CalibratedTokenCounter

/// A counter whose estimates are put in the model's tokens by a
/// `TokenCalibration` (A1).
///
/// Every piece is scaled by the fit; the fixed per-request cost is
/// reported as `perRequestTokens`, which the assembler holds back once
/// a request. Before the first sample it counts exactly as `base`.
public struct CalibratedTokenCounter: TokenCounter {
    // MARK: Lifecycle

    public init(base: any TokenCounter = HeuristicTokenCounter(), calibration: TokenCalibration) {
        self.base = base
        self.calibration = calibration
    }

    // MARK: Public

    public let base: any TokenCounter
    public let calibration: TokenCalibration

    public var perRequestTokens: Int {
        self.base.perRequestTokens + self.calibration.fit.overhead
    }

    public func count(text: String) -> Int {
        self.scaled(self.base.count(text: text))
    }

    public func count(tool: ToolDefinition) -> Int {
        self.scaled(self.base.count(tool: tool))
    }

    public func count(message: Message) -> Int {
        self.scaled(self.base.count(message: message))
    }

    // MARK: Private

    private func scaled(_ tokens: Int) -> Int {
        guard tokens > 0 else {
            return 0
        }
        return max(1, Int((Double(tokens) * self.calibration.fit.scale).rounded(.up)))
    }
}
