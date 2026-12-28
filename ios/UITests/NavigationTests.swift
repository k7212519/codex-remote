import XCTest

@MainActor final class NavigationTests: XCTestCase {
    private func demo() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let start = app.buttons["体验演示工作区"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        start.tap()
        return app
    }
    func testReadAndSend() {
        let app = demo()
        let chat = app.staticTexts["优化离线阅读体验"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let field = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Conversation"
        shot.lifetime = .keepAlways
        add(shot)
        field.tap()
        field.typeText("check")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.staticTexts["演示操作已完成。连接 Mac 后可以在这里查看实际执行结果。"].waitForExistence(timeout: 5))
    }
    func testWorkLogPreservesConversation() {
        let app = demo()
        let chat = app.staticTexts["优化离线阅读体验"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let log = app.buttons["工作过程"].firstMatch
        XCTAssertTrue(log.waitForExistence(timeout: 6))
        log.tap()
        XCTAssertTrue(app.staticTexts["我会先检查文章缓存和图片加载。"].waitForExistence(timeout: 5))
        app.buttons["完成"].firstMatch.tap()
        let draft = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertTrue(draft.isHittable)
    }

    func testLongConversationScrolling() {
        let app = demo()
        let chat = app.staticTexts["优化离线阅读体验"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let field = app.descendants(matching: .any)["draft"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText(String(repeating: "line\n", count: 40) + "end")
        app.buttons["收起键盘"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.buttons["发送"].tap()
        let last = app.staticTexts["演示操作已完成。连接 Mac 后可以在这里查看实际执行结果。"].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 6))
        XCTAssertTrue(last.isHittable)
        app.swipeDown()
        let jump = app.buttons["回到最新"].firstMatch
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        jump.tap()
        XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
        XCTAssertTrue(last.isHittable)
    }

    func testAnswer() {
        let app = demo()
        let chat = app.staticTexts["确认同步策略"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let requests = app.buttons["等待处理"]
        XCTAssertTrue(requests.waitForExistence(timeout: 5))
        requests.tap()
        app.buttons["仅 Wi-Fi"].tap()
        app.buttons["提交回答"].tap()
        XCTAssertTrue(app.staticTexts["演示操作已完成。连接 Mac 后可以在这里查看实际执行结果。"].waitForExistence(timeout: 5))
    }
    func testNewChat() {
        let app = demo()
        let add = app.buttons["新建聊天"]
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        add.tap()
        let field = app.textFields["标题（可选）"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("demo")
        app.buttons["创建聊天"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["draft"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(app.navigationBars["demo"].waitForExistence(timeout: 5))
    }
    func testApprovalConfirmation() {
        let app = demo()
        let chat = app.staticTexts["准备发布说明"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let controls = app.buttons["等待处理"]
        XCTAssertTrue(controls.waitForExistence(timeout: 6))
        controls.tap()
        app.buttons["允许"].tap()
        let confirm = app.buttons["确认允许"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["演示操作已完成。连接 Mac 后可以在这里查看实际执行结果。"].waitForExistence(timeout: 5))
    }
}
