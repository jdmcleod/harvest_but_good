import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing

@testable import HarvestTimerCore

private struct SheetHost<Content: View>: View {
    @State private var isPresented = true
    let content: Content

    var body: some View {
        Color.clear
            .frame(width: 600, height: 400)
            .sheet(isPresented: $isPresented) { content }
    }
}

/// A view shown as a sheet, driven by the events a person would cause.
@MainActor
private final class PresentedSheet {
    private let parent: NSWindow
    private let window: NSWindow

    init(_ view: some View, state: AppState) async throws {
        _ = NSApplication.shared
        let root = SheetHost(content: view.environment(state).environment(WindowCommands(state: state)))
        let parent = NSWindow(contentViewController: NSHostingController(rootView: root))
        parent.isReleasedWhenClosed = false
        parent.orderFront(nil)
        self.parent = parent
        _ = await eventually { parent.attachedSheet != nil }
        window = try #require(parent.attachedSheet)
        try await Task.sleep(for: .milliseconds(400))
    }

    var isOpen: Bool { parent.attachedSheet != nil }
    var isTyping: Bool { window.firstResponder is NSText }

    func stopTyping() { window.makeFirstResponder(nil) }

    func close() {
        if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
        parent.close()
    }

    func focusFirstField() -> Bool {
        guard let content = window.contentView,
              let field = descendants(of: content).first(where: { $0 is NSTextField && $0.acceptsFirstResponder })
        else { return false }
        return window.makeFirstResponder(field)
    }

    func type(_ text: String) {
        guard let editor = window.firstResponder as? NSTextView else { return }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    func pressReturn() {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: UInt16(kVK_Return)
        )!
        window.sendEvent(event)
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<20 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

@MainActor
private func withState(
    entries: [TimeEntry] = [],
    _ body: (AppState, FakeHarvest) async throws -> Void
) async throws {
    try await withTemporaryDirectory { directory in
        let fake = FakeHarvest(entries: entries)
        let state = AppState(client: fake, storageDirectory: directory)
        defer { state.stop() }
        await state.sync()
        try await body(state, fake)
    }
}

private let movable = [
    entry(id: 1, day: Day(.now), hours: 2, project: 10, task: 100),
    entry(id: 2, day: Day(.now), hours: 1, project: 20, task: 200),
]

/// One at a time, since each sheet needs the cursor to itself.
@Suite(.serialized)
struct ReturnKeyTests {
    @Test("Return in Move Time", arguments: [true, false])
    @MainActor
    func runReturnInMoveTimeTests(typing: Bool) async {
        await test("moves the time once, typing: \(typing)") {
            try await withState(entries: movable) { state, fake in
                let sheet = try await PresentedSheet(
                    MoveTimeSheet(
                        entry: state.entry(withId: 1)!,
                        destinationProjectId: 20,
                        destinationTaskId: 200,
                        destinationEntryId: 2
                    ),
                    state: state
                )
                defer { sheet.close() }
                expect(sheet.isTyping, "the amount should have the cursor")
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                sheet.pressReturn()

                expect(await eventually { !sheet.isOpen }, "the sheet should close")
                expect(await eventually { fake.entry(2)?.hours == 3 }, "got \(String(describing: fake.entry(2)?.hours))")
                try await Task.sleep(for: .milliseconds(200))
                let updates = fake.calls.filter { $0.hasPrefix("updateHours(2") }.count
                expect(updates == 1, "a second press should not move it again, got \(updates) moves")
            }
        }

        await test("waits for a destination, typing: \(typing)") {
            try await withState(entries: movable) { state, fake in
                let sheet = try await PresentedSheet(MoveTimeSheet(entry: state.entry(withId: 1)!), state: state)
                defer { sheet.close() }
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                try await Task.sleep(for: .milliseconds(200))
                expect(sheet.isOpen, "there is nowhere to move it yet")
                expect(fake.entry(1)?.hours == 2, "nothing should move")
            }
        }
    }

    @Test("Return in Settings", arguments: [true, false])
    @MainActor
    func runReturnInSettingsTests(typing: Bool) async {
        await test("saves a checked token and stays open, typing: \(typing)") {
            try await withState { state, _ in
                let draft = CredentialsDraft(accountId: "999", makeClient: { _ in FakeHarvest() })
                draft.token = "secret"
                await draft.validate()
                let sheet = try await PresentedSheet(SettingsView(credentialsDraft: draft), state: state)
                defer { sheet.close() }
                expect(sheet.isTyping, "the token should have the cursor")
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                expect(await eventually { state.credentials?.token == "secret" }, "the token should be saved")
                try await Task.sleep(for: .milliseconds(300))
                expect(sheet.isOpen, "only the token form should close")
            }
        }

        await test("keeps an unchecked token, typing: \(typing)") {
            try await withState { state, _ in
                let draft = CredentialsDraft(accountId: "999", makeClient: { _ in FakeHarvest() })
                draft.token = "secret"
                let sheet = try await PresentedSheet(SettingsView(credentialsDraft: draft), state: state)
                defer { sheet.close() }
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                try await Task.sleep(for: .milliseconds(300))
                expect(sheet.isOpen, "closing would lose the token")
                expect(state.credentials == nil, "it was never checked")
            }
        }

        await test("closes the sheet otherwise, typing: \(typing)") {
            try await withState { state, _ in
                let sheet = try await PresentedSheet(SettingsView(), state: state)
                defer { sheet.close() }
                if typing {
                    expect(sheet.focusFirstField(), "Settings should have a field")
                    sheet.type("25")
                } else {
                    sheet.stopTyping()
                }
                sheet.pressReturn()
                expect(await eventually { !sheet.isOpen }, "Return should press Done")
                if typing {
                    expect(state.afkToleranceMinutes == 25, "what was typed should be kept, got \(state.afkToleranceMinutes)")
                }
            }
        }
    }

    @Test("Return in the other sheets", arguments: [true, false])
    @MainActor
    func runReturnInOtherSheetsTests(typing: Bool) async {
        await test("saves a favorite, typing: \(typing)") {
            try await withState { state, _ in
                let favorite = Favorite(
                    projectId: 1, taskId: 100, clientName: "Acme", projectName: "Web", taskName: "Development"
                )
                let sheet = try await PresentedSheet(FavoriteDetailsSheet(favorite: favorite, isNew: true), state: state)
                defer { sheet.close() }
                expect(sheet.isTyping, "the nickname should have the cursor")
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                expect(await eventually { !sheet.isOpen }, "the sheet should close")
                expect(state.favorites.count == 1, "got \(state.favorites.count)")
            }
        }

        await test("saves an entry's project and task") {
            try await withState { state, _ in
                let assignment = searchFixtures[0]
                var confirmed = 0
                let sheet = try await PresentedSheet(
                    ProjectTaskPickerSheet(
                        title: "Edit Entry",
                        actionLabel: "Save",
                        initialProjectId: assignment.project.id,
                        initialTaskId: assignment.taskAssignments[0].task.id
                    ) { _, _, _ in confirmed += 1 },
                    state: state
                )
                defer { sheet.close() }
                if !typing { sheet.stopTyping() }
                sheet.pressReturn()
                expect(await eventually { !sheet.isOpen }, "the sheet should close")
                expect(confirmed == 1, "got \(confirmed)")
            }
        }

        await test("removes the time away") {
            try await withState(entries: movable) { state, _ in
                let prompt = AFKPrompt(entryId: 1, start: .now.addingTimeInterval(-1800), end: .now)
                state.afkPrompt = prompt
                let sheet = try await PresentedSheet(AFKPromptView(prompt: prompt), state: state)
                defer { sheet.close() }
                sheet.pressReturn()
                expect(await eventually { state.afkPrompt == nil }, "the prompt should be answered")
            }
        }
    }
}
