import XCTest
@testable import ClaudeStatsCore

final class UpdateErrorPolicyTests: XCTestCase {
    private func sparkleError(_ code: Int, underlying: NSError? = nil, message: String = "boom") -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message]
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: "SUSparkleErrorDomain", code: code, userInfo: info)
    }

    // breaks-if: `classify` stops mapping SUNoUpdateError (1001) to `.noUpdate`,
    // so every check that finds nothing newer is logged as a failure.
    func testNoUpdateIsNotAFailure() {
        let error = sparkleError(1001, message: "You're up to date!")

        XCTAssertEqual(UpdateErrorPolicy.classify(error), .noUpdate)
        XCTAssertNil(UpdateErrorPolicy.logMessage(for: error))
    }

    // breaks-if: `classify` stops mapping SUInstallationCanceledError (4007)
    // or SUInstallationAuthorizeLaterError (4008) to `.cancelled`, so a user
    // declining the install prompt is logged as a failure.
    func testACancelledInstallIsNotAFailure() {
        for code in [4007, 4008] {
            let error = sparkleError(code)
            XCTAssertEqual(UpdateErrorPolicy.classify(error), .cancelled, "code \(code)")
            XCTAssertNil(UpdateErrorPolicy.logMessage(for: error), "code \(code)")
        }
    }

    // breaks-if: `classify` treats every error as benign, or `logMessage`
    // stops returning a line for a failure.
    func testARealErrorIsLogged() throws {
        let error = sparkleError(2001, message: "An error occurred while downloading the update.")

        XCTAssertEqual(UpdateErrorPolicy.classify(error), .failure)
        let message = try XCTUnwrap(UpdateErrorPolicy.logMessage(for: error))
        XCTAssertTrue(message.contains("SUSparkleErrorDomain 2001"), message)
        XCTAssertTrue(message.contains("An error occurred while downloading the update."), message)
    }

    // breaks-if: `classify` drops the domain check, so a 1001 or 4007 from
    // another domain (a POSIX or URL error) is swallowed as "no update".
    func testTheSameCodeInAnotherDomainIsAFailure() {
        for code in [1001, 4007, 4008] {
            let error = NSError(domain: NSURLErrorDomain, code: code)
            XCTAssertEqual(UpdateErrorPolicy.classify(error), .failure, "code \(code)")
            XCTAssertNotNil(UpdateErrorPolicy.logMessage(for: error), "code \(code)")
        }
    }

    // breaks-if: `logMessage` stops following NSUnderlyingErrorKey, so the
    // cause (here the offline error two levels down) never reaches the log.
    func testTheLogLineNamesEveryUnderlyingError() throws {
        let network = NSError(
            domain: NSURLErrorDomain, code: -1009,
            userInfo: [NSLocalizedDescriptionKey: "The Internet connection appears to be offline."])
        let download = sparkleError(2001, underlying: network, message: "download failed")
        let outer = sparkleError(2001, underlying: download, message: "retrieving update information failed")

        let message = try XCTUnwrap(UpdateErrorPolicy.logMessage(for: outer))

        let outerRange = try XCTUnwrap(message.range(of: "retrieving update information failed"))
        let middleRange = try XCTUnwrap(message.range(of: "download failed"))
        let innerRange = try XCTUnwrap(message.range(of: "The Internet connection appears to be offline."))
        XCTAssertLessThan(outerRange.lowerBound, middleRange.lowerBound)
        XCTAssertLessThan(middleRange.lowerBound, innerRange.lowerBound)
        XCTAssertTrue(message.contains("NSURLErrorDomain -1009"), message)
    }

    // breaks-if: `logMessage` follows the underlying chain past
    // `maximumChainDepth`, so a deep (or cyclic) chain is not truncated.
    func testAnUnderlyingChainIsCutOffAtTheDepthLimit() throws {
        var chain = sparkleError(2001, message: "link 0")
        for index in 1...(UpdateErrorPolicy.maximumChainDepth + 5) {
            chain = sparkleError(2001, underlying: chain, message: "link \(index)")
        }

        let message = try XCTUnwrap(UpdateErrorPolicy.logMessage(for: chain))

        XCTAssertEqual(
            message.components(separatedBy: " <- caused by ").count,
            UpdateErrorPolicy.maximumChainDepth
        )
    }

    // breaks-if: `logMessage` appends a separator or a phantom link when the
    // error has no NSUnderlyingErrorKey.
    func testAnErrorWithoutAnUnderlyingErrorIsOneLink() throws {
        let message = try XCTUnwrap(UpdateErrorPolicy.logMessage(for: sparkleError(2001)))

        XCTAssertFalse(message.contains("caused by"), message)
    }
}
