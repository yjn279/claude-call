import XCTest

/// シミュレーターの Watch アプリを、本番の中継とテスト用のセッションにつないで確かめる。
/// 環境変数（xcodebuild へ `TEST_RUNNER_` を付けて渡す）:
///   CC_E2E_PROJECT   テスト用セッションのプロジェクト名
///   CC_E2E_RELAY_LOG 中継のログのパス
final class UITests: XCTestCase {
    private var project = ""
    private var relayLog = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        project = try XCTUnwrap(env["CC_E2E_PROJECT"], "CC_E2E_PROJECT が未設定です")
        relayLog = try XCTUnwrap(env["CC_E2E_RELAY_LOG"], "CC_E2E_RELAY_LOG が未設定です")
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        return app
    }

    private func sessionButton(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", project)).firstMatch
    }

    private func relayLogText() throws -> String {
        try String(contentsOfFile: relayLog, encoding: .utf8)
    }

    func test起動() {
        let app = launch()
        XCTAssertTrue(app.buttons["更新"].waitForExistence(timeout: 20), app.debugDescription)
    }

    func test登録済みの表示() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["着信: 登録済み"].waitForExistence(timeout: 30), app.debugDescription)
    }

    func testテスト用セッションが一覧に出る() {
        let app = launch()
        XCTAssertTrue(sessionButton(app).waitForExistence(timeout: 30), app.debugDescription)
    }

    func test発信で通話画面になり中継に通話開始が出る() throws {
        let app = launch()
        let session = sessionButton(app)
        XCTAssertTrue(session.waitForExistence(timeout: 30), app.debugDescription)
        let before = try relayLogText().count
        session.tap()
        XCTAssertTrue(app.buttons["終了"].waitForExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.staticTexts[project].exists, app.debugDescription)
        try waitForRelayLog("通話開始: \(project)", after: before)
        // シミュレーターには音声が無く、中継は 1 度も音声を受けない。それでも切れば通話が終わる。
        app.buttons["終了"].tap()
        XCTAssertTrue(app.buttons["更新"].waitForExistence(timeout: 20), app.debugDescription)
        try waitForRelayLog("通話終了: \(project)", after: before)
    }

    private func waitForRelayLog(_ text: String, after offset: Int, timeout: TimeInterval = 20) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try relayLogText().dropFirst(offset).contains(text) { return }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("中継のログに「\(text)」が出ません")
    }
}
