import Foundation

/// Token counts for a single assistant message, as reported by the `usage`
/// object on Claude Code's session JSONL lines.
///
/// Field names mirror the on-disk keys (`input_tokens`,
/// `cache_creation_input_tokens`, …) so the mapping stays obvious. The two
/// `ephemeral*` counts are the `usage.cache_creation` breakdown — they sum to
/// ``cacheCreationInputTokens`` when present, and are both zero on older lines
/// that don't carry the breakdown.
public struct TokenUsage: Sendable, Hashable, Codable {
    /// Uncached prompt tokens (`input_tokens`).
    public var inputTokens: Int
    /// Generated tokens (`output_tokens`).
    public var outputTokens: Int
    /// Tokens written to the prompt cache (`cache_creation_input_tokens`).
    public var cacheCreationInputTokens: Int
    /// Tokens served from the prompt cache (`cache_read_input_tokens`).
    public var cacheReadInputTokens: Int
    /// Cache writes with the 5-minute TTL (`cache_creation.ephemeral_5m_input_tokens`).
    public var ephemeral5mInputTokens: Int
    /// Cache writes with the 1-hour TTL (`cache_creation.ephemeral_1h_input_tokens`).
    public var ephemeral1hInputTokens: Int

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheCreationInputTokens: Int = 0,
        cacheReadInputTokens: Int = 0,
        ephemeral5mInputTokens: Int = 0,
        ephemeral1hInputTokens: Int = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheCreationInputTokens = cacheCreationInputTokens
        self.cacheReadInputTokens = cacheReadInputTokens
        self.ephemeral5mInputTokens = ephemeral5mInputTokens
        self.ephemeral1hInputTokens = ephemeral1hInputTokens
    }

    /// Every token the request touched: uncached input + output + cache writes
    /// + cache reads. This is the number the popover's token columns show — it
    /// is *not* cost-weighted (see ``ModelPricing/costUSD(for:)`` for that).
    public var totalTokens: Int {
        inputTokens + outputTokens + cacheCreationInputTokens + cacheReadInputTokens
    }

    /// `true` when the line reported no tokens at all — e.g. Claude Code's
    /// `<synthetic>` assistant messages, which carry an all-zero `usage`.
    public var isEmpty: Bool { totalTokens == 0 }

    /// Field-wise sum, for aggregating many messages into one row.
    public static func + (lhs: TokenUsage, rhs: TokenUsage) -> TokenUsage {
        TokenUsage(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cacheCreationInputTokens: lhs.cacheCreationInputTokens + rhs.cacheCreationInputTokens,
            cacheReadInputTokens: lhs.cacheReadInputTokens + rhs.cacheReadInputTokens,
            ephemeral5mInputTokens: lhs.ephemeral5mInputTokens + rhs.ephemeral5mInputTokens,
            ephemeral1hInputTokens: lhs.ephemeral1hInputTokens + rhs.ephemeral1hInputTokens
        )
    }

    public static let zero = TokenUsage()
}

/// Identity of one assistant reply: a 64-bit hash of `message.id` together with
/// `requestId`.
///
/// Claude Code can write one reply as several JSONL lines, one per content
/// block, each repeating the same `message.usage`. A resumed or forked session
/// also copies earlier lines into a new file. Lines with equal keys are copies
/// of one reply and count once. A hash keeps the key to 8 bytes, which matters
/// because ``SessionCorpusIndex`` holds one per reply of the whole corpus. At
/// 64 bits, the chance that any two of three million distinct replies collide
/// is about 2e-7.
public struct ReplyKey: Sendable, Hashable, Comparable, Codable {
    public let hash: UInt64

    public init(hash: UInt64) { self.hash = hash }

    /// Key for a reply. A missing `requestId` is part of the key: a line with
    /// an id and no request id is a copy only of another such line.
    public init(messageID: String, requestID: String?) {
        // FNV-1a over `message.id`, a separator, a has-request flag and
        // `requestId`, then a finaliser so near-equal ids spread across the
        // table. Fixed constants: the value is stable between runs.
        var state: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ byte: UInt8) {
            state ^= UInt64(byte)
            state = state &* 0x0000_0100_0000_01b3
        }
        for byte in messageID.utf8 { mix(byte) }
        mix(0)
        if let requestID {
            mix(1)
            for byte in requestID.utf8 { mix(byte) }
        } else {
            mix(0)
        }
        state ^= state >> 33
        state = state &* 0xff51_afd7_ed55_8ccd
        state ^= state >> 33
        self.hash = state
    }

    public static func < (lhs: ReplyKey, rhs: ReplyKey) -> Bool { lhs.hash < rhs.hash }

    /// Stored as the signed integer with the same bits, to keep the cache
    /// small. A binary property list does round-trip a `UInt64`, but writes it
    /// as a 16-byte integer, against 8 bytes for an `Int64`.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.hash = UInt64(bitPattern: try container.decode(Int64.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Int64(bitPattern: hash))
    }
}

/// One assistant reply from the session JSONLs (the earliest of the lines that
/// share its ``ReplyKey``), reduced to just what the stats layer needs: when it happened, where it came from, which model answered, and
/// how many tokens it burned.
///
/// Only `assistant` lines carrying a `message.usage` object become events —
/// `user`, `attachment`, `system`, `summary`, `queue-operation`, and the other
/// bookkeeping line types have no token counts to attribute.
public struct UsageEvent: Sendable, Hashable, Codable {
    /// The line's `timestamp`, parsed from ISO8601.
    public let timestamp: Date

    /// Mapped `entrypoint`. `nil` when the field is absent or holds a value
    /// this version doesn't know (forward compatibility — unknown sources are
    /// excluded from ``EntrypointBreakdown`` but still counted in token and
    /// cost totals, and carried as their own `nil` bucket by
    /// ``DailyUsageHistory/bySource``).
    public let entrypoint: Entrypoint?

    /// Raw `message.model`, e.g. `claude-sonnet-5`. `nil` when absent.
    public let modelID: String?

    /// Token counts from `message.usage`.
    public let usage: TokenUsage

    /// `isSidechain` — `true` for subagent/sidechain turns. These are separate
    /// API calls with their own token spend, so they are counted normally; the
    /// flag is kept only so callers can slice by it if they ever need to.
    public let isSidechain: Bool

    /// `sessionId`, for grouping or debugging.
    public let sessionID: String?

    /// Identity of the reply this line belongs to, or `nil` when the line has
    /// no `message.id` or an empty one. Lines without a key are never treated as copies.
    public let replyKey: ReplyKey?

    public init(
        timestamp: Date,
        entrypoint: Entrypoint? = nil,
        modelID: String? = nil,
        usage: TokenUsage,
        isSidechain: Bool = false,
        sessionID: String? = nil,
        replyKey: ReplyKey? = nil
    ) {
        self.timestamp = timestamp
        self.entrypoint = entrypoint
        self.modelID = modelID
        self.usage = usage
        self.isSidechain = isSidechain
        self.sessionID = sessionID
        self.replyKey = replyKey
    }

    /// Family the ``modelID`` maps to, or `nil` for IDs this version doesn't
    /// recognise (including Claude Code's `<synthetic>` placeholder).
    public var modelFamily: ModelFamily? {
        modelID.flatMap(ModelFamily.inferred(fromModelID:))
    }

    /// Estimated USD cost of this message, `0` when the model is unpriced.
    public var estimatedCostUSD: Double {
        guard let modelID, let pricing = ModelPricing.forModelID(modelID) else { return 0 }
        return pricing.costUSD(for: usage)
    }
}
