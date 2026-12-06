import Foundation

#if !canImport(XCTest)
import Testing

open class XCTestCase {
    public required init() {}
}

public struct XCTUnwrapFailure: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

public func XCTFail(_ message: String = "Test failed", file: StaticString = #filePath, line: UInt = #line) {
    Issue.record(Comment(rawValue: message))
}

public func XCTAssertTrue(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let value = try expression()
        #expect(value, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertTrue threw error: \(error)"))
    }
}

public func XCTAssertFalse(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let value = try expression()
        #expect(!value, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertFalse threw error: \(error)"))
    }
}

public func XCTAssertNil<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let value = try expression()
        #expect(value == nil, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertNil threw error: \(error)"))
    }
}

public func XCTAssertNotNil<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let value = try expression()
        #expect(value != nil, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertNotNil threw error: \(error)"))
    }
}

public func XCTAssertEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let lhs = try expression1()
        let rhs = try expression2()
        #expect(lhs == rhs, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertEqual threw error: \(error)"))
    }
}

public func XCTAssertNotEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let lhs = try expression1()
        let rhs = try expression2()
        #expect(lhs != rhs, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertNotEqual threw error: \(error)"))
    }
}

public func XCTAssertLessThan<T: Comparable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        let lhs = try expression1()
        let rhs = try expression2()
        #expect(lhs < rhs, Comment(rawValue: message()))
    } catch {
        Issue.record(Comment(rawValue: "XCTAssertLessThan threw error: \(error)"))
    }
}

public func XCTUnwrap<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "Expected non-nil value",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> T {
    guard let value = try expression() else {
        let text = message()
        Issue.record(Comment(rawValue: text))
        throw XCTUnwrapFailure(message: text)
    }
    return value
}

public func XCTAssertThrowsError<T>(
    _ expression: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    _ errorHandler: (Error) -> Void = { _ in }
) {
    do {
        _ = try expression()
        let msg = message()
        Issue.record(Comment(rawValue: msg.isEmpty ? "Expected expression to throw an error" : msg))
    } catch {
        errorHandler(error)
    }
}

@Suite("Legacy v0.4.x Regression Bridge")
struct LegacyXCTestRegressionBridge {
    @Test func appConfigurationSuite() throws {
        let suite = AppConfigurationTests()
        try suite.testLoadsTildePathsAndLaunchAgentLabel()
        try suite.testRejectsRelativePaths()
        suite.testReportsMissingConfiguration()
        try suite.testSettingsRoundTripPreservesSparseOverridesAndVisibility()
        try suite.testDiscoversChatGptEmbeddedCodexRuntime()
        try suite.testLaunchAgentUsesUserPackageManagerPath()
        try suite.testLaunchAgentDetectsBrokenOldAppBundleHelperPath()
    }

    @Test @MainActor func appUpdaterSuite() throws {
        let suite = AppUpdaterTests()
        try suite.testCanStartSparkleValidatesAppBundleAndInfoPlistContract()
        suite.testMonotonicBuildNumberNeverRegressesOnDoubleDigitMinorOrPatch()
        try suite.testAppUpdaterFormatsVersionAndInvokesCheckAction()
        suite.testSidebarDestinationFlattenedGroupsAndLegacyMigration()
    }

    @Test func catalogCommandSuite() throws {
        let suite = CatalogCommandTests()
        try suite.testReadPreviewSaveAndStaleRevisionUseTheSameSourceAsGUI()
        try suite.testMutationRequiresDigestAndInvalidOptionsNeverWrite()
        try suite.testLocalReadDoesNotRequireRuntimeOrSchedulerConfiguration()
        try suite.testCompetingWritersCannotBothUseSameRevision()
    }

    @Test func catalogParserSuite() throws {
        let suite = CatalogParserTests()
        try suite.testParseModelsMarksCustomSlugsAndCapabilities()
        suite.testParseRecordsSupportsTimestampedAndLegacyLines()
    }

    @Test func catalogSyncServiceSuite() throws {
        let suite = CatalogSyncServiceTests()
        try suite.testSyncMergesCustomModelsAndBecomesNoChange()
        try suite.testOfficialCatalogPrefersAccountBackedRefreshAndFallsBackToBundled()
        try suite.testCodexConfigUpdatePreservesOtherTopLevelAndProfileValues()
        try suite.testOfficialFieldOverridesFollowFreshUpstreamAndCanBeRemoved()
    }

    @Test func contextManagementSuite() throws {
        let suite = ContextManagementSettingsTests()
        try suite.testTogglePreservesCommentsProfilesAndStringContents()
        try suite.testSupportsDottedAndInlineSettings()
        try suite.testAddsMissingSettingAndReadsBackWithBackup()
        try suite.testInsertsIntoExistingEmptySection()
        suite.testRejectsInvalidOrAmbiguousConfiguration()
    }

    @Test func customModelEditorSuite() throws {
        let suite = CustomModelEditorTests()
        try suite.testRemovingPreservesRemainingModelsOrderAndUnknownMetadata()
        try suite.testRemovingLastModelAllowsEmptySourceAndRejectsMissingOrOfficialModels()
        try suite.testAddingClonesTemplateAndOverridesEditableFields()
        try suite.testAddingRejectsDuplicateAndInvalidSlugs()
        try suite.testAddingCanCloneAnOfficialTemplateIntoAnEmptyCustomSource()
        try suite.testEditingReasoningPreservesOtherModelsAndUnknownMetadata()
        try suite.testEditingRejectsInvalidSettingsAndModelsOutsideCustomSource()
        suite.testRemovingDefaultSelectsRemainingEffortAndEmptySelectionIsInvalid()
    }

    @Test func selectedCodexHomeSuite() throws {
        let suite = SelectedCodexHomeTests()
        try suite.testSettingsSetupAndBothCommandFormsShareSelectedHome()
        try suite.testMissingSelectedCredentialsNeverUseDefaultAccount()
        try suite.testBuiltHelperIgnoresLaunchingShellHomeAndCredentials()
        try suite.testMissingSelectedHomeNeverUsesDefaultAccount()
        try suite.testNativeCredentialModesDoNotUseAnOldAuthFile()
        try suite.testRefreshFailureReportsBoundedFallbackAndCleansTemporaryCredentials()
        try suite.testMalformedSelectedConfigurationDoesNotTryAnotherCredentialSource()
    }
}
#endif
