import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class SettingsRowLayoutTests: XCTestCase {
    private var storage: IsolatedTestStorage!
    private var previousLanguage: String?
    private let host = TestWindowHost()

    override func setUpWithError() throws {
        try super.setUpWithError()
        storage = try IsolatedTestStorage(prefix: "settings-row-layout")
        previousLanguage = AppLocalization.shared.preference
    }

    override func tearDownWithError() throws {
        host.hide()
        if let previousLanguage {
            AppLocalization.shared.preference = previousLanguage
        }
        try storage?.tearDown()
        storage = nil
        try super.tearDownWithError()
    }

    func testSettingsRowKeepsTitleIntactAndValueSingleLineWhenValueIsLong() throws {
        let longValues = [
            "workbuddy/deepseek-v4.1-flash",
            "enterprise-very-long-custom-model-name-that-exceeds-row-width-2026",
        ]

        for (localeCode, expectedTitle) in [("vi", "Mô hình"), ("en", "Models")] {
            AppLocalization.shared.preference = localeCode
            let locale = AppLocalization.locale

            for width in [CGFloat(295), CGFloat(321)] {
                let reference = UIHostingController(
                    rootView: SettingsRow(title: "Models", symbol: "sparkles", value: "On")
                        .environment(\.locale, locale)
                )
                let referenceHeight = reference.sizeThatFits(in: CGSize(width: width, height: 2_000)).height

                let referenceWindow = try host.show(
                    SettingsRow(title: "Models", symbol: "sparkles", value: "On")
                        .frame(width: width)
                        .environment(\.locale, locale)
                )
                TestWindowHost.settle { TestAccessibility.frame(label: expectedTitle, in: referenceWindow) != nil }
                let referenceTitleFrame = try XCTUnwrap(TestAccessibility.frame(label: expectedTitle, in: referenceWindow))
                let referenceValueFrame = try XCTUnwrap(TestAccessibility.frame(label: "On", in: referenceWindow))

                for longValue in longValues {
                    let row = UIHostingController(
                        rootView: SettingsRow(title: "Models", symbol: "sparkles", value: longValue)
                            .environment(\.locale, locale)
                    )
                    let rowHeight = row.sizeThatFits(in: CGSize(width: width, height: 2_000)).height
                    XCTAssertLessThanOrEqual(
                        rowHeight,
                        referenceHeight + 1,
                        "\(localeCode) width=\(width) value=\(longValue): row must stay single-line (got \(rowHeight), reference \(referenceHeight))"
                    )

                    let longWindow = try host.show(
                        SettingsRow(title: "Models", symbol: "sparkles", value: longValue)
                            .frame(width: width, alignment: .leading)
                            .environment(\.locale, locale)
                    )
                    TestWindowHost.settle { TestAccessibility.frame(label: expectedTitle, in: longWindow) != nil }
                    let titleFrame = try XCTUnwrap(TestAccessibility.frame(label: expectedTitle, in: longWindow))
                    let valueFrame = try XCTUnwrap(TestAccessibility.frame(label: longValue, in: longWindow))
                    let rowMaxX = (longWindow.bounds.width + width) / 2

                    XCTAssertGreaterThanOrEqual(
                        titleFrame.width,
                        referenceTitleFrame.width - 1,
                        "\(localeCode) width=\(width) value=\(longValue): title width collapsed (\(titleFrame.width) vs \(referenceTitleFrame.width))"
                    )
                    XCTAssertLessThanOrEqual(
                        titleFrame.height,
                        referenceTitleFrame.height + 1,
                        "\(localeCode) width=\(width) value=\(longValue): title wrapped vertically (\(titleFrame.height) vs \(referenceTitleFrame.height))"
                    )
                    XCTAssertLessThanOrEqual(
                        valueFrame.height,
                        referenceValueFrame.height + 1,
                        "\(localeCode) width=\(width) value=\(longValue): value wrapped vertically (\(valueFrame.height) vs \(referenceValueFrame.height))"
                    )
                    XCTAssertLessThanOrEqual(
                        abs(valueFrame.midY - titleFrame.midY),
                        4,
                        "\(localeCode) width=\(width) value=\(longValue): value dropped below title (title midY=\(titleFrame.midY), value midY=\(valueFrame.midY))"
                    )
                    XCTAssertLessThanOrEqual(
                        valueFrame.maxX,
                        rowMaxX + 1,
                        "\(localeCode) width=\(width) value=\(longValue): value overflowed row width (\(valueFrame.maxX) > \(rowMaxX))"
                    )
                }
            }
        }

        AppLocalization.shared.preference = "en"
        let locale = AppLocalization.locale

        let signingRow = UIHostingController(
            rootView: SettingsRow(title: "Signing & Updates", symbol: "signature", value: "Sign In Again", warns: true)
                .environment(\.locale, locale)
        )
        XCTAssertLessThan(signingRow.sizeThatFits(in: CGSize(width: 321, height: 2_000)).height, 60)

        let baselineAllowWindow = try host.show(
            SettingsRow(title: "Notifications", symbol: "bell.badge", value: "Allow", valueIsAction: true)
                .frame(width: 321)
                .environment(\.locale, locale)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Allow", in: baselineAllowWindow) != nil }
        let baselineAllowFrame = try XCTUnwrap(TestAccessibility.frame(label: "Allow", in: baselineAllowWindow))

        let captionedWindow = try host.show(
            SettingsRow(
                title: "Notifications",
                caption: "Approvals and finished tasks",
                symbol: "bell.badge",
                value: "Allow",
                valueIsAction: true
            )
            .frame(width: 321)
            .environment(\.locale, locale)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Allow", in: captionedWindow) != nil }
        let captionedAllowFrame = try XCTUnwrap(TestAccessibility.frame(label: "Allow", in: captionedWindow))
        XCTAssertGreaterThanOrEqual(captionedAllowFrame.width, baselineAllowFrame.width - 1)

        let baselineScreenHistoryWindow = try host.show(
            SettingsRow(
                title: "Screen History",
                caption: "Experimental Feature",
                symbol: "rectangle.stack",
                value: "Off"
            )
            .frame(width: 295)
            .environment(\.locale, locale)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Screen History", in: baselineScreenHistoryWindow) != nil }
        let baselineScreenHistoryTitle = try XCTUnwrap(TestAccessibility.frame(label: "Screen History", in: baselineScreenHistoryWindow))

        let longCaptionedValue = "workbuddy/deepseek-v4.1-flash-extra-long-status"
        let longCaptionedWindow = try host.show(
            SettingsRow(
                title: "Screen History",
                caption: "Experimental Feature",
                symbol: "rectangle.stack",
                value: longCaptionedValue
            )
            .frame(width: 295)
            .environment(\.locale, locale)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Screen History", in: longCaptionedWindow) != nil }
        let longCaptionedTitle = try XCTUnwrap(TestAccessibility.frame(label: "Screen History", in: longCaptionedWindow))
        let longCaptionedValueFrame = try XCTUnwrap(TestAccessibility.frame(label: longCaptionedValue, in: longCaptionedWindow))
        let captionedRowMaxX = (longCaptionedWindow.bounds.width + 295) / 2
        XCTAssertGreaterThanOrEqual(longCaptionedTitle.width, baselineScreenHistoryTitle.width - 1)
        XCTAssertLessThanOrEqual(longCaptionedTitle.height, baselineScreenHistoryTitle.height + 1)
        XCTAssertLessThanOrEqual(longCaptionedValueFrame.maxX, captionedRowMaxX + 1)

        let accessibilityValue = "enterprise-very-long-custom-model-name-that-exceeds-row-width-2026"
        let accessibilityWindow = try host.show(
            SettingsRow(title: "Models", symbol: "sparkles", value: accessibilityValue)
                .frame(width: 295)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility2)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: accessibilityValue, in: accessibilityWindow) != nil }
        let accessibilityValueFrame = try XCTUnwrap(TestAccessibility.frame(label: accessibilityValue, in: accessibilityWindow))
        let accessibilityRowMaxX = (accessibilityWindow.bounds.width + 295) / 2
        XCTAssertLessThanOrEqual(
            accessibilityValueFrame.maxX,
            accessibilityRowMaxX + 1,
            "Accessibility-size stacked value must stay inside row width (\(accessibilityValueFrame.maxX) > \(accessibilityRowMaxX))"
        )
    }

    func testSettingsModelsRowShowsRawLongModelNameOnSingleLine() throws {
        let store = storage.storage
        let rawModel = "workbuddy/deepseek-v4.1-flash"
        let overflowModel = "enterprise-very-long-custom-model-name-that-exceeds-row-width-2026"
        let workbuddy = CustomProviders.upsert(
            CustomProvider(
                name: "WorkBuddy",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:8767/v1")],
                model: rawModel,
                added: [overflowModel]
            ),
            storage: store
        )
        let choiceID = CustomProviders.choiceID(workbuddy.id, rawModel)
        ModelKeys.choose(.custom, model: choiceID, in: store)
        XCTAssertEqual(ModelKeys.selectedModelName(in: store), rawModel)

        AppLocalization.shared.preference = "vi"
        let app = TestAppFactory.makeApp(storage: store)
        let chat = ChatModel(app: app)
        defer { app.stopSession() }

        let window = try host.show(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath()))
                .environment(app)
                .environment(chat)
                .environment(\.locale, AppLocalization.locale)
        )
        TestWindowHost.settle {
            TestAccessibility.element(identifier: "details.accountsAndModels", in: window) != nil
                && TestAccessibility.element(identifier: "details.hands", in: window) != nil
        }

        let setupRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.hands", in: window))
        let modelRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.accountsAndModels", in: window))
        let rowTexts = TestAccessibility.visibleTexts(in: modelRow)
        XCTAssertTrue(rowTexts.contains { $0.contains("Mô hình") }, "Expected Settings Models title, got: \(rowTexts)")
        XCTAssertTrue(rowTexts.contains { $0.contains("v4.1-flash") }, "Expected short model name without provider prefix, got: \(rowTexts)")
        XCTAssertFalse(rowTexts.contains { $0.contains("workbuddy/") }, "Provider prefix must not appear on Settings Models row, got: \(rowTexts)")
        XCTAssertLessThanOrEqual(
            modelRow.accessibilityFrame.height,
            setupRow.accessibilityFrame.height + 2,
            "Settings Models row height must match single-line sibling row (\(modelRow.accessibilityFrame.height) vs \(setupRow.accessibilityFrame.height))"
        )

        let overflowChoiceID = CustomProviders.choiceID(workbuddy.id, overflowModel)
        ModelKeys.choose(.custom, model: overflowChoiceID, in: store)
        TestWindowHost.settle {
            guard let row = TestAccessibility.element(identifier: "details.accountsAndModels", in: window) else { return false }
            return TestAccessibility.visibleTexts(in: row).contains { $0.contains(overflowModel) }
        }
        let overflowRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.accountsAndModels", in: window))
        XCTAssertLessThanOrEqual(
            overflowRow.accessibilityFrame.height,
            setupRow.accessibilityFrame.height + 2,
            "Settings Models row with overflowing value must stay single-line (\(overflowRow.accessibilityFrame.height) vs \(setupRow.accessibilityFrame.height))"
        )
    }

    func testMaximumAccessibilityDynamicTypeWrapsActionAndWarningValuesWhileKeepingModelsSingleLine() throws {
        AppLocalization.shared.preference = "en"
        let locale = AppLocalization.locale
        let rowWidth: CGFloat = 295

        let shortActionWindow = try host.show(
            SettingsRow(title: "Setup", symbol: "checklist", value: "On", valueIsAction: true)
                .frame(width: rowWidth)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "On", in: shortActionWindow) != nil }
        let singleLineActionFrame = try XCTUnwrap(TestAccessibility.frame(label: "On", in: shortActionWindow))

        let finishSetupWindow = try host.show(
            SettingsRow(title: "Setup", symbol: "checklist", value: "Finish Setup", valueIsAction: true)
                .frame(width: rowWidth)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Finish Setup", in: finishSetupWindow) != nil }
        let finishSetupFrame = try XCTUnwrap(TestAccessibility.frame(label: "Finish Setup", in: finishSetupWindow))
        let finishSetupRowMaxX = (finishSetupWindow.bounds.width + rowWidth) / 2
        XCTAssertLessThanOrEqual(
            finishSetupFrame.maxX,
            finishSetupRowMaxX + 1,
            "Finish Setup must stay within row bounds at maximum Dynamic Type (\(finishSetupFrame.maxX) > \(finishSetupRowMaxX))"
        )
        XCTAssertGreaterThanOrEqual(
            finishSetupFrame.height,
            singleLineActionFrame.height * 1.5,
            "Finish Setup must wrap onto multiple lines instead of truncating at maximum Dynamic Type (\(finishSetupFrame.height) vs single-line \(singleLineActionFrame.height))"
        )

        let shortWarningWindow = try host.show(
            SettingsRow(title: "Signing & Updates", symbol: "signature", value: "On", warns: true)
                .frame(width: rowWidth)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "On", in: shortWarningWindow) != nil }
        let singleLineWarningFrame = try XCTUnwrap(TestAccessibility.frame(label: "On", in: shortWarningWindow))

        let warningWindow = try host.show(
            SettingsRow(title: "Signing & Updates", symbol: "signature", value: "Sign In Again", warns: true)
                .frame(width: rowWidth)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: "Sign In Again", in: warningWindow) != nil }
        let warningFrame = try XCTUnwrap(TestAccessibility.frame(label: "Sign In Again", in: warningWindow))
        let warningRowMaxX = (warningWindow.bounds.width + rowWidth) / 2
        XCTAssertLessThanOrEqual(
            warningFrame.maxX,
            warningRowMaxX + 1,
            "Warning value must stay within row bounds at maximum Dynamic Type (\(warningFrame.maxX) > \(warningRowMaxX))"
        )
        XCTAssertGreaterThanOrEqual(
            warningFrame.height,
            singleLineWarningFrame.height * 1.5,
            "Warning value must wrap instead of truncating at maximum Dynamic Type (\(warningFrame.height) vs single-line \(singleLineWarningFrame.height))"
        )

        let rawModel = "workbuddy/deepseek-v4.1-flash"
        let modelsWindow = try host.show(
            SettingsRow(title: "Models", symbol: "sparkles", value: rawModel)
                .frame(width: rowWidth)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle { TestAccessibility.frame(label: rawModel, in: modelsWindow) != nil }
        let modelsValueFrame = try XCTUnwrap(TestAccessibility.frame(label: rawModel, in: modelsWindow))
        let modelsRowMaxX = (modelsWindow.bounds.width + rowWidth) / 2
        XCTAssertLessThanOrEqual(
            modelsValueFrame.maxX,
            modelsRowMaxX + 1,
            "Models value must stay within row bounds at maximum Dynamic Type (\(modelsValueFrame.maxX) > \(modelsRowMaxX))"
        )
        XCTAssertLessThanOrEqual(
            modelsValueFrame.height,
            singleLineActionFrame.height + 1,
            "Models value must remain single-line at maximum Dynamic Type (\(modelsValueFrame.height) vs single-line \(singleLineActionFrame.height))"
        )

        let store = storage.storage
        let longUnprefixedModel = "enterprise-very-long-custom-model-name-that-exceeds-row-width-2026"
        let workbuddy = CustomProviders.upsert(
            CustomProvider(
                name: "WorkBuddy",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:8767/v1")],
                model: longUnprefixedModel
            ),
            storage: store
        )
        ModelKeys.choose(.custom, model: CustomProviders.choiceID(workbuddy.id, longUnprefixedModel), in: store)

        let app = TestAppFactory.makeApp(storage: store)
        let chat = ChatModel(app: app)
        defer { app.stopSession() }

        let detailsWindow = try host.show(
            PokiDetailsView(openSetup: {}, path: .constant(NavigationPath()))
                .environment(app)
                .environment(chat)
                .environment(\.locale, locale)
                .environment(\.dynamicTypeSize, .accessibility5)
        )
        TestWindowHost.settle {
            TestAccessibility.element(identifier: "details.hands", in: detailsWindow) != nil
                && TestAccessibility.element(identifier: "details.accountsAndModels", in: detailsWindow) != nil
        }

        let liveSetupRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.hands", in: detailsWindow))
        let liveModelsRow = try XCTUnwrap(TestAccessibility.element(identifier: "details.accountsAndModels", in: detailsWindow))
        let setupTexts = TestAccessibility.visibleTexts(in: liveSetupRow)
        let modelTexts = TestAccessibility.visibleTexts(in: liveModelsRow)
        XCTAssertTrue(setupTexts.contains { $0.contains("Setup") }, "Expected Setup title, got: \(setupTexts)")
        XCTAssertTrue(setupTexts.contains { $0.contains("Finish Setup") }, "Expected Finish Setup action, got: \(setupTexts)")
        XCTAssertTrue(modelTexts.contains { $0.contains("Models") }, "Expected Models title, got: \(modelTexts)")
        XCTAssertTrue(modelTexts.contains { $0.contains(longUnprefixedModel) }, "Expected long model name, got: \(modelTexts)")
        XCTAssertGreaterThanOrEqual(
            liveSetupRow.accessibilityFrame.height,
            liveModelsRow.accessibilityFrame.height + 20,
            "Setup row must grow to wrap Finish Setup while Models stays one-line at maximum Dynamic Type (setup=\(liveSetupRow.accessibilityFrame.height), models=\(liveModelsRow.accessibilityFrame.height))"
        )
    }
}
