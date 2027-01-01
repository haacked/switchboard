import SwiftUI
import SwitchboardCore

/// Settings ▸ Extensions: the installed extensions, and the sign-in, the settings, the source, and the permissions of
/// the chosen one. A manifest chose every name, label, and value here, so each is drawn verbatim.
struct ExtensionSettingsView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    let offline = model.unreachable != nil
    let installed = model.extensions.installed
    let chosen = model.extensionInSettings
    VStack(alignment: .leading, spacing: 14) {
      if offline { SettingsOfflineNote() } else { ExtensionProblems(surface: .settings) }
      if !installed.isEmpty {
        HStack(alignment: .top, spacing: Spacing.large) {
          ExtensionList(installed: installed, offline: offline).frame(width: 190)
          if let info = installed.first(where: { $0.id == chosen }) {
            // A new identity drops what the user typed for another extension.
            ExtensionDetail(info: info, offline: offline).id(info.id)
          } else {
            Text("Choose an extension").foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        // The approval sheet, 552 pt high, then ends above the window's lower edge.
        .frame(height: 520)
      } else if !offline {
        Text("No extensions are installed. The + button after the main window's tabs adds one.")
          .foregroundStyle(.secondary)
      }
    }
    .padding(20)
    .frame(width: 680)
    .clickAnchor("ext-pane")
    .confirmationDialog(
      Text(verbatim: model.extensions.removal?.title ?? "Remove this extension?"),
      isPresented: model.isPresent(\.extensions.removal), presenting: model.extensions.removal
    ) { removal in
      Button("Remove", role: .destructive) { model.removeExtension(removal) }
    } message: { removal in
      Text(verbatim: removal.message)
    }
    // Without a choice, the first extension stays the chosen one when the order changes.
    .onChange(of: installed.first?.id, initial: true) { _, first in
      if model.extensionInSettings == nil { model.extensionInSettings = first }
    }
    // The closed window keeps this view, so its task would go on reading.
    .task(id: !offline && model.settingsShown) {
      guard !offline, model.settingsShown else { return }
      await model.followExtensions(in: .settings)
    }
  }
}

/// The installed extensions in the order of their tabs, with the buttons that move the chosen one.
private struct ExtensionList: View {
  @EnvironmentObject var model: BoardModel
  let installed: [ExtensionInfo]
  let offline: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.small) {
      List(selection: $model.extensionInSettings) {
        ForEach(installed, id: \.id) { info in
          ExtensionLabel(row: ExtensionRow(info))
            .accessibilityElement(children: .combine)
            .clickAnchor("ext-pane-item-\(info.id)")
        }
      }
      .listStyle(.bordered)
      HStack(spacing: Spacing.small) {
        moveButton("Move Up", -1).clickAnchor("ext-pane-up")
        moveButton("Move Down", 1).clickAnchor("ext-pane-down")
      }
      .controlSize(.small)
    }
  }

  private func moveButton(_ title: String, _ offset: Int) -> some View {
    let chosen = model.extensionInSettings ?? ""
    return Button(title) { model.moveExtension(chosen, by: offset, in: .settings) }
      .disabled(offline || !model.canMoveExtension(chosen, by: offset))
      .help("Changes the order of the tabs")
  }
}

private struct ExtensionDetail: View {
  @EnvironmentObject var model: BoardModel
  let info: ExtensionInfo
  let offline: Bool

  var body: some View {
    let signIn = model.signInProgress(of: info)
    let working = model.extensions.working.contains(info.id)
    let question = ExtensionRow(info).canSignIn ? model.signInQuestion(of: info.id) : nil
    ScrollView {
      VStack(alignment: .leading, spacing: 14) {
        HStack(alignment: .top) {
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: info.name).font(.title3.bold()).lineLimit(2).textSelection(.enabled)
            Text(verbatim: info.id).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
              .truncationMode(.middle).help(Text(verbatim: info.id))
          }
          Spacer(minLength: Spacing.small)
          if working { ProgressView().controlSize(.small) }
          ExtensionSwitch(info: info, surface: .settings).help("Show the extension's tab and read its items")
            .clickAnchor("ext-pane-switch")
        }
        state(question == nil ? signIn : nil)
        if let question {
          SignInQuestionView(question: question, name: info.name) {
            model.signIn(to: info.id, answer: $0)
          } cancel: {
            model.dropSignInQuestion(of: info.id)
          }
          // The pane scrolls, so it limits no height itself. This one fits below the name and the longest state.
          .frame(maxHeight: 300)
          .disabled(working)
        }
        buttons(signIn, asks: question != nil).disabled(working)
        if !info.settings.isEmpty { ExtensionSettingsFields(info: info, working: working) }
        source
        ExtensionPermissionsBox(info: info)
      }
      .disabled(offline)
      .padding(.trailing, Spacing.small)
    }
    .frame(maxWidth: .infinity)
    .clickAnchor("ext-pane-detail-\(info.id)")
    .announcesSignIn(
      signIn, question: question, of: info.id, title: info.name, model: model,
      isMuted: model.tabAnnouncesSignIn(of: info.id, question: question))
  }

  @ViewBuilder private func state(_ signIn: SignInProgress?) -> some View {
    VStack(alignment: .leading, spacing: Spacing.xSmall) {
      Text(verbatim: ExtensionRow(info).stateText).lineLimit(8).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .clickAnchor("ext-pane-state")
      if let signIn, signIn.waiting {
        Text(SignInProgress.waitingText)
        caption(signIn.waitingDetail(source: info.name))
      } else if let error = signIn?.error {
        caption(error)
      }
    }
  }

  private func buttons(_ signIn: SignInProgress?, asks: Bool) -> some View {
    var shown = info
    shown.signIn = signIn
    let row = ExtensionRow(shown)
    return HStack(spacing: Spacing.small) {
      ForEach(row.buttons, id: \.self) { button in
        Button(button.title) { model.press(button, of: info, in: .settings) }.clickAnchor("ext-pane-\(button)")
      }
      ForEach(asks ? [] : row.signInButtons, id: \.self) { button in
        Button(button.title) { model.press(button, of: info.id) }.clickAnchor("ext-pane-\(button)")
      }
      Spacer(minLength: 0)
      Button("Remove…", role: .destructive) { model.askToRemoveExtension(info.id) }
        .clickAnchor("ext-pane-remove")
    }
  }

  private var source: some View {
    GroupBox("Source") {
      VStack(alignment: .leading, spacing: Spacing.xSmall) {
        Text(verbatim: info.source?.marketplace.text ?? "Local file").textSelection(.enabled)
        if let problem = ExtensionRow(info).updateProblem(in: model.extensions.listings) { caption(problem) }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(Spacing.xSmall)
    }
  }

  private func caption(_ text: String) -> some View {
    Text(verbatim: text).secondaryCaption().lineLimit(8).textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// What the extension may do, where it comes from, and what it says about itself, with the approval sheet's rows.
/// It reads no model, so typing in the form doesn't lay out a long first message again.
private struct ExtensionPermissionsBox: View {
  let info: ExtensionInfo

  var body: some View {
    if let review = ExtensionReview(approving: info, surface: .settings) {
      GroupBox(info.approved ? "Permissions" : "Permissions That It Asks For") {
        ExtensionReviewSections(sections: review.sections, anchor: "ext-pane-row").padding(Spacing.xSmall)
      }
    }
  }
}

private struct ExtensionSettingsFields: View {
  @EnvironmentObject var model: BoardModel
  let info: ExtensionInfo
  let working: Bool
  @State private var form: ExtensionSettingsForm

  init(info: ExtensionInfo, working: Bool) {
    self.info = info
    self.working = working
    _form = State(initialValue: ExtensionSettingsForm(info.settings))
  }

  var body: some View {
    GroupBox("Settings") {
      VStack(alignment: .leading, spacing: Spacing.medium) {
        ForEach(form.settings, id: \.key) { setting in
          VStack(alignment: .leading, spacing: Spacing.xSmall) {
            // The font of the extension's own texts, as in the rows of its permissions.
            Text(verbatim: setting.label).font(.callout.monospaced()).lineLimit(2).help(Text(verbatim: setting.label))
              .accessibilityHidden(true)
            field(setting)
          }
        }
        HStack {
          Spacer()
          Button("Save") { model.saveExtensionSettings(info.id, form.save()) }
            .disabled(form.values.isEmpty)
            .keyboardShortcut(.defaultAction)
            .clickAnchor("ext-pane-save")
        }
      }
      .disabled(working)
      .padding(Spacing.xSmall)
    }
    .onChange(of: info.settings) { form.load(info.settings) }
    // The closed window keeps this view and its state.
    .onChange(of: model.settingsShown) { if !model.settingsShown { form.dropTypedSecrets() } }
  }

  @ViewBuilder private func field(_ setting: ExtensionInfo.Setting) -> some View {
    let key = setting.key
    let text = Binding(get: { form.text(of: key) }, set: { form.setText($0, of: key) })
    if setting.secret {
      HStack {
        SecureField(text: text, prompt: Text(form.isSaved(key) ? "Type a new key to replace it" : "Paste the key")) {
          Text(verbatim: setting.label)
        }
        .labelsHidden()
        if form.canClear(key) {
          Button(form.clears(key) ? "Keep Key" : "Remove Key") {
            if form.clears(key) { form.setText("", of: key) } else { form.clear(key) }
          }
          .fixedSize()
          .clickAnchor("ext-pane-clear")
        }
      }
      Text(form.secretCaption(key)).secondaryCaption().fixedSize(horizontal: false, vertical: true)
    } else {
      TextField(text: text, prompt: Text(verbatim: form.prompt(key))) { Text(verbatim: setting.label) }
        .labelsHidden()
      if let caption = form.defaultCaption(key) {
        Text(verbatim: caption).secondaryCaption().fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

/// The settings that the user edits, over the ones that sbd last listed. It holds a typed key only until `save()` or
/// the close of the window.
struct ExtensionSettingsForm {
  private enum Edit: Equatable {
    case text(String)
    /// The removal of a secret.
    case clear
  }

  private(set) var settings: [ExtensionInfo.Setting]
  /// Only the settings that differ from sbd's, by key.
  private var edits: [String: Edit] = [:]

  init(_ settings: [ExtensionInfo.Setting]) { self.settings = settings }

  func text(of key: String) -> String {
    if case .text(let text) = edits[key] { return text }
    return setting(key).map(Self.shown) ?? ""
  }

  mutating func setText(_ text: String, of key: String) {
    guard let setting = setting(key) else { return }
    edits[key] = text == Self.shown(setting) ? nil : .text(text)
  }

  /// Removes the secret with the next save.
  mutating func clear(_ key: String) { if canClear(key) { edits[key] = .clear } }

  func clears(_ key: String) -> Bool { edits[key] == .clear }

  /// Whether sbd has a value for the setting.
  func isSaved(_ key: String) -> Bool { setting(key)?.isSet == true }

  /// Whether the pane offers to remove the secret.
  func canClear(_ key: String) -> Bool { setting(key).map(Self.canClear) ?? false }

  private static func canClear(_ setting: ExtensionInfo.Setting) -> Bool { setting.isSet || setting.isUnknown == true }

  /// What the empty field of a setting that isn't secret shows.
  func prompt(_ key: String) -> String {
    guard let setting = setting(key) else { return "" }
    if setting.isDefault == true, let value = setting.value { return value }
    return setting.optional ? "Optional" : "Required"
  }

  /// What the pane says under the field of a setting whose value is the manifest's default, or nil for another one.
  func defaultCaption(_ key: String) -> String? {
    guard setting(key)?.isDefault == true, text(of: key).isEmpty else { return nil }
    return "This is the default. sbd uses it while the field is empty."
  }

  /// What the pane says under the secret's field.
  func secretCaption(_ key: String) -> String {
    if clears(key) { return "Save removes the key from your login Keychain." }
    if setting(key)?.isUnknown == true {
      return "sbd can't tell whether a key is saved, because it has no answer from your login Keychain."
    }
    return isSaved(key)
      ? "A key is saved in your login Keychain. Switchboard never shows it."
      : "No key is saved. sbd keeps it in your login Keychain, and Switchboard never shows it."
  }

  /// Takes sbd's newer settings and keeps the user's edits. It drops the edit of a setting that is gone or that
  /// changed between a secret and a plain text, so a typed key never shows and never goes to config.json.
  mutating func load(_ newer: [ExtensionInfo.Setting]) {
    let old = settings
    settings = newer
    edits = edits.filter { key, edit in
      guard let setting = setting(key), setting.secret == old.first(where: { $0.key == key })?.secret else {
        return false
      }
      return edit == .clear ? Self.canClear(setting) : edit != .text(Self.shown(setting))
    }
  }

  /// What a save sends: the new text of each changed setting, or null for one to clear. An empty secret field is no
  /// change, because a saved key shows as an empty field too.
  var values: [String: JSON] {
    var values: [String: JSON] = [:]
    for setting in settings {
      switch edits[setting.key] {
      case nil: break
      case .clear: values[setting.key] = .null
      case .text(let text):
        // sbd refuses a value with a space at either end, which a paste often brings.
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
          if text != Self.shown(setting) { values[setting.key] = .string(text) }
        } else if !setting.secret, setting.isSet {
          values[setting.key] = .null
        }
      }
    }
    return values
  }

  /// The values to send. It empties the fields of the secrets at once, also when sbd then refuses the save.
  mutating func save() -> [String: JSON] {
    defer { dropTypedSecrets() }
    return values
  }

  mutating func dropTypedSecrets() { for setting in settings where setting.secret { edits[setting.key] = nil } }

  private func setting(_ key: String) -> ExtensionInfo.Setting? { settings.first { $0.key == key } }

  /// What the field shows before an edit. sbd never sends a secret. A default isn't the user's text, so it is the empty
  /// field's prompt.
  private static func shown(_ setting: ExtensionInfo.Setting) -> String {
    setting.secret || setting.isDefault == true ? "" : setting.value ?? ""
  }
}
