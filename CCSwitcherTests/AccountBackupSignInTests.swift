import XCTest
@testable import CCSwitcher

final class AccountBackupSignInTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func backup(refresh: String = "rt", endsAt: Double? = nil, accessExpiresAt: Double? = nil) -> AccountBackup {
        var fields = ["\"accessToken\":\"at\"", "\"refreshToken\":\"\(refresh)\""]
        if let endsAt { fields.append("\"refreshTokenExpiresAt\":\(endsAt * 1000)") }
        if let accessExpiresAt { fields.append("\"expiresAt\":\(accessExpiresAt * 1000)") }
        return AccountBackup(token: "{\"claudeAiOauth\":{\(fields.joined(separator: ","))}}", oauthAccount: [:])
    }

    func testPastRefreshExpiryEndsTheSignIn() {
        XCTAssertTrue(backup(endsAt: 999_999).isSignInEnded(now: now))
    }

    func testExpiredAccessTokenAloneDoesNot() {
        XCTAssertFalse(backup(endsAt: 2_000_000, accessExpiresAt: 10).isSignInEnded(now: now))
    }

    func testMissingExpiryDoesNot() {
        XCTAssertFalse(backup().isSignInEnded(now: now))
    }

    func testStaleExpiryOutlivedByTheAccessTokenIsIgnored() {
        XCTAssertFalse(backup(endsAt: 100, accessExpiresAt: 2_000_000).isSignInEnded(now: now))
    }

    func testUnsavedLiveSignInAbortsTheSwitch() {
        XCTAssertTrue(ClaudeService.mustAbortSwitch(sourceSaved: false, liveToken: backup().token))
        XCTAssertTrue(ClaudeService.mustAbortSwitch(sourceSaved: false, liveToken: nil))
    }

    func testSavedOrEmptyLiveSignInDoesNot() {
        XCTAssertFalse(ClaudeService.mustAbortSwitch(sourceSaved: true, liveToken: backup().token))
        let empty = "{\"claudeAiOauth\":{\"accessToken\":\"\",\"refreshToken\":\"\"}}"
        XCTAssertFalse(ClaudeService.mustAbortSwitch(sourceSaved: false, liveToken: empty))
    }

    func testOnlyTheRejectedRefreshTokenIsDead() {
        XCTAssertTrue(backup(refresh: "dead").isSignInEnded(rejectedRefreshToken: "dead", now: now))
        XCTAssertFalse(backup(refresh: "new").isSignInEnded(rejectedRefreshToken: "dead", now: now))
    }
}
