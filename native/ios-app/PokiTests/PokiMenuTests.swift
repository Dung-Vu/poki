import PokiCore
import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class PokiMenuTests: XCTestCase {
    private let host = TestWindowHost()
    private var hostLocalization: HostLocalizationSnapshot!
    private var storage: IsolatedTestStorage!

    override func setUp() async throws {
        hostLocalization = HostLocalizationSnapshot.capture()
        storage = try IsolatedTestStorage(prefix: "poki-menu")
        AppLocalization.shared.preference = "en"
    }

    override func tearDown() async throws {
        host.hide()
        hostLocalization.restore()
        hostLocalization.assertUnchanged()
        if let storage {
            self.storage = nil
            try storage.tearDown()
        }
    }

    func testMountingClosedMenusDoesNotProbeTheAccountStore() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        ModelKeys.setSelectedProvider(.chatgpt, in: storage.storage)
        let directory = storage.codexHome
        for index in 0..<3 {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            let identifier = "closed-menu-\(index)"
            let window = try host.show(
                PokiMenu(openModel: {}, accessibilityIdentifier: identifier) { Text("Poki") }
                    .environment(app),
                accessibilityEnabled: false
            )
            TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: identifier)?.menu != nil }
            XCTAssertNotNil(TestMenuInspector.menuButton(in: window, identifier: identifier)?.menu)
            // Looking up this account recreates its home before querying the keychain.
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path),
                           "Mounting closed menu \(index) probed the account store")
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    func testReopeningMenuReusesAvailabilityUntilTheKeyChanges() throws {
        ModelKeys.setSelectedProvider(.anthropic, in: storage.storage)
        let app = TestAppFactory.makeApp(storage: storage.storage)
        let identifier = "account-menu"
        let window = try host.show(
            PokiMenu(openModel: {}, accessibilityIdentifier: identifier) { Text("Poki") }.environment(app),
            accessibilityEnabled: false
        )
        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: identifier) != nil }
        let button = try XCTUnwrap(TestMenuInspector.menuButton(in: window, identifier: identifier))
        func modelItem() throws -> String? {
            TestMenuInspector.flatten(try TestMenuInspector.openedMenu(on: button)).compactMap(\.accessibilityIdentifier)
                .first { $0 == "status.model" || $0 == "status.addModel" }
        }
        XCTAssertEqual(try modelItem(), "status.addModel")
        try ModelKeys.save("test-only", for: .anthropic, storage: storage.storage)
        XCTAssertEqual(try modelItem(), "status.model")
        if FileManager.default.fileExists(atPath: storage.codexHome.path) {
            try FileManager.default.removeItem(at: storage.codexHome)
        }
        XCTAssertEqual(try modelItem(), "status.model")
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.codexHome.path))
        ModelKeys.remove(.anthropic, storage: storage.storage)
        XCTAssertEqual(try modelItem(), "status.addModel")
    }

    func testHomeBearMenuAnchorsBelowAvatarWithoutCoveringFace() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        let bearPlace = CGRect(x: 161, y: 260, width: 80, height: 80)
        let window = try host.show(
            PokiFlight(
                status: PokiStatus(.ready),
                home: true,
                places: [.home: bearPlace],
                pokes: 0,
                tap: {},
                openModel: {},
                openCustomization: {}
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(app),
            accessibilityEnabled: false
        )

        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: "home.poki") != nil }
        let button = try XCTUnwrap(
            TestMenuInspector.menuButton(in: window, identifier: "home.poki"),
            "Home bear avatar must host a native UIButton menu trigger so its attachment point can anchor below the bear."
        )
        XCTAssertTrue(button.showsMenuAsPrimaryAction)
        XCTAssertEqual(button.preferredMenuElementOrder, .fixed)
        XCTAssertNotNil(button.menu)

        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
        let container = try XCTUnwrap(button.superview)
        let bearFrameInWindow = container.convert(container.bounds, to: window)
        let buttonFrameInWindow = button.convert(button.bounds, to: window)
        let attachmentInButton = button.menuAttachmentPoint(for: configuration)
        let attachmentInWindow = button.convert(attachmentInButton, to: window)

        XCTAssertEqual(buttonFrameInWindow.midX, bearFrameInWindow.midX, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(
            buttonFrameInWindow.minY,
            bearFrameInWindow.maxY,
            "Native menu trigger frame must sit at or below the bottom of the bear avatar so Liquid Glass menus never cover the bear's face."
        )
        XCTAssertEqual(attachmentInWindow.x, bearFrameInWindow.midX, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(
            attachmentInButton.y,
            button.bounds.maxY,
            "Menu attachment point must stay at the button's bottom edge so iOS 27 opens the menu downward instead of flipping upward over the bear."
        )
        XCTAssertGreaterThanOrEqual(
            attachmentInWindow.y,
            bearFrameInWindow.maxY,
            "Native menu attachment point must sit at or below the bottom of the bear avatar so the menu never covers the bear's face."
        )
        XCTAssertTrue(
            container.hitTest(CGPoint(x: container.bounds.midX, y: container.bounds.midY), with: nil) === button,
            "Tapping the bear avatar must route directly to the native menu button."
        )
        XCTAssertNil(
            container.hitTest(CGPoint(x: container.bounds.midX, y: container.bounds.maxY + 12), with: nil),
            "Taps below the bear avatar must pass through to the greeting and buttons underneath."
        )
    }

    func testHomeBearMenuPreservesItemsActionsAndAccessibilityIdentifiers() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        app.approvalMode = .confirm
        var openedModel = 0
        var openedCustomization = 0

        let bearPlace = CGRect(x: 161, y: 260, width: 80, height: 80)
        let window = try host.show(
            PokiFlight(
                status: PokiStatus(.ready),
                home: true,
                places: [.home: bearPlace],
                pokes: 0,
                tap: {},
                openModel: { openedModel += 1 },
                openCustomization: { openedCustomization += 1 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(app),
            accessibilityEnabled: false
        )

        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: "home.poki")?.menu != nil }
        let button = try XCTUnwrap(TestMenuInspector.menuButton(in: window, identifier: "home.poki"))
        let menu = try TestMenuInspector.openedMenu(on: button)
        let elements = TestMenuInspector.flatten(menu)

        let modelElement = elements.first {
            $0.accessibilityIdentifier == "status.model" || $0.accessibilityIdentifier == "status.addModel"
        }
        XCTAssertNotNil(modelElement, "Expected status.model or status.addModel element")
        if let addModel = elements.first(where: { $0.accessibilityIdentifier == "status.addModel" }) as? UIAction {
            addModel.performWithSender(nil, target: nil)
            XCTAssertEqual(openedModel, 1)
        }

        let approvalsMenu = try XCTUnwrap(
            elements.first(where: { $0.accessibilityIdentifier == "status.approvals" }) as? UIMenu,
            "Expected status.approvals submenu"
        )
        XCTAssertEqual(approvalsMenu.subtitle, ApprovalClassifier.Mode.confirm.title)
        let approvalSection = try XCTUnwrap(approvalsMenu.children.first as? UIMenu)
        XCTAssertEqual(approvalSection.title, AppLocalization.text(ApprovalCopy.alwaysConfirm))
        XCTAssertTrue(approvalSection.title.contains("full screen details are unavailable"), approvalSection.title)
        XCTAssertTrue(approvalSection.title.contains("matching deletions"), approvalSection.title)
        let approvalActions = TestMenuInspector.flatten(approvalsMenu).compactMap { $0 as? UIAction }
        XCTAssertEqual(approvalActions.count, ApprovalClassifier.Mode.allCases.count)
        let offAction = try XCTUnwrap(approvalActions.first { $0.title == ApprovalClassifier.Mode.off.title })
        offAction.performWithSender(nil, target: nil)
        XCTAssertEqual(app.approvalMode, .off)

        let outfitsAction = try XCTUnwrap(
            elements.first(where: { $0.accessibilityIdentifier == "status.customizePoki" }) as? UIAction,
            "Expected status.customizePoki action"
        )
        outfitsAction.performWithSender(nil, target: nil)
        XCTAssertEqual(openedCustomization, 1)

        XCTAssertTrue(app.supportsAutoUnlock, "Automatic Unlock should be available on iPhone without a testing switch")
        let hasAutoUnlock = elements.contains { $0.accessibilityIdentifier == "status.autoUnlock" }
        XCTAssertFalse(hasAutoUnlock, "Automatic Unlock lives only in Settings › Safety and Access, not in Poki's status menu")
    }

    func testHomeBearMenuWithConfiguredModelExposesStatusModelSubmenu() throws {
        try ModelKeys.saveCustom(address: "http://127.0.0.1:8765/v1", model: "poki-test-model", typedKey: "", storage: storage.storage)
        let app = TestAppFactory.makeApp(storage: storage.storage)
        let bearPlace = CGRect(x: 161, y: 260, width: 80, height: 80)
        let window = try host.show(
            PokiFlight(
                status: PokiStatus(.ready),
                home: true,
                places: [.home: bearPlace],
                pokes: 0,
                tap: {},
                openModel: {},
                openCustomization: {}
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(app),
            accessibilityEnabled: false
        )

        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: "home.poki")?.menu != nil }
        let button = try XCTUnwrap(TestMenuInspector.menuButton(in: window, identifier: "home.poki"))
        let menu = try TestMenuInspector.openedMenu(on: button)
        let elements = TestMenuInspector.flatten(menu)

        let modelMenu = try XCTUnwrap(
            elements.first(where: { $0.accessibilityIdentifier == "status.model" }) as? UIMenu,
            "Expected status.model submenu when a model is configured"
        )
        XCTAssertEqual(modelMenu.subtitle, ModelKeys.selectedModelName(in: storage.storage))
        let modelActions = TestMenuInspector.flatten(modelMenu).compactMap { $0 as? UIAction }
        XCTAssertTrue(modelActions.contains { $0.title == "poki-test-model" && $0.state == .on })
    }

    func testModelChoiceKeepsIdenticallyNamedCustomModelsOnTheirOwnAccounts() throws {
        let storage = storage.storage
        let first = CustomProviders.upsert(CustomProvider(
            endpoints: [CustomEndpoint(url: "http://127.0.0.1:8765/v1")], model: "shared-model"
        ), storage: storage)
        let second = CustomProviders.upsert(CustomProvider(
            endpoints: [CustomEndpoint(url: "http://127.0.0.1:8766/v1")], model: "shared-model"
        ), storage: storage)

        let firstChoice = CustomProviders.choiceID(first.id, first.model)
        let secondChoice = CustomProviders.choiceID(second.id, second.model)
        ModelKeys.choose(.custom, model: secondChoice, in: storage)
        XCTAssertEqual(ModelKeys.selectedProvider(in: storage), .custom)
        XCTAssertEqual(ModelKeys.selectedModel(in: storage), secondChoice)
        XCTAssertEqual(CustomProviders.current(in: storage)?.id, second.id)

        ModelKeys.choose(.custom, model: firstChoice, in: storage)
        XCTAssertEqual(ModelKeys.selectedModel(in: storage), firstChoice)
        XCTAssertEqual(CustomProviders.current(in: storage)?.id, first.id)
    }

    func testVoiceHeaderMenuAnchorsBelowAvatar() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        let window = try host.show(
            VStack(spacing: 0) {
                MessageListHeader(dark: true, openModel: {})
                Spacer()
            }
            .environment(app),
            accessibilityEnabled: false
        )

        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: "chat.header.details") != nil }
        let button = try XCTUnwrap(
            TestMenuInspector.menuButton(in: window, identifier: "chat.header.details"),
            "Voice header must host a native UIButton menu trigger anchored below the avatar header."
        )
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
        let container = try XCTUnwrap(button.superview)
        let headerFrameInWindow = container.convert(container.bounds, to: window)
        let buttonFrameInWindow = button.convert(button.bounds, to: window)
        let attachmentInWindow = button.convert(button.menuAttachmentPoint(for: configuration), to: window)

        XCTAssertEqual(buttonFrameInWindow.midX, headerFrameInWindow.midX, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(buttonFrameInWindow.minY, headerFrameInWindow.maxY)
        XCTAssertEqual(attachmentInWindow.x, headerFrameInWindow.midX, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(attachmentInWindow.y, headerFrameInWindow.maxY)
    }

    func testChatTopBarCapsulePreservesDetailsAccessibilityIdentifier() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        let window = try host.show(
            PokiHead(
                status: PokiStatus(.ready),
                home: false,
                openModel: {},
                openDetails: {},
                openCustomization: {}
            )
            .environment(app)
        )

        TestWindowHost.settle { TestAccessibility.element(identifier: "chat.header.details", in: window) != nil }
        XCTAssertTrue(TestAccessibility.element(identifier: "chat.header.details", in: window) != nil)
    }

    /// The name pill in a conversation opens Poki's menu through the native button, whose opening is
    /// seen, so opening it there retires the hint on the home page as the picture does (a SwiftUI
    /// `Menu`'s tap gesture never fired on iOS 27.3).
    func testChatNamePillOpeningRunsTheMenusOpenAction() throws {
        let app = TestAppFactory.makeApp(storage: storage.storage)
        var opened = 0
        let window = try host.show(
            PokiHead(
                status: PokiStatus(.ready),
                home: false,
                openModel: {},
                openDetails: { opened += 1 },
                openCustomization: {}
            )
            .environment(app),
            accessibilityEnabled: false
        )

        TestWindowHost.settle { TestMenuInspector.menuButton(in: window, identifier: "chat.header.details") != nil }
        let button = try XCTUnwrap(
            TestMenuInspector.menuButton(in: window, identifier: "chat.header.details"),
            "The name pill must host the native menu button, whose opening calls onOpen."
        )
        XCTAssertNotNil(button.menu)
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: nil)
        button.contextMenuInteraction(UIContextMenuInteraction(delegate: button), willDisplayMenuFor: configuration, animator: nil)
        XCTAssertEqual(opened, 1)
    }
}
