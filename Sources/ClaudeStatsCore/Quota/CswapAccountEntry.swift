import Foundation

/// One account row of `cswap list --json`, reduced to what the popover draws.
///
/// ``CswapQuotaProvider`` builds these from the same run that serves the
/// default account's quota reading, so the popover can show every account
/// cswap manages. The default login's own block is still filled from the
/// hook-then-backup ladder (see ``FreshestQuotaProvider``); its entry only
/// says where that block sits and what it is called.
public struct CswapAccountEntry: Sendable, Equatable, Identifiable {
    /// What the block for this account shows.
    public enum State: Sendable, Equatable {
        /// A usable reading: at least one live window, fetched recently enough.
        case reading(QuotaSnapshot)
        /// No usable reading right now, but cswap had a good one less than
        /// ``CswapAccountParser/noReadingHorizon`` ago. The block keeps its rows
        /// and shows them as "no reading".
        case noReading(lastReadingAt: Date?)
        /// A single dimmed line instead of a block.
        case dimmed(DimmedReason)
    }

    /// Why an account is a dimmed line and not a block.
    public enum DimmedReason: Sendable, Equatable {
        /// No usable reading, and none that was good within the last 24 hours
        /// (or ever). Carries the date of the last good reading when known.
        case noRecentReading(lastReadingAt: Date?)
        /// `usageStatus` is `relogin_required`: the stored login is dead.
        case reloginRequired
        /// `usageStatus` is `api_key`: the account bills per token and has no
        /// subscription quota to show.
        case apiKey
    }

    public let id: String
    /// cswap's slot number, the order the popover lists accounts in. `nil`
    /// when the row carries none, which sorts after every numbered one.
    public let number: Int?
    /// cswap's `alias`, else the email, else the organisation name.
    public let name: String
    /// The row cswap marks `active: true`: the login Claude Code itself uses.
    public let isDefault: Bool
    /// `disabled: true`, an account held out of cswap's rotation. Carried for
    /// fidelity. The popover shows it like any other.
    public let isDisabled: Bool
    public let state: State

    public init(
        id: String,
        number: Int?,
        name: String,
        isDefault: Bool,
        isDisabled: Bool = false,
        state: State
    ) {
        self.id = id
        self.number = number
        self.name = name
        self.isDefault = isDefault
        self.isDisabled = isDisabled
        self.state = state
    }

    /// `true` for a state that is drawn as a block (rows with bars).
    public var isFullBlock: Bool {
        switch state {
        case .reading, .noReading: true
        case .dimmed: false
        }
    }
}

/// Every account one `cswap list --json` run reported, in slot order.
///
/// Empty when cswap is missing, turned off, failed, or lists nothing. That is
/// the single-account view, never an error: the quota path reports why a
/// reading failed, and this one only ever adds accounts.
public struct CswapAccountsReading: Sendable, Equatable {
    public let entries: [CswapAccountEntry]

    public init(entries: [CswapAccountEntry] = []) {
        self.entries = entries
    }

    public static let unavailable = CswapAccountsReading()

    /// The login Claude Code uses, when cswap manages it.
    public var defaultEntry: CswapAccountEntry? {
        entries.first { $0.isDefault }
    }
}

/// Turns the rows of `cswap list --json` into ``CswapAccountEntry`` values.
///
/// The row fields read here: `number`, `alias`, `email`, `organizationName`,
/// `organizationUuid`, `active`, `managed`, `disabled`, `usageStatus`,
/// `usage` (with `fiveHour`, `sevenDay`, `scoped` and `spend`),
/// `usageFetchedAt` and `lastGoodFetchedAt`. Unknown fields are ignored.
enum CswapAccountParser {
    /// A "no reading" account keeps its full block for this long after its
    /// last good reading, then shrinks to one dimmed line. A reading exactly
    /// this old is already a dimmed line.
    static let noReadingHorizon: TimeInterval = 24 * 60 * 60

    /// Parses every row, skipping the malformed ones, sorted by slot number.
    ///
    /// A row is malformed when it is not an object, names itself by none of
    /// `alias`, `email` and `organizationName`, or is one cswap does not
    /// manage (`managed: false`). One bad row never hides the others.
    static func entries(
        from rows: [Any], asOf now: Date, stalenessThreshold: TimeInterval
    ) -> [CswapAccountEntry] {
        let parsed = rows.enumerated().compactMap { index, row -> CswapAccountEntry? in
            guard let dict = QuotaJSON.object(row) else { return nil }
            return entry(from: dict, index: index, asOf: now, stalenessThreshold: stalenessThreshold)
        }
        // Stable: rows without a number keep their listed order, after the
        // numbered ones.
        return parsed.enumerated().sorted { lhs, rhs in
            switch (lhs.element.number, rhs.element.number) {
            case let (a?, b?): a != b ? a < b : lhs.offset < rhs.offset
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    static func entry(
        from row: [String: Any], index: Int, asOf now: Date, stalenessThreshold: TimeInterval
    ) -> CswapAccountEntry? {
        if QuotaJSON.bool(row["managed"]) == false { return nil }
        let alias = nonBlank(row["alias"])
        let email = nonBlank(row["email"])
        let organizationName = nonBlank(row["organizationName"])
        let organizationUuid = nonBlank(row["organizationUuid"])
        guard let name = alias ?? email ?? organizationName else { return nil }

        let number = QuotaJSON.double(row["number"]).flatMap { value -> Int? in
            value == value.rounded() && abs(value) < 1_000_000 ? Int(value) : nil
        }
        let key = email ?? organizationUuid ?? alias ?? name
        let account = QuotaAccount(
            uuid: CswapQuotaProvider.syntheticUuidPrefix + key,
            email: email,
            organizationName: organizationName,
            organizationUuid: organizationUuid
        )
        return CswapAccountEntry(
            id: "\(index)-\(key)",
            number: number,
            name: name,
            isDefault: QuotaJSON.bool(row["active"]) == true,
            isDisabled: QuotaJSON.bool(row["disabled"]) == true,
            state: state(of: row, account: account, asOf: now, stalenessThreshold: stalenessThreshold)
        )
    }

    private static func state(
        of row: [String: Any], account: QuotaAccount, asOf now: Date, stalenessThreshold: TimeInterval
    ) -> CswapAccountEntry.State {
        // These two statuses decide the line on their own, whatever else the
        // row carries and however recent it is.
        switch row["usageStatus"] as? String {
        case "relogin_required": return .dimmed(.reloginRequired)
        case "api_key": return .dimmed(.apiKey)
        default: break
        }

        let fetchedAt = QuotaJSON.date(row["usageFetchedAt"])
        if let usage = QuotaJSON.object(row["usage"]), let fetchedAt {
            let snapshot = QuotaSnapshot(
                fiveHour: liveWindow(usage["fiveHour"], asOf: now),
                sevenDay: liveWindow(usage["sevenDay"], asOf: now),
                confidence: .cswap,
                capturedAt: fetchedAt,
                scopedWeekly: CswapQuotaProvider.scopedLimits(usage["scoped"]),
                usageCredits: spendCredits(usage["spend"]),
                account: account
            )
            let hasWindow = snapshot.fiveHour != nil || snapshot.sevenDay != nil
            if hasWindow, !snapshot.isStale(asOf: now, threshold: stalenessThreshold) {
                return .reading(snapshot)
            }
        }

        // No usable reading. `lastGoodFetchedAt` says how long ago there was
        // one; a row that has none of its own falls back to the fetch time of
        // the unusable reading it does carry.
        let lastGood = QuotaJSON.date(row["lastGoodFetchedAt"])
            ?? (QuotaJSON.object(row["usage"]) != nil ? fetchedAt : nil)
        if let lastGood, now.timeIntervalSince(lastGood) < noReadingHorizon {
            return .noReading(lastReadingAt: lastGood)
        }
        return .dimmed(.noRecentReading(lastReadingAt: lastGood))
    }

    private static func liveWindow(_ value: Any?, asOf now: Date) -> QuotaWindow? {
        CswapQuotaProvider.window(value).flatMap { $0.isLive(asOf: now) ? $0 : nil }
    }

    /// `usage.spend`: `used` and `limit` in major currency units, with the
    /// currency named by `currency`. Absent, disabled, or any missing piece is
    /// `nil`, the same "no row" the other credits parsers give.
    ///
    /// Converted to minor units with the currency's own number of fraction
    /// digits, so ``DisplayFormat/money(_:locale:)`` formats it like the
    /// default account's credits.
    static func spendCredits(_ value: Any?) -> UsageCredits? {
        guard let spend = QuotaJSON.object(value),
            QuotaJSON.bool(spend["enabled"]) != false,
            let used = QuotaJSON.double(spend["used"]), used >= 0,
            let limit = QuotaJSON.double(spend["limit"]), limit > 0,
            let currency = nonBlank(spend["currency"])?.uppercased()
        else { return nil }
        let exponent = fractionDigits(ofCurrency: currency)
        let factor = pow(10, Double(exponent))
        let percent = QuotaJSON.double(spend["percent"]) ?? used / limit * 100
        // `Int(Double)` traps outside `Int`'s range, and the JSON only rules out
        // NaN and infinity. An amount that large is malformed, so the row goes.
        let maxMinor = Double(Int.max / 2)
        let usedMinor = (used * factor).rounded()
        let limitMinor = (limit * factor).rounded()
        guard usedMinor < maxMinor, limitMinor < maxMinor else { return nil }
        return UsageCredits(
            used: MoneyAmount(amountMinor: Int(usedMinor), currency: currency, exponent: exponent),
            limit: MoneyAmount(amountMinor: Int(limitMinor), currency: currency, exponent: exponent),
            percentUsed: percent,
            severity: nonBlank(spend["severity"]),
            limitReached: used >= limit
        )
    }

    /// How many digits of `currency` are fractional (2 for EUR, 0 for JPY).
    static func fractionDigits(ofCurrency currency: String) -> Int {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = currency
        formatter.locale = Locale(identifier: "en_US")
        return formatter.maximumFractionDigits
    }

    private static func nonBlank(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
