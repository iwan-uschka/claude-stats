import Foundation

/// How the app treats an error Sparkle reports at the end of an update check.
public enum UpdateErrorOutcome: Sendable, Equatable {
    /// The feed has nothing newer. The normal result of most checks.
    case noUpdate
    /// The user declined to authorise the install. Their choice, not a fault.
    case cancelled
    /// Anything else: logged.
    case failure
}

/// Which Sparkle errors count as failures, kept here so the rule is testable
/// without linking Sparkle. The domain and codes mirror `SUErrors.h` in the
/// Sparkle 2 headers.
public enum UpdateErrorPolicy {
    static let sparkleDomain = "SUSparkleErrorDomain"
    /// `SUNoUpdateError`.
    static let noUpdateCode = 1001
    /// `SUInstallationCanceledError`: the user canceled the authorisation prompt.
    static let installationCanceledCode = 4007
    /// `SUInstallationAuthorizeLaterError`: the user chose to authorise later.
    static let installationAuthorizeLaterCode = 4008

    /// Deepest underlying-error chain ``logMessage(for:)`` follows, so a
    /// self-referencing error cannot loop.
    static let maximumChainDepth = 8

    /// Only an error in Sparkle's own domain can be "no update" or
    /// "cancelled": the same number in another domain is a real failure.
    public static func classify(_ error: NSError) -> UpdateErrorOutcome {
        guard error.domain == sparkleDomain else { return .failure }
        switch error.code {
        case noUpdateCode: return .noUpdate
        case installationCanceledCode, installationAuthorizeLaterCode: return .cancelled
        default: return .failure
        }
    }

    /// The line to log for `error`, or `nil` when it is not a failure.
    /// The line names each error in the chain of underlying errors, outermost
    /// first, because Sparkle's top-level message ("An error occurred while
    /// downloading the update") hides the cause one level down.
    public static func logMessage(for error: NSError) -> String? {
        guard classify(error) == .failure else { return nil }
        var parts: [String] = []
        var current: NSError? = error
        while let link = current, parts.count < maximumChainDepth {
            parts.append("\(link.domain) \(link.code): \(link.localizedDescription)")
            current = link.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return "[ClaudeStats] update check failed: " + parts.joined(separator: " <- caused by ")
    }
}
