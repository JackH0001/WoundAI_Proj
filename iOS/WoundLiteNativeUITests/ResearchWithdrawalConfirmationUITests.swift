#if targetEnvironment(simulator)
import XCTest

/// Use an isolated, opted-out installation. Never tap the destructive action.
final class ResearchWithdrawalConfirmationUITests: XCTestCase {
    @MainActor func testTraditionalChinese() { research(false) }
    @MainActor func testEnglish() { research(true) }

    @MainActor private func research(_ en:Bool) {
        continueAfterFailure=false
        let a=XCUIApplication()
        a.launchArguments=["-AppleLanguages",en ? "(en)" : "(zh-Hant)","-AppleLocale",en ? "en_US" : "zh_Hant_TW"]
        a.launch()
        let local=a.buttons[en ? "Settings and data withdrawal":"設定與資料撤回"]
        let settings=local.waitForExistence(timeout:3) ? local : a.buttons[en ? "Settings":"設定"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout:6))
        settings.tap()
        let manage=a.buttons["lite.research.manage"].firstMatch
        for _ in 0..<5 where !manage.isHittable {a.swipeUp()}
        XCTAssertTrue(manage.isHittable)
        manage.tap()
        let toggle=a.switches["lite.research.toggle"].firstMatch
        XCTAssertEqual(toggle.value as? String,"0")
        let withdraw=a.buttons["lite.research.withdrawal.request"]
        XCTAssertTrue(withdraw.waitForExistence(timeout:4))
        XCTAssertTrue(withdraw.label.contains(en ? "Withdraw":"撤回研究並要求清除雲端媒體"),withdraw.label)
        for _ in 0..<5 where !withdraw.isHittable {a.swipeUp()}
        XCTAssertTrue(withdraw.isHittable)
        withdraw.tap()
        let confirm=a.buttons[en ? "Confirm withdrawal":"確認撤回"]
        XCTAssertTrue(confirm.waitForExistence(timeout:5))
        XCTAssertTrue(confirm.isHittable)
        let cancel=a.alerts.buttons[en ? "Cancel":"取消"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout:3))
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout:4))
        XCTAssertTrue(withdraw.isEnabled)
        XCTAssertEqual(toggle.value as? String,"0")
        a.terminate()
    }
}
#endif
