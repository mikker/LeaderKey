import Combine
import Defaults
import XCTest

@testable import Leader_Key

class TestAlertManager: AlertHandler {
  var shownAlerts: [(style: NSAlert.Style, message: String)] = []

  func showAlert(style: NSAlert.Style, message: String) {
    shownAlerts.append((style: style, message: message))
  }

  func showAlert(
    style: NSAlert.Style, message: String, informativeText: String, buttons: [String]
  ) -> NSApplication.ModalResponse {
    shownAlerts.append((style: style, message: message))
    return .alertFirstButtonReturn
  }

  func reset() {
    shownAlerts = []
  }
}

final class UserConfigTests: XCTestCase {
  var tempBaseDir: String!
  var testAlertManager: TestAlertManager!
  var subject: UserConfig!
  var originalSuite: UserDefaults!
  var cancellables: Set<AnyCancellable>!

  override func setUp() {
    super.setUp()
    cancellables = Set<AnyCancellable>()

    // Create a temporary UserDefaults suite for testing
    originalSuite = defaultsSuite
    defaultsSuite = UserDefaults(suiteName: UUID().uuidString)!

    // Create a unique temporary directory for each test
    tempBaseDir = NSTemporaryDirectory().appending("/LeaderKeyTests-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(atPath: tempBaseDir, withIntermediateDirectories: true)

    testAlertManager = TestAlertManager()
    subject = UserConfig(alertHandler: testAlertManager)

    // Set the config directory to our temp directory by default
    Defaults[.configDir] = tempBaseDir
  }

  override func tearDown() {
    try? FileManager.default.removeItem(atPath: tempBaseDir)
    testAlertManager.reset()

    // Restore original UserDefaults suite
    defaultsSuite = originalSuite

    subject = nil
    cancellables = nil
    super.tearDown()
  }

  func testInitializesWithDefaults() throws {
    subject.ensureAndLoad()
    waitForConfigLoad()

    XCTAssertNotEqual(subject.root, emptyRoot)
    XCTAssertTrue(subject.exists)
    XCTAssertEqual(testAlertManager.shownAlerts.count, 0)
  }

  func testCreatesDefaultConfigDirIfNotExists() throws {
    let defaultDir = UserConfig.defaultDirectory()
    // Remove both directory and config file
    try? FileManager.default.removeItem(atPath: defaultDir)
    try? FileManager.default.removeItem(
      atPath: (defaultDir as NSString).appendingPathComponent("config.json"))
    Defaults[.configDir] = defaultDir

    subject.ensureAndLoad()
    waitForConfigLoad()

    XCTAssertTrue(FileManager.default.fileExists(atPath: defaultDir))
    XCTAssertTrue(subject.exists)
    XCTAssertEqual(testAlertManager.shownAlerts.count, 0)
    XCTAssertNotEqual(subject.root, emptyRoot)  // Verify the config was parsed successfully
  }

  func testResetsToDefaultDirWhenCustomDirDoesNotExist() throws {
    let nonExistentDir = tempBaseDir.appending("/DoesNotExist")
    Defaults[.configDir] = nonExistentDir

    subject.ensureAndLoad()
    waitForConfigLoad()

    XCTAssertEqual(Defaults[.configDir], UserConfig.defaultDirectory())
    XCTAssertEqual(testAlertManager.shownAlerts.count, 1)
    XCTAssertEqual(testAlertManager.shownAlerts[0].style, .warning)
    XCTAssertTrue(
      testAlertManager.shownAlerts[0].message.contains("Config directory does not exist"))
    XCTAssertTrue(subject.exists)
  }

  func testShowsAlertWhenConfigFileFailsToParse() throws {
    // First ensure we're in the default directory since custom dirs are no longer supported
    Defaults[.configDir] = UserConfig.defaultDirectory()

    let invalidJSON = "{ invalid json }"
    try invalidJSON.write(to: subject.url, atomically: true, encoding: .utf8)

    subject.ensureAndLoad()
    waitForConfigLoad()

    XCTAssertEqual(subject.root, emptyRoot)
    XCTAssertGreaterThan(testAlertManager.shownAlerts.count, 0)
    // Verify that at least one warning alert was shown (JSON parsing errors are non-critical)
    XCTAssertTrue(
      testAlertManager.shownAlerts.contains { alert in
        alert.style == .warning
      })
  }

  func testValidationIssuesDoNotTriggerAlerts() throws {
    let json = """
      {
        "actions": [
          { "key": "a", "type": "application", "value": "/Applications/Safari.app" },
          { "key": "a", "type": "url", "value": "https://example.com" }
        ]
      }
      """

    try json.write(to: subject.url, atomically: true, encoding: .utf8)

    subject.ensureAndLoad()
    waitForConfigLoad()

    XCTAssertFalse(subject.validationErrors.isEmpty)
    XCTAssertEqual(testAlertManager.shownAlerts.count, 0)

    testAlertManager.reset()
    subject.saveConfig()

    XCTAssertFalse(subject.validationErrors.isEmpty)
    XCTAssertEqual(testAlertManager.shownAlerts.count, 0)
  }

  func testIsLoadingTransitionsFalseAfterRootIsPopulated() throws {
    let json = """
      {
        "actions": [
          { "key": "a", "type": "application", "value": "/Applications/Safari.app" }
        ]
      }
      """
    try json.write(to: subject.url, atomically: true, encoding: .utf8)

    subject.ensureAndLoad()
    XCTAssertTrue(subject.isLoading)

    let expectation = expectation(description: "isLoading transitions to false")
    var keysWhenReady: [String?] = []
    subject.$isLoading
      .first { !$0 }
      .sink { [weak self] _ in
        keysWhenReady = self?.subject.root.actions.map { $0.item.key } ?? []
        expectation.fulfill()
      }
      .store(in: &cancellables)

    wait(for: [expectation], timeout: 2.0)
    XCTAssertEqual(keysWhenReady, ["a"])
  }

  func testIsLoadingResetsToFalseOnParseError() throws {
    let invalidJSON = "{ invalid json }"
    try invalidJSON.write(to: subject.url, atomically: true, encoding: .utf8)

    subject.ensureAndLoad()
    XCTAssertTrue(subject.isLoading)

    let expectation = expectation(description: "isLoading resets to false on parse error")
    subject.$isLoading
      .first { !$0 }
      .sink { _ in
        expectation.fulfill()
      }
      .store(in: &cancellables)

    wait(for: [expectation], timeout: 2.0)
    XCTAssertEqual(subject.root, emptyRoot)
    XCTAssertTrue(testAlertManager.shownAlerts.contains { $0.style == .warning })
  }

  func testUserStateNotifiesObserversWhenConfigRootLoads() throws {
    let json = """
      {
        "actions": [
          { "key": "a", "type": "application", "value": "/Applications/Safari.app" }
        ]
      }
      """
    try json.write(to: subject.url, atomically: true, encoding: .utf8)

    let userState = UserState(userConfig: subject)
    let expectation = expectation(description: "UserState emits objectWillChange")
    var notifiedKeys: [String?] = []

    userState.objectWillChange
      .sink { [weak userState] in
        // objectWillChange fires in willSet; check root on the next main-queue turn.
        DispatchQueue.main.async {
          notifiedKeys = userState?.userConfig.root.actions.map { $0.item.key } ?? []
          expectation.fulfill()
        }
      }
      .store(in: &cancellables)

    subject.ensureAndLoad()
    wait(for: [expectation], timeout: 2.0)

    XCTAssertEqual(notifiedKeys, ["a"])
  }

  func testReloadFromFileEmitsDidReloadAfterRootUpdates() throws {
    let initialJSON = """
      {
        "actions": [
          { "key": "a", "type": "application", "value": "/Applications/Safari.app" }
        ]
      }
      """
    let updatedJSON = """
      {
        "actions": [
          { "key": "b", "type": "application", "value": "/Applications/Mail.app" }
        ]
      }
      """

    try initialJSON.write(to: subject.url, atomically: true, encoding: .utf8)
    subject.ensureAndLoad()
    waitForConfigLoad()
    XCTAssertEqual(subject.root.actions.map { $0.item.key }, ["a"])

    try updatedJSON.write(to: subject.url, atomically: true, encoding: .utf8)

    let expectation = expectation(description: "didReload fires after root updates")
    var keysAtDidReload: [String?] = []
    var isLoadingAtDidReload = true
    Events.sink { [weak self] event in
      guard event == .didReload, let self else { return }
      keysAtDidReload = self.subject.root.actions.map { $0.item.key }
      isLoadingAtDidReload = self.subject.isLoading
      expectation.fulfill()
    }.store(in: &cancellables)

    subject.reloadFromFile()
    wait(for: [expectation], timeout: 2.0)

    XCTAssertFalse(isLoadingAtDidReload)
    XCTAssertEqual(keysAtDidReload, ["b"])
  }

  private func waitForConfigLoad() {
    let expectation = expectation(description: "config load flush")
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
      expectation.fulfill()
    }
    self.wait(for: [expectation], timeout: 1.0)
  }
}
