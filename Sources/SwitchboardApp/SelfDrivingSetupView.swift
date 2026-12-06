import AppKit
import SwiftUI
import SwitchboardCore

/// Settings ▸ Self-driving: the PostHog key, the project and reviewers whose reports the view lists, the flags filter's
/// tags, and whether the view shows. The key saves on its own. The rest saves with Save.
struct SelfDrivingSetupView: View {
  /// The settings as the pane last loaded or saved them.
  struct Fields: Equatable {
    var enabled = false
    var projectId = 0
    /// User UUIDs, in the stored spelling.
    var reviewers: [String] = []
    /// Separated by commas, as `IssueSetupView.text` writes them.
    var tags = ""

    init() {}

    init(_ list: SelfDrivingList) {
      enabled = list.enabled
      projectId = list.projectId
      reviewers = list.reviewers
      tags = IssueSetupView.text(list.tags)
    }
  }

  @EnvironmentObject var model: BoardModel
  @State private var draft = SelfDrivingSetupDraft()
  /// sbd's refusal of the last save.
  @State private var saveError: String?

  var body: some View {
    let setup = model.selfDrivingSetup
    let problems = Self.problems(saved: model.selfDrivingList, setup: setup)
    VStack(alignment: .leading, spacing: 14) {
      GroupBox("PostHog API Key") { SelfDrivingKeyField(setup: setup).padding(Spacing.xSmall) }
      GroupBox("Reports") {
        VStack(alignment: .leading, spacing: 8) {
          projectPicker(setup)
          if let error = setup?.projectsError { caption(error) }
          Text("Reviewers").font(.subheadline)
          SelfDrivingReviewerPicker(
            rows: Self.reviewerRows(
              loaded: draft.loaded?.reviewers ?? [], selected: draft.fields.reviewers, members: setup?.members ?? []),
            selected: $draft.reviewers
          )
          .disabled(draft.loaded == nil)
          if let error = setup?.membersError { caption(error) }
          if setup?.membersLimited == true { caption(SelfDriving.membersLimitedHint) }
          TextField("Tags", text: $draft.fields.tags, prompt: Text("Tags, separated by commas"))
          caption(
            "The view lists the reports that PostHog suggests to these reviewers. Its flags filter keeps the reports with one of these tags."
          )
        }
        .padding(Spacing.xSmall)
      }
      Toggle("Show the Self-driving view", isOn: $draft.fields.enabled)
      ForEach(problems, id: \.self) { line in
        Label(line, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
      }
      HStack {
        if let saveError { Text(saveError).font(.caption).foregroundStyle(.red) }
        Spacer()
        Button("Save") { save() }
          .disabled(!draft.canSave(loading: model.selfDrivingSetupLoading))
          .keyboardShortcut(.defaultAction)
      }
      .announcesRefusal(saveError)
    }
    .announcesRefusal(problems.isEmpty ? nil : problems.joined(separator: " "))
    .padding(20)
    .frame(width: 600)
    .onAppear {
      model.loadSelfDrivingSetup()
      reload()
    }
    // The Settings window keeps the pane between opens, so a change through `sb self-driving` shows in it.
    .onChange(of: model.selfDrivingList.map(Fields.init)) { reload() }
    .onChange(of: ownerCandidates) { _, members in draft.offerOwner(members) }
  }

  /// The key's projects, plus the saved project when the list lacks it, so the picker never changes it on its own.
  private func projectPicker(_ setup: SelfDrivingSetup?) -> some View {
    let projects = setup?.projects ?? []
    let id = draft.fields.projectId
    return Picker("Project", selection: $draft.fields.projectId) {
      if id <= 0 { Text("Pick a project").tag(id) }
      ForEach(projects) { Text($0.name).tag($0.id) }
      if id > 0, !projects.contains(where: { $0.id == id }) {
        Text(Self.unlisted(id, setup) ? "Project \(id) (not one of this key's projects)" : "Project \(id)")
          .tag(id)
      }
    }
  }

  private func caption(_ text: String) -> some View {
    Text(text).secondaryCaption().fixedSize(horizontal: false, vertical: true)
  }

  /// Why the view stays hidden, or what the saved settings and the key disagree on.
  static func problems(saved: SelfDrivingList?, setup: SelfDrivingSetup?) -> [String] {
    guard let saved else { return [] }
    var lines: [String] = []
    if saved.enabled && !saved.shown {
      if saved.projectId <= 0 { lines.append("Pick a project and save. The view stays hidden until then.") }
      if saved.reviewers.isEmpty {
        lines.append("Pick at least one reviewer and save. The view stays hidden until then.")
      }
    }
    guard let setup else { return lines }
    if saved.enabled, setup.keyError != nil { lines.append("Add a working key above.") }
    if Self.unlisted(saved.projectId, setup) {
      lines.append("The saved project \(saved.projectId) isn't one of this key's projects. Pick a project.")
    }
    return lines
  }

  /// The saved reviewers, then the key's owner, then the other members. A selected reviewer that neither list holds
  /// keeps a row, so the user can see and clear it after the member list changes. The owner's row comes first among
  /// the members, so the owner that the draft selects stays in view in a long list.
  static func reviewerRows(loaded: [String], selected: [String], members: [PostHogMember]) -> [SelfDrivingSetup
    .ReviewerRow]
  {
    let known = Set(members.map { $0.uuid.lowercased() })
    let ownerFirst = members.filter(\.isKeyOwner) + members.filter { !$0.isKeyOwner }
    return SelfDrivingSetup.reviewerRows(
      stored: loaded + selected.filter { !known.contains($0.lowercased()) }, members: ownerFirst)
  }

  /// Whether PostHog listed the key's projects, even none, and the list leaves out `id`.
  private static func unlisted(_ id: Int, _ setup: SelfDrivingSetup?) -> Bool {
    guard let setup else { return false }
    let keyWorks = setup.keyError == nil || setup.keyError?.code == .scope
    return keyWorks && setup.organizationId != nil && setup.projectsError == nil
      && !setup.missingScopes.contains("project:read") && !setup.projects.contains(where: { $0.id == id })
  }

  private var ownerCandidates: [PostHogMember]? {
    Self.ownerCandidates(model.selfDrivingSetup, loading: model.selfDrivingSetupLoading)
  }

  /// The members among whom the draft looks for the key's owner, or nil while a read of the setup runs. The read can
  /// follow a key change, so the members of the previous answer are not news.
  static func ownerCandidates(_ setup: SelfDrivingSetup?, loading: Bool) -> [PostHogMember]? {
    loading ? nil : setup?.members ?? []
  }

  private func reload() {
    guard let list = model.selfDrivingList else { return }
    draft.load(list, members: ownerCandidates)
  }

  private func save() {
    guard let saved = draft.save() else { return }
    saveError = nil
    model.saveSelfDrivingSettings(
      enabled: saved.enabled, projectId: saved.projectId, reviewers: saved.reviewers,
      tags: IssueSetupView.list(saved.tags, loaded: model.selfDrivingList?.tags)
    ) { error in
      guard let error else { return }
      saveError = error
      draft.refused(model.selfDrivingList)
    }
  }
}

/// The pane's fields and the stored values that they loaded. Save sends the fields. While no reviewer is stored, the
/// draft makes the key's owner the only reviewer, until the user edits the reviewers.
struct SelfDrivingSetupDraft {
  typealias Fields = SelfDrivingSetupView.Fields

  /// The picker writes the reviewers through `reviewers`. That property records the user's edit.
  var fields = Fields()
  /// The values that the fields loaded, or nil before sbd's first answer. The pane can open before it.
  private(set) var loaded: Fields?
  private var reviewersEdited = false
  /// The latest members, so a later load or refusal selects the current key's owner.
  private var members: [PostHogMember] = []

  /// The reviewers as the picker sets them. A change through this property counts as the user's edit. The draft never
  /// selects the owner after such an edit.
  var reviewers: [String] {
    get { fields.reviewers }
    set {
      reviewersEdited = true
      fields.reviewers = newValue
    }
  }

  /// Whether the reviewers hold the draft's own selection of the owner.
  var selectsOwner: Bool { !reviewersEdited && loaded?.reviewers.isEmpty == true && !fields.reviewers.isEmpty }

  /// Whether Save sends anything: the fields differ from the loaded values, and a project is picked. While the setup
  /// loads, the selected owner can belong to the previous key, so Save waits for the setup.
  func canSave(loading: Bool) -> Bool {
    fields != loaded && fields.projectId > 0 && !(loading && selectsOwner)
  }

  /// Takes sbd's value for each field that the user hasn't changed since the last load or save. A field that the user
  /// changed keeps the user's value. Then it selects the owner among `members`, or among the draft's last members when
  /// `members` is nil.
  mutating func load(_ list: SelfDrivingList, members: [PostHogMember]?) {
    let stored = Fields(list)
    var merged = stored
    if let loaded {
      if fields.enabled != loaded.enabled { merged.enabled = fields.enabled }
      if fields.projectId != loaded.projectId { merged.projectId = fields.projectId }
      if fields.tags != loaded.tags { merged.tags = fields.tags }
      if reviewersEdited, fields.reviewers != loaded.reviewers { merged.reviewers = fields.reviewers }
    }
    loaded = stored
    fields = merged
    offerOwner(members)
  }

  /// Makes the owner among `members` the only reviewer, while no reviewer is stored and the user hasn't edited the
  /// reviewers. A nil `members` uses the draft's last members. A replaced key can belong to another person. A new member
  /// list makes its owner the only reviewer. A list without an owner, such as a project-limited key's empty list,
  /// leaves no reviewer.
  mutating func offerOwner(_ members: [PostHogMember]?) {
    if let members { self.members = members }
    guard let loaded, loaded.reviewers.isEmpty, !reviewersEdited else { return }
    fields.reviewers = self.members.first(where: \.isKeyOwner).map { [$0.uuid] } ?? []
  }

  /// The fields to send, which become the loaded values, or nil when no project is picked.
  mutating func save() -> Fields? {
    guard fields.projectId > 0 else { return nil }
    loaded = fields
    return fields
  }

  /// A refusal leaves config.json as it was, so the loaded values go back to sbd's, and Save works again. Members that
  /// arrived during the save then count.
  mutating func refused(_ list: SelfDrivingList?) {
    loaded = list.map(Fields.init)
    offerOwner(nil)
  }
}

/// The key's state, the masked field that takes a new key, and the link that makes one in PostHog. The view checks a
/// pasted key half a second after the field stops changing. Return and Save Key save it at once.
struct SelfDrivingKeyField: View {
  @EnvironmentObject var model: BoardModel
  let setup: SelfDrivingSetup?
  @State private var text = ""
  /// sbd's answer for the text in the field.
  @State private var answer: SelfDrivingKeyResult?
  @State private var checks = SelfDrivingKeyChecks()
  private var checking: Bool { checks.running != nil }
  @State private var pending: Task<Void, Never>?

  private var key: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(Self.status(setup)).font(.headline).fixedSize(horizontal: false, vertical: true)
      HStack {
        SecureField("Paste a personal API key", text: $text)
          .onSubmit { send(save: true) }
          .accessibilityLabel("PostHog API key")
        if checking { ProgressView().controlSize(.small).accessibilityLabel("Checking the key") }
        Button("Save Key") { send(save: true) }.disabled(!SelfDriving.isKeyShaped(key))
      }
      if let message = Self.message(answer) {
        Text(message).font(.caption).foregroundStyle(answer?.setup.keyError == nil ? Color.secondary : Color.red)
          .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      }
      HStack {
        Button("Create Key…") {
          let appURL = model.selfDrivingList?.appURL ?? SelfDrivingSettings().appURL
          if let url = URL(string: SelfDriving.keyURL(appURL: appURL)) { NSWorkspace.shared.open(url) }
        }
        // Before sbd's first answer the pane doesn't know the region's appURL.
        .disabled(model.selfDrivingList == nil)
        Button("Check Again") { model.loadSelfDrivingSetup() }.disabled(model.selfDrivingSetupLoading)
        if model.selfDrivingSetupLoading { ProgressView().controlSize(.small).accessibilityLabel("Reading PostHog") }
      }
      Text(
        "The key needs these scopes: \(SelfDriving.keyScopes). Create Key… selects them and more, and you can turn off the others. \(SelfDriving.scopeDelay) sbd keeps the key in your login Keychain."
      )
      .secondaryCaption().fixedSize(horizontal: false, vertical: true)
    }
    .onChange(of: text) { schedule() }
    .announcesRefusal(Self.message(answer))
  }

  /// Checks the text once it has stopped changing for half a second and looks like a key.
  private func schedule() {
    pending?.cancel()
    // A save empties the field. The save's answer stays on screen.
    guard !text.isEmpty else {
      if answer?.saved != true { answer = nil }
      return
    }
    answer = nil
    guard SelfDriving.isKeyShaped(key) else { return }
    pending = Task {
      try? await Task.sleep(for: .milliseconds(500))
      guard !Task.isCancelled else { return }
      // The model's setup, not this view value's, because a queued recheck runs from an older view value. While the
      // model rereads the setup, the stored key is unknown, so the paste only checks.
      send(save: !model.selfDrivingSetupLoading && Self.savesPaste(stored: model.selfDrivingSetup))
    }
  }

  private func send(save: Bool) {
    pending?.cancel()
    let key = key
    guard SelfDriving.isKeyShaped(key) else { return }
    guard checks.start(key, save: save) else { return }
    model.checkSelfDrivingKey(key, save: save) { result in
      let end = checks.end(current: self.key)
      if end.current {
        answer = result
        if result.saved {
          text = ""
          return
        }
      }
      // The user asked to save the text in the field while the check ran.
      if end.saveQueued == self.key, !(end.current && save) { return send(save: true) }
      // The text changed while sbd checked the earlier key, so the new text gets its own check.
      if !end.current { schedule() }
    }
  }

  /// Whether a paste saves at once. It does when no key is stored, PostHog refused the stored key, or the stored key
  /// lacks scopes. A stored key whose check failed for another reason, such as an outage, may work, so a paste never
  /// replaces it silently.
  static func savesPaste(stored setup: SelfDrivingSetup?) -> Bool {
    guard let code = setup?.keyError?.code else { return false }
    return code != .other
  }

  /// What the stored key's last check says.
  static func status(_ setup: SelfDrivingSetup?) -> String {
    guard let setup else { return "Checking the saved key…" }
    guard let error = setup.keyError else {
      return "A working key is saved in the login Keychain\(setup.keyLabel.map { " (\($0))" } ?? "")."
    }
    return error.code == .noKey ? "No key yet. Create one in PostHog, then paste it here." : error.message
  }

  /// What the field's last answer says, or nil before one.
  static func message(_ answer: SelfDrivingKeyResult?) -> String? {
    guard let answer else { return nil }
    if answer.saved { return "Saved the key." }
    return answer.setup.keyError?.message ?? "The key works. Press Save Key to replace the saved key."
  }
}

/// A searchable checkbox list of reviewers. A reviewer that the member list lacks shows as unknown and stays checked
/// until the user unchecks it.
struct SelfDrivingReviewerPicker: View {
  let rows: [SelfDrivingSetup.ReviewerRow]
  @Binding var selected: [String]
  @State private var search = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      TextField("Search", text: $search, prompt: Text("Search by name or email"))
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 4) {
          ForEach(rows.filter(matches)) { row in
            Toggle(isOn: binding(row.uuid)) { Self.label(row) }.toggleStyle(.checkbox)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.xSmall)
      }
      .frame(height: 140)
      .background(RoundedRectangle(cornerRadius: Radius.small).fill(.quaternary.opacity(0.5)))
      .overlay {
        if rows.isEmpty { Text("Add a key to list the reviewers").foregroundStyle(.secondary) }
      }
    }
  }

  private func matches(_ row: SelfDrivingSetup.ReviewerRow) -> Bool {
    let query = search.trimmingCharacters(in: .whitespaces)
    return query.isEmpty || [row.name, row.email, row.uuid].contains { $0.localizedCaseInsensitiveContains(query) }
  }

  private func binding(_ uuid: String) -> Binding<Bool> {
    Binding(
      get: { selected.contains { $0.caseInsensitiveCompare(uuid) == .orderedSame } },
      set: { selected = Self.toggled(selected, uuid, on: $0) })
  }

  /// The reviewers with `uuid` checked or unchecked. A check keeps the list's order and appends. UUIDs match without
  /// regard to case.
  static func toggled(_ reviewers: [String], _ uuid: String, on: Bool) -> [String] {
    let rest = reviewers.filter { $0.caseInsensitiveCompare(uuid) != .orderedSame }
    return on ? rest + [reviewers.first { $0.caseInsensitiveCompare(uuid) == .orderedSame } ?? uuid] : rest
  }

  @ViewBuilder
  private static func label(_ row: SelfDrivingSetup.ReviewerRow) -> some View {
    if row.unknown {
      Text("Unknown person (\(row.uuid))").foregroundStyle(.secondary)
    } else {
      HStack(spacing: Spacing.xSmall) {
        Text((row.name.isEmpty ? row.email : row.name) + (row.isKeyOwner ? " (you)" : ""))
        if !row.name.isEmpty { Text(row.email).foregroundStyle(.secondary) }
      }
    }
  }
}

/// The key field's checks. Only one runs at a time, because sbd runs overlapping checks at once and the slower save
/// would replace the newer key in the Keychain.
struct SelfDrivingKeyChecks: Equatable {
  /// The key that sbd is checking, or nil when no check runs.
  private(set) var running: String?
  /// The key that the user asked to save while the check ran, or nil.
  private(set) var saveQueued: String?

  /// Starts a check of `key`. It returns false while another check runs, and then a `save` of `key` waits for that
  /// check.
  mutating func start(_ key: String, save: Bool = false) -> Bool {
    guard running == nil else {
      if save { saveQueued = key }
      return false
    }
    running = key
    return true
  }

  /// Ends the running check. `current` is true when the field still holds the checked key, so the answer belongs to it.
  /// `saveQueued` is the key that the user asked to save during the check.
  mutating func end(current: String) -> (current: Bool, saveQueued: String?) {
    defer {
      running = nil
      saveQueued = nil
    }
    return (running == current, saveQueued)
  }
}
