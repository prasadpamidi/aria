#if HALYARD_MLX
    import Foundation
    import MLX
    import MLXLMCommon

    // MARK: - MLXPrefixPlan

    /// How much of a new prompt an existing KV cache already holds (H4).
    ///
    /// A chat's next request repeats the previous prompt and adds a
    /// suffix: the reply and the new user message. The cache keeps the
    /// earlier prompt's keys and values, so only the suffix needs a
    /// prefill. Where the template renders an earlier part differently
    /// (a trimmed window, a summary, a changed system prompt), the two
    /// prompts part ways sooner. The cache is then cut back to where
    /// they still agree.
    struct MLXPrefixPlan: Equatable {
        /// Fewer shared tokens than this are not worth a cache: prefill
        /// from scratch.
        static let minimumReuse = 16

        /// Tokens the cache already holds that the new prompt repeats.
        let reused: Int
        /// Tokens to cut from the end of the cache before the prefill.
        let trim: Int

        /// Plans reuse of `cached` (the tokens the cache holds) for
        /// `prompt`. At least one prompt token is always left to
        /// prefill, because generation starts from the last prompt
        /// token's logits.
        static func plan(cached: [Int], prompt: [Int]) -> MLXPrefixPlan? {
            let limit = min(cached.count, prompt.count - 1)
            guard limit >= self.minimumReuse else {
                return nil
            }
            var shared = 0
            while shared < limit, cached[shared] == prompt[shared] {
                shared += 1
            }
            guard shared >= self.minimumReuse else {
                return nil
            }
            return MLXPrefixPlan(reused: shared, trim: cached.count - shared)
        }
    }

    // MARK: - SendableCheckout

    /// Carries a checkout out of the model context. The cache inside is
    /// used by one request at a time (`MLXPrefixCache` hands it out once).
    struct SendableCheckout: @unchecked Sendable {
        let value: MLXPrefixCache.Checkout
    }

    // MARK: - MLXPrefixCache

    /// The KV cache of one chat's last prompt, kept between requests so
    /// the next request prefills only its new suffix (H4).
    ///
    /// One request uses it at a time. A request that arrives while the
    /// cache is checked out runs with a fresh cache, as before H4. After
    /// a reply, the cache is cut back to its prompt. The reply's tokens
    /// come back in the next prompt as rendered by the template, which
    /// may differ from the sampled ones.
    final class MLXPrefixCache: @unchecked Sendable {
        // MARK: Internal

        struct Checkout {
            let cache: [KVCache]
            let input: LMInput
            let promptTokens: [Int]
            let reused: Int
        }

        /// Prefill tokens skipped and paid, summed over this provider's
        /// requests. For probes and logs.
        var totals: (reused: Int, prefilled: Int) {
            self.lock.withLock { (self.reusedTotal, self.prefilledTotal) }
        }

        /// Takes the cache for `input`, cut to the prefix it shares with
        /// the prompt, and returns the input to prefill: the suffix only.
        /// Returns nil when the cache can't be used. The caller then
        /// prefills the whole prompt into a new cache, which it can
        /// `checkIn` afterwards.
        func checkOut(input: LMInput, context: ModelContext, parameters: GenerateParameters) -> Checkout? {
            guard input.image == nil, input.video == nil, input.audio == nil, input.text.mask == nil else {
                return nil
            }
            let tokens = input.text.tokens.asArray(Int32.self).map(Int.init)
            let held: Entry? = self.lock.withLock {
                guard !self.busy else {
                    return nil
                }
                self.busy = true
                let entry = entry
                self.entry = nil
                return entry ?? Entry(tokens: [], cache: [])
            }
            guard let held else {
                return nil
            }
            let fresh = { () -> Checkout? in
                guard let cache = try? makePromptCache(model: context.model, parameters: parameters),
                      canTrimPromptCache(cache) else {
                    self.release()
                    return nil
                }
                self.count(reused: 0, prefilled: tokens.count)
                return Checkout(cache: cache, input: input, promptTokens: tokens, reused: 0)
            }
            guard !held.cache.isEmpty,
                  let plan = MLXPrefixPlan.plan(cached: held.tokens, prompt: tokens),
                  canTrimPromptCache(held.cache) else {
                return fresh()
            }
            if plan.trim > 0, trimPromptCache(held.cache, numTokens: plan.trim) != plan.trim {
                return fresh()
            }
            var suffix = MLXArray(tokens[plan.reused...].map(Int32.init))
            if input.text.tokens.ndim == 2 {
                suffix = suffix.reshaped([1, -1])
            }
            self.count(reused: plan.reused, prefilled: tokens.count - plan.reused)
            return Checkout(
                cache: held.cache,
                input: LMInput(text: .init(tokens: suffix)),
                promptTokens: tokens,
                reused: plan.reused
            )
        }

        /// Returns a cache after a finished reply: cut back to the
        /// prompt, kept for the next request.
        /// Returns whether the cache was kept.
        @discardableResult
        func checkIn(_ checkout: Checkout) -> Bool {
            let generated = (checkout.cache.first?.offset ?? 0) - checkout.promptTokens.count
            let trimmed = generated > 0 ? trimPromptCache(checkout.cache, numTokens: generated) : 0
            guard generated >= 0, trimmed == max(generated, 0) else {
                self.release()
                return false
            }
            Self.compact(checkout.cache)
            self.lock.withLock {
                self.entry = Entry(tokens: checkout.promptTokens, cache: checkout.cache)
                self.busy = false
            }
            return true
        }

        /// Copies each simple layer cache down to the tokens it holds.
        /// A trim only moves the offset and leaves the reply's slots in a
        /// buffer that the next request then writes into. The first Mac
        /// run decoded about 30% slower on such a reused cache than on a
        /// fresh one; a compact buffer makes the next write start a new
        /// one, as a fresh cache's first growth does.
        static func compact(_ cache: [KVCache]) {
            for layer in cache {
                guard let simple = layer as? KVCacheSimple, simple.offset > 0 else {
                    continue
                }
                let held = simple.state
                simple.state = held
                eval(held)
            }
        }

        /// Drops the cache after an error or a cancelled reply. Where
        /// generation stopped is not certain, so nothing is kept.
        func release() {
            self.lock.withLock {
                self.entry = nil
                self.busy = false
            }
        }

        // MARK: Private

        private struct Entry {
            let tokens: [Int]
            let cache: [KVCache]
        }

        private let lock = NSLock()
        private var entry: Entry?
        private var busy = false
        private var reusedTotal = 0
        private var prefilledTotal = 0

        private func count(reused: Int, prefilled: Int) {
            self.lock.withLock {
                self.reusedTotal += reused
                self.prefilledTotal += prefilled
            }
        }
    }
#endif
