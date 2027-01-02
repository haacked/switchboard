import AppKit
import SwiftUI
import SwitchboardCore

/// The Settings window (⌘,). Every change goes through sbd, except on the Terminal tab. sbd saves it in config.json,
/// which stays the source of truth.
struct SettingsView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    TabView(selection: $model.settingsTab) {
      GeneralSettings()
        .tabItem { Label("General", systemImage: "gearshape") }
        .tag(SettingsTab.general)
      TerminalSettings()
        .tabItem { Label("Terminal", systemImage: "terminal") }
        .tag(SettingsTab.terminal)
      IssueSetupView()
        .appSurface(Surface.list)
        .tabItem { Label("Issues", systemImage: MainView.issues.symbol) }
        .tag(SettingsTab.issues)
      SelfDrivingSetupView()
        .appSurface(Surface.list)
        .tabItem { Label("Self-driving", systemImage: MainView.selfDriving.symbol) }
        .tag(SettingsTab.selfDriving)
      ExtensionSettingsView()
        .appSurface(Surface.list)
        .tabItem { Label("Extensions", systemImage: "puzzlepiece.extension") }
        .tag(SettingsTab.extensions)
      AdvancedSettings()
        .tabItem { Label("Advanced", systemImage: "gearshape.2") }
        .tag(SettingsTab.advanced)
    }
    .background(Surface.list)
    // On the window's root, because the main window can change the tab while a sheet is open.
    .extensionApprovalSheet(model, for: .settings)
    .background(WindowPresence { if model.settingsShown != $0 { model.settingsShown = $0 } })
  }
}

/// The grouped form of a Settings tab.
struct SettingsForm<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    Form {
      // The form draws its separators in a text color that is set on the form itself.
      Group { content }.surfaceInk()
    }
    .formStyle(.grouped)
    // The system's background would cover the surface.
    .scrollContentBackground(.hidden)
    .background(Surface.list)
    .frame(width: 500)
    .fixedSize(horizontal: false, vertical: true)
  }
}

/// Reports when the window that holds it opens and closes. A closed Settings window keeps its views, so SwiftUI calls
/// `onAppear` only at the first opening and `onDisappear` never.
private struct WindowPresence: NSViewRepresentable {
  let changed: @MainActor (Bool) -> Void

  func makeNSView(context: Context) -> PresenceView { PresenceView() }
  func updateNSView(_ view: PresenceView, context: Context) { view.changed = changed }

  final class PresenceView: NSView {
    var changed: (@MainActor (Bool) -> Void)?
    private var opening: NSKeyValueObservation?
    private var closing: NSObjectProtocol?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      opening = nil
      closing.map(NotificationCenter.default.removeObserver)
      closing = nil
      guard let window else { return }
      opening = window.observe(\.isVisible, options: [.initial, .new]) { [weak self] window, _ in
        // The window can become visible during a view update, which can't publish a change.
        DispatchQueue.main.async { if window.isVisible { self?.changed?(true) } }
      }
      // A window in the Dock isn't visible either, and it isn't closed.
      closing = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { [weak self] _ in MainActor.assumeIsolated { self?.changed?(false) } }
    }
  }
}

struct SettingsOfflineNote: View {
  var body: some View {
    Text("sbd isn't running, so these settings can't change.").secondaryText()
  }
}

/// This Mac's live cap, what new sessions start with, and what sbd does with Done sessions.
struct GeneralSettings: View {
  @EnvironmentObject var model: BoardModel
  /// The number in the cap field. It reaches sbd on Return or when the field loses focus, not on each keystroke.
  @State private var capDraft = Config.defaultLiveCap
  @FocusState private var capFocused: Bool

  var body: some View {
    let offline = model.unreachable != nil
    SettingsForm {
      if offline { SettingsOfflineNote() }
      Section {
        let cap = Binding(get: { model.liveLimit?.cap ?? capDraft }, set: { model.setLiveCap($0) })
        let unlimited = Binding(
          get: { model.liveLimit == .unlimited },
          set: { $0 ? model.removeLiveCap() : model.setLiveCap(capDraft) })
        Toggle("No live cap on this Mac", isOn: unlimited)
          .disabled(offline || model.liveLimit == nil)
        LabeledContent("Live cap on this Mac") {
          HStack {
            TextField("Live cap", value: $capDraft, format: .number)
              .focused($capFocused)
              .onSubmit { model.setLiveCap(capDraft) }
              .onChange(of: capFocused) { if !capFocused, model.liveLimit?.cap != nil { model.setLiveCap(capDraft) } }
              .onChange(of: model.liveLimit, initial: true) { if let n = model.liveLimit?.cap { capDraft = n } }
              .labelsHidden()
              .multilineTextAlignment(.trailing)
              .frame(width: 56)
            Stepper("Live cap", value: cap, in: 1...999).labelsHidden()
          }
        }
        .disabled(offline || model.liveLimit?.cap == nil)
        Text(
          "The most claude processes that run at once on this Mac. Starts past the cap wait in a queue. With no cap, every start runs at once."
        )
        .secondaryCaption()
      }
      Section {
        Toggle(
          "Start new sessions in auto mode",
          isOn: Binding(get: { model.defaultAutoMode ?? false }, set: { model.setAutoMode($0) })
        )
        .disabled(offline || model.defaultAutoMode == nil)
        Text(
          "Sessions that already exist keep their mode. `sb new --no-auto` starts one session without auto mode."
        )
        .secondaryCaption()
      }
      Section {
        Toggle(
          "Open a shell in new sessions",
          isOn: Binding(get: { model.openShellByDefault ?? true }, set: { model.setOpenShell($0) })
        )
        .disabled(offline || model.openShellByDefault == nil)
        Text("Sessions that already exist keep their shell. Session ▸ Open Shell opens one later.")
          .secondaryCaption()
      }
      Section {
        let days = model.autoRemove?.days ?? 0
        LabeledContent("Remove Done sessions") {
          HStack {
            let skipped = SkippedRemovals.shown(model.autoRemove)
            if !skipped.isEmpty {
              PopoverListButton(
                title: SkippedRemovals.title(skipped.count),
                help: "Show the sessions that the last cleanup did not remove, and why",
                accessibilityLabel: "Skipped \(skipped.count) by the last cleanup",
                identifier: "settings-skipped-removals", link: false
              ) { SkipList(title: "Skipped by the last cleanup", skips: skipped).inlineLinks(model) }
            }
            Picker("Remove Done sessions", selection: Binding(get: { days }, set: { model.setAutoRemoveDays($0) })) {
              ForEach(AutoRemoveStatus.choices(including: days), id: \.self) {
                Text(AutoRemoveStatus.label($0)).tag($0)
              }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(offline || model.autoRemove == nil)
          }
        }
        Text(
          "sbd removes a session once it has been Done this long, with its worktree or the files that it saved from it, and with its branch when its PR merged. It skips a session whose worktree has uncommitted or unpushed work, or that has an open to-do."
        )
        .secondaryCaption()
      }
      Section {
        Toggle(
          "Remove the worktree of a session marked done",
          isOn: Binding(get: { model.removesDoneWorktrees }, set: { model.setRemoveDoneWorktrees($0) })
        )
        .disabled(offline || model.doneWorktrees.map { $0.problem != nil } ?? true)
        Text(DoneWorktreeSettingText.caption(model.doneWorktrees, error: model.doneWorktreesError))
          .secondaryCaption()
      }
      Section {
        let rows = AccountMenu.rows(accounts: model.activeAccountChoices, usage: model.usage)
        if rows.isEmpty {
          LabeledContent("Account for new sessions") { Text("Not listed yet").secondaryText() }
        } else {
          Picker(
            "Account for new sessions",
            selection: Binding(
              get: { rows.first { $0.account.active }?.id ?? "" },
              set: { model.setDefaultAccount($0) })
          ) {
            ForEach(rows) { row in
              Text(row.choiceTitle).tag(row.id).disabled(row.signedOut && !row.account.active)
            }
          }
          .disabled(offline)
        }
        Text(
          "New sessions use this account unless their project names one. To move existing sessions, use the account menu in the rail."
        )
        .secondaryCaption()
      }
      if !offline {
        Section("GitHub") { PRUpdatesView(text: PRUpdatesRow.text(model.prSources, now: nowMs())) }
      }
      if let error = model.settingsError {
        Text(error).failedCaption()
      }
    }
    .announcesRefusal(model.settingsError)
    .onAppear { model.loadSettings() }
    // A read while sbd was down left the cap and the toggle disabled.
    .onChange(of: offline) { if !offline { model.loadSettings() } }
    .task {
      while !Task.isCancelled {
        if model.unreachable == nil {
          model.loadPRSources()
          model.loadAutoRemove()
          model.loadDoneWorktrees()
        }
        try? await Task.sleep(for: BoardModel.prSourcesInterval)
      }
    }
  }
}

/// The sessions that the last sweep of `removeDoneAfterDays` left in place, which the Remove Done sessions row lists.
enum SkippedRemovals {
  /// The skips that the row's button lists. The list is empty while removal is off. The button hides when the list is
  /// empty.
  static func shown(_ status: AutoRemoveStatus?) -> [RemovalPlan.Skip] {
    guard let status, status.days > 0 else { return [] }
    return status.lastRun?.skipped ?? []
  }

  static func title(_ count: Int) -> String { "Skipped (\(count))\u{2026}" }
}

/// Where sbd learns of PR changes. The texts mark config keys and commands with backticks, which draw as code.
struct PRUpdatesView: View {
  let text: PRUpdatesRow.Text

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      InlineText(Self.codeSpans(text.title), links: false)
      if let detail = text.detail {
        InlineText(Self.codeSpans(detail), links: false).secondaryCaption()
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .textSelection(.enabled)
    .clickAnchor("settings-pr-updates")
  }

  /// The text with each part between backticks styled as code. Nothing else in it is parsed, so Markdown in GitHub's
  /// reason draws as plain text.
  private static func codeSpans(_ s: String) -> MarkdownText {
    MarkdownText(
      s.split(separator: "`", omittingEmptySubsequences: false).enumerated().compactMap { i, part in
        part.isEmpty ? nil : MarkdownText.Run(String(part), i.isMultiple(of: 2) ? [] : .code)
      })
  }
}

/// The font of the terminal panes. An open pane changes with the setting.
struct TerminalSettings: View {
  @AppStorage(TerminalFont.familyKey) private var family = TerminalFont.systemFamily
  @AppStorage(TerminalFont.sizeKey) private var size = TerminalFont.defaultSize
  /// Nil until the installed fonts are read.
  @State private var families: [String]?

  /// The size that the terminals draw. A saved size can lie outside `TerminalFont.sizes`.
  private var drawnSize: Binding<Int> {
    Binding(get: { TerminalFont(size: size).drawnSize }, set: { size = $0 })
  }

  var body: some View {
    SettingsForm {
      Section {
        Picker("Font", selection: $family) {
          Text(TerminalFont.systemFamilyName).tag(TerminalFont.systemFamily)
          if let families {
            Divider()
            ForEach(families, id: \.self) { Text($0).tag($0) }
          }
          if family != TerminalFont.systemFamily, families?.contains(family) != true {
            Text(families == nil ? family : "\(family) (not installed)").tag(family)
          }
        }
        LabeledContent("Size") {
          HStack {
            Text("\(drawnSize.wrappedValue) pt").monospacedDigit()
            Stepper("Size", value: drawnSize, in: TerminalFont.sizes).labelsHidden()
          }
        }
        Text(
          "Every Claude terminal and shell in the app uses this font. The list shows the installed fixed-width fonts."
        )
        .secondaryCaption()
      }
    }
    .onAppear { families = TerminalFont.installedFamilies() }
    // SwiftUI keeps the views of a closed Settings window, so the tab can outlive a change to the installed fonts.
    .onReceive(NotificationCenter.default.publisher(for: NSFont.fontSetChangedNotification)) { _ in
      families = TerminalFont.installedFamilies()
    }
  }
}

/// Opens config.json for the settings that the window doesn't show.
struct AdvancedSettings: View {
  private let url = URL(fileURLWithPath: Home().config)
  @State private var exists = false

  var body: some View {
    SettingsForm {
      Section {
        LabeledContent("config.json") {
          Text(url.path).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
        HStack {
          Button("Open config.json") { NSWorkspace.shared.open(url) }
            .disabled(!exists)
          Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([exists ? url : url.deletingLastPathComponent()])
          }
        }
        Text(
          exists
            ? "Restart sbd after you edit it by hand (`sb service install` restarts it). The settings in this window apply without a restart."
            : "No config.json yet. Every setting has its default."
        )
        .secondaryCaption()
      }
    }
    .onAppear { exists = FileManager.default.fileExists(atPath: url.path) }
  }
}
