import Foundation

/// Reads the active account's live quota from `cswap status --json`, the
/// scripting interface of the third-party account switcher
/// [claude-swap](https://github.com/realiti4/claude-swap).
///
/// ## Why this exists
///
/// The two passive sources carry no account identity of their own: the
/// statusline payload names no account, and `cachedUsageUtilization` is only as
/// current as Claude Code's last fetch. Right after an account switch both can
/// show the previous login's numbers (see ``StatuslineCacheReader``'s mislabel
/// guard). `cswap` polls Anthropic's usage endpoint with *each account's own
/// token*, so its reading for the active account is that account's by
/// construction. When it is installed and answers, ``FreshestQuotaProvider``
/// serves it ahead of both passive sources, which stay as fallbacks.
///
/// ## What is read, and what is not
///
/// Only the documented `--json` output, `schemaVersion: 1`. Its contract is
/// additive, so unknown fields are ignored; any other `schemaVersion` is
/// refused rather than guessed at. `cswap`'s own cache files are internal and
/// never read, and the endpoint is never called directly: `cswap` serves from
/// its own 180-second cache, so a poll here doesn't spend the endpoint's rate
/// budget.
///
/// ```json
/// { "schemaVersion": 1,
///   "active": { "email": "…", "organizationName": "…", "organizationUuid": "…",
///     "managed": true, "usageStatus": "ok",
///     "usage": {
///       "fiveHour": { "pct": 23.0, "resetsAt": "2026-12-10T15:40:00.258392+00:00" },
///       "sevenDay": { "pct": 88.0, "resetsAt": "2026-12-11T23:00:00.258412+00:00" },
///       "scoped": [ { "pct": 0.0, "resetsAt": "2026-12-11T23:00:00+00:00", "name": "Fable" } ] },
///     "usageFetchedAt": "2026-12-10T12:38:28Z" } }
/// ```
///
/// Usage credits are not taken from here. ``FreshestQuotaProvider`` backfills
/// them from `cachedUsageUtilization` as it does for a hook reading.
///
/// ## Every failure is a fallback
///
/// Each of these throws, and ``FreshestQuotaProvider`` moves on to the passive
/// sources:
///
/// - turned off in Settings, or no executable found:
///   ``ClaudeStatsError/noQuotaSourceAvailable``, the lowest-ranked error, so a
///   machine without `cswap` reports exactly what it did before this source
///   existed;
/// - a launch failure, a timeout, a death by signal, a non-zero exit, output
///   that isn't a JSON object, an unsupported `schemaVersion`, a top-level
///   `error` object, or a missing or unparseable `usageFetchedAt`:
///   ``ClaudeStatsError/unexpectedQuotaResponse(_:)`` naming what happened;
/// - no `active` account, an account `cswap` doesn't manage, or `usage: null`
///   (`usageStatus` is then `token_expired`, `unavailable`, and so on, and
///   `cswap` also reports `unavailable` for a reading older than its own
///   5-minute trust limit): ``ClaudeStatsError/noQuotaSourceAvailable``, or
///   ``ClaudeStatsError/unexpectedQuotaResponse(_:)`` carrying the status when
///   it is one the user could act on;
/// - both windows absent or past their `resetsAt` (``QuotaWindow/isLive(asOf:)``,
///   the rule the other readers share): ``ClaudeStatsError/noQuotaSourceAvailable``;
/// - a `usageFetchedAt` older than ``stalenessThreshold``:
///   ``ClaudeStatsError/staleQuotaSource(snapshot:age:)``.
///
/// ## Account
///
/// `cswap` names the account by email and organisation, never by Anthropic's
/// account uuid, which ``QuotaAccount`` is keyed on. When the state file's
/// `oauthAccount` describes the same login (same email, or same organisation
/// uuid when either side lacks an email), the snapshot carries that account
/// as is, so the popover title and `AppModel`'s switch detection agree on one
/// identity. Otherwise the reading keeps `cswap`'s own description under a
/// synthetic uuid (``syntheticUuidPrefix`` plus the email, or the organisation
/// uuid). The reading is authoritative for whoever `cswap` says is active, and
/// the mislabel guard never sees it: that guard lives inside
/// ``StatuslineCacheReader`` and only filters statusline cache files.
public struct CswapQuotaProvider: QuotaProviding {
    /// Long enough for a `cswap` cache miss, which goes to the network
    /// (a cache hit takes about 0.25 s), short enough that a hung process
    /// cannot hold a poll for long. The wait never blocks the main actor.
    public static let defaultTimeout: TimeInterval = 8

    /// The arguments every run uses.
    static let arguments = ["status", "--json"]

    /// The only `schemaVersion` this parser understands.
    static let supportedSchemaVersion = 1

    /// Prefix of the uuid given to an account `cswap` names but the state
    /// file doesn't. Keeps it from ever equalling a real account uuid.
    static let syntheticUuidPrefix = "cswap:"

    /// `usageStatus` values that are worth a message when nothing else
    /// produces a reading, because the user can fix them in `cswap`. Every
    /// other null-usage status is an absence.
    static let actionableUsageStatuses: Set<String> = [
        "token_expired", "relogin_required", "keychain_unavailable", "foreign_credential",
    ]

    private let settings: @Sendable () -> CswapSettings
    private let runner: any CswapProcessRunning
    private let activeAccount: any ActiveAccountProviding
    private let locate: @Sendable (CswapSettings) -> URL?
    public let timeout: TimeInterval
    public let stalenessThreshold: TimeInterval
    private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - settings: read on every call, so a Settings change applies on the
    ///     next poll.
    ///   - activeAccount: the state-file reader whose account a matching
    ///     `cswap` reading takes on. ``FreshestQuotaProvider`` passes its own.
    ///   - locate: resolves the binary; tests replace it to avoid probing the
    ///     real file system.
    public init(
        settings: @escaping @Sendable () -> CswapSettings,
        runner: any CswapProcessRunning = ProcessCswapRunner(),
        activeAccount: any ActiveAccountProviding = UnknownAccountReader(),
        locate: @escaping @Sendable (CswapSettings) -> URL? = { $0.resolvedBinary() },
        timeout: TimeInterval = CswapQuotaProvider.defaultTimeout,
        stalenessThreshold: TimeInterval = QuotaSnapshot.defaultStalenessThreshold,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.settings = settings
        self.runner = runner
        self.activeAccount = activeAccount
        self.locate = locate
        self.timeout = timeout
        self.stalenessThreshold = stalenessThreshold
        self.now = now
    }

    public func currentSnapshot() async throws -> QuotaSnapshot {
        guard let binary = locate(settings()) else {
            throw ClaudeStatsError.noQuotaSourceAvailable
        }

        let output: CswapProcessOutput
        do {
            output = try await runner.run(executable: binary, arguments: Self.arguments, timeout: timeout)
        } catch CswapProcessError.timedOut(let limit) {
            throw ClaudeStatsError.unexpectedQuotaResponse(
                "cswap status --json didn't answer within \(DisplayFormat.duration(limit))")
        } catch CswapProcessError.launchFailed(let reason) {
            throw ClaudeStatsError.unexpectedQuotaResponse("couldn't launch cswap: \(reason)")
        } catch CswapProcessError.killedBySignal(let signal) {
            throw ClaudeStatsError.unexpectedQuotaResponse("cswap was killed by signal \(signal)")
        }

        let asOf = now()
        let snapshot = try Self.snapshot(
            from: output, asOf: asOf, stateAccount: activeAccount.readActiveAccount().account)
        guard !snapshot.isStale(asOf: asOf, threshold: stalenessThreshold) else {
            throw ClaudeStatsError.staleQuotaSource(snapshot: snapshot, age: snapshot.age(asOf: asOf))
        }
        return snapshot
    }

    /// Nothing to clear: the only cache is `cswap`'s own, and it isn't ours.
    public func clearCache() throws {}

    // MARK: - Parsing

    /// Turns one finished run into a snapshot, or throws the fallback error
    /// the type note lists. No staleness check here; ``currentSnapshot()``
    /// applies it.
    static func snapshot(
        from output: CswapProcessOutput, asOf now: Date, stateAccount: QuotaAccount?
    ) throws -> QuotaSnapshot {
        let root = (try? JSONSerialization.jsonObject(with: output.standardOutput)) as? [String: Any]

        // An error envelope is the most specific thing a failed run can say,
        // so it is checked before the exit status. `cswap` prints it on a
        // handled failure, typically with a non-zero exit.
        if let error = root.flatMap({ QuotaJSON.object($0["error"]) }) {
            let message = (error["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (error["type"] as? String) ?? "no message"
            throw ClaudeStatsError.unexpectedQuotaResponse("cswap reported an error: \(message)")
        }
        guard output.exitStatus == 0 else {
            throw ClaudeStatsError.unexpectedQuotaResponse(
                "cswap status --json exited with status \(output.exitStatus)")
        }
        guard let root else {
            throw ClaudeStatsError.unexpectedQuotaResponse("cswap status --json didn't return a JSON object")
        }
        let version = QuotaJSON.double(root["schemaVersion"])
        guard version == Double(supportedSchemaVersion) else {
            throw ClaudeStatsError.unexpectedQuotaResponse(
                "cswap status --json has unsupported schemaVersion \(version.map { String(format: "%g", $0) } ?? "(missing)")")
        }

        // `active: null` is "no Claude login at all", not a fault.
        guard let active = QuotaJSON.object(root["active"]) else {
            throw ClaudeStatsError.noQuotaSourceAvailable
        }
        // An unmanaged login has no stored token for `cswap` to poll with, so
        // it reports no usage. Checked on its own anyway: a `usage` object
        // beside `managed: false` would not be this account's.
        guard QuotaJSON.bool(active["managed"]) == true else {
            throw ClaudeStatsError.noQuotaSourceAvailable
        }
        guard let usage = QuotaJSON.object(active["usage"]) else {
            if let status = active["usageStatus"] as? String, actionableUsageStatuses.contains(status) {
                throw ClaudeStatsError.unexpectedQuotaResponse("cswap reports usage status \(status)")
            }
            throw ClaudeStatsError.noQuotaSourceAvailable
        }

        let fiveHour = window(usage["fiveHour"]).flatMap { $0.isLive(asOf: now) ? $0 : nil }
        let sevenDay = window(usage["sevenDay"]).flatMap { $0.isLive(asOf: now) ? $0 : nil }
        guard fiveHour != nil || sevenDay != nil else {
            throw ClaudeStatsError.noQuotaSourceAvailable
        }

        // The fetch time is the only honest age. `usageAgeSeconds` restates
        // it relative to a clock this app doesn't share, so it isn't used.
        guard let capturedAt = QuotaJSON.date(active["usageFetchedAt"]) else {
            throw ClaudeStatsError.unexpectedQuotaResponse("cswap status --json has no usageFetchedAt")
        }

        return QuotaSnapshot(
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            confidence: .cswap,
            capturedAt: capturedAt,
            scopedWeekly: scopedLimits(usage["scoped"]),
            account: account(active, stateAccount: stateAccount)
        )
    }

    /// `{ "pct": 23.0, "resetsAt": "…" }`, either key spelling the other
    /// readers accept as well. A window with no percentage is absent, not 0%.
    private static func window(_ value: Any?) -> QuotaWindow? {
        guard let dict = QuotaJSON.object(value),
            let percent = QuotaJSON.double(dict["pct"]) ?? QuotaJSON.percentKeys.lazy
                .compactMap({ QuotaJSON.double(dict[$0]) }).first
        else { return nil }
        let resetsAt = QuotaJSON.resetKeys.lazy.compactMap { QuotaJSON.date(dict[$0]) }.first
        return QuotaWindow(percentUsed: percent, resetsAt: resetsAt)
    }

    /// `usage.scoped[]`, one ``QuotaScopedLimit`` per named entry with a
    /// percentage, sorted and deduplicated the way
    /// ``QuotaJSON/scopedLimits(in:)`` does for `weekly_scoped`. The rows are
    /// not filtered for expiry, the same as that reader's.
    static func scopedLimits(_ value: Any?) -> [QuotaScopedLimit] {
        guard let entries = value as? [Any] else { return [] }
        let limits = entries.compactMap { entry -> QuotaScopedLimit? in
            guard let dict = QuotaJSON.object(entry),
                let name = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !name.isEmpty,
                let percent = QuotaJSON.double(dict["pct"])
            else { return nil }
            return QuotaScopedLimit(
                label: name,
                percentUsed: percent,
                resetsAt: QuotaJSON.resetKeys.lazy.compactMap { QuotaJSON.date(dict[$0]) }.first
            )
        }
        return QuotaJSON.sortedUniqueScopedLimits(limits)
    }

    /// See the type's "Account" note.
    static func account(_ active: [String: Any], stateAccount: QuotaAccount?) -> QuotaAccount? {
        let email = nonBlank(active["email"])
        let organizationName = nonBlank(active["organizationName"])
        let organizationUuid = nonBlank(active["organizationUuid"])

        if let stateAccount, matches(
            stateAccount, email: email, organizationUuid: organizationUuid
        ) {
            return stateAccount
        }
        guard let key = email ?? organizationUuid else { return nil }
        return QuotaAccount(
            uuid: syntheticUuidPrefix + key,
            email: email,
            organizationName: organizationName,
            organizationUuid: organizationUuid
        )
    }

    /// Email decides when both sides have one: two logins can share an
    /// organisation. The organisation uuid decides only when an email is
    /// missing on either side.
    private static func matches(
        _ account: QuotaAccount, email: String?, organizationUuid: String?
    ) -> Bool {
        if let email, let accountEmail = account.email {
            return email.caseInsensitiveCompare(accountEmail) == .orderedSame
        }
        if let organizationUuid, let accountOrganization = account.organizationUuid {
            return organizationUuid.caseInsensitiveCompare(accountOrganization) == .orderedSame
        }
        return false
    }

    private static func nonBlank(_ value: Any?) -> String? {
        guard let trimmed = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !trimmed.isEmpty
        else { return nil }
        return trimmed
    }
}
