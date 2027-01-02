import AppKit
import SwiftUI
import SwitchboardCore

/// One opening of the New Session sheet. Each opening has a new id, so the sheet starts from a new form.
struct NewSessionRequest: Identifiable {
  let id = UUID()
  /// The id of the group that the sheet starts with.
  var group: String?
  /// The owner/name of the repository that the sheet starts with, as the Issues view's Edit the Prompt First sets it.
  var repo: String?
  var branch: String?
  var prompt: String?
  /// The issue that the session works on.
  var issue: IssueRef?
  /// True starts the session in manual mode, whatever the settings say, as for an issue that someone outside the
  /// team wrote.
  var manualMode = false
  /// The id of the Manager conversation that starts the new session, from its pane's New Task button.
  var parent: String?
}

/// The new session sheet: a repository, a branch for a new worktree, and an optional first prompt.
struct NewSessionView: View {
  final class Form: ObservableObject {
    @Published private(set) var repo: KnownRepo?
    /// The user chose `repo`, so a newer list does not replace it.
    private(set) var picked = false
    @Published var branch = ""
    @Published var name = ""
    @Published var prompt = ""
    @Published var planMode = false
    /// The folder of the chosen account, or empty for the active one.
    @Published var account = ""
    /// The id of the group that the session joins, or nil for none.
    @Published private(set) var group: String?
    /// The host that the session runs on, by its name in config.json, or nil for this Mac. Another host forgets
    /// `hostRepo`, so the sheet selects the request's repository there.
    @Published var host: String? {
      didSet { if host != oldValue { hostRepo = nil } }
    }
    /// The repository on `host` that the user picked, by its owner/name in the host's `repos`. A newer list of the
    /// host can give its folder to another repository, so the pick is not the folder.
    @Published var hostRepo: String?
    /// True from Start on a host until sbd answers.
    @Published private(set) var starting = false
    /// True once sbd refused this sheet's Start on a host.
    @Published private(set) var startRefused = false
    /// The host of the parent, or nil for this Mac. sbd refuses a request from this Mac that names no host under a
    /// parent on a host.
    private(set) var parentHost: String?
    /// The owner/name that the sheet starts with, which wins over the group's preferred repository.
    private let repoName: String?
    /// The issue that the session works on.
    let issue: IssueRef?
    let manualMode: Bool
    /// The id of the conversation that starts the session, or nil for none.
    let parent: String?
    /// The id of each request that the sheet sends, so a Start after a failed one can't make a second session.
    private let requestId = UUID().uuidString
    /// The last offer, which a group change selects from again.
    private var offered: (repos: [KnownRepo]?, sessions: [SessionSummary]) = (nil, [])

    convenience init(group: String? = nil, parent: String? = nil) {
      self.init(request: NewSessionRequest(group: group, parent: parent))
    }

    init(request: NewSessionRequest) {
      group = request.group
      parent = request.parent
      repoName = request.repo
      issue = request.issue
      manualMode = request.manualMode
      branch = request.branch ?? ""
      prompt = request.prompt ?? ""
    }

    func pick(_ repo: KnownRepo?) {
      self.repo = repo
      picked = true
    }

    /// Selects the repository that the request names, or else the one that `KnownRepos.preferred` names for the
    /// group, until the user picks one. A named repository with no known checkout selects none, so Start waits for
    /// the user's pick. The sheet first offers the list that the app kept from its last opening, then the
    /// list that sbd answers.
    func offer(_ repos: [KnownRepo]?, sessions: [SessionSummary] = []) {
      offered = (repos, sessions)
      guard !picked else { return }
      if let repoName {
        repo = repos?.first { Dependencies.sameRepo($0.name, repoName) }
      } else {
        repo = repos.flatMap { KnownRepos.preferred($0, group: group, sessions: sessions) }
      }
    }

    /// Starts the Run on choice on the parent's host, as sbd would.
    func startOn(parentHost: String?) {
      self.parentHost = parentHost
      host = parentHost
    }

    /// The hosts that the sheet offers: those that config.json describes without a problem.
    static func usable(_ hosts: [HostStatus]) -> [HostStatus] { hosts.filter { $0.problem == nil } }

    /// The chosen host, or nil for this Mac and while sbd hasn't listed it.
    private func chosenHost(_ hosts: [HostStatus]) -> HostStatus? { hosts.first { $0.name == host } }

    /// The checkouts of the chosen host, by owner/name.
    func hostRepos(_ hosts: [HostStatus]) -> [(name: String, path: String)] {
      let repos = chosenHost(hosts)?.repos ?? [:]
      return repos.sorted { $0.key < $1.key }.map { (name: $0.key, path: $0.value) }
    }

    /// The checkout that the sheet selects: the one of the repository that the user picked, else the one of the
    /// repository that the request names, else the one that the project's sessions use most. A picked or named
    /// repository that the host has no checkout of selects none, so Start waits for the user's pick.
    func hostSelection(_ hosts: [HostStatus]) -> (name: String, path: String)? {
      let repos = hostRepos(hosts)
      guard let named = hostRepo ?? repoName else { return preferred(repos) }
      // The host's `repos` can hold two keys that differ only in case.
      return repos.first { $0.name == named } ?? repos.first { Dependencies.sameRepo($0.name, named) }
    }

    /// The checkout whose repository the most work sessions of the chosen group use, as `KnownRepos.preferred` picks
    /// on this Mac. A tie, a group with no session in these repositories, and no group give the first.
    private func preferred(_ repos: [(name: String, path: String)]) -> (name: String, path: String)? {
      guard let group else { return repos.first }
      var counts: [String: Int] = [:]
      for s in offered.sessions where s.group == group && s.kind == .work {
        if let repository = s.repository { counts[repository.lowercased(), default: 0] += 1 }
      }
      // `max(by:)` keeps the first of equal elements.
      return repos.max { counts[$0.name.lowercased(), default: 0] < counts[$1.name.lowercased(), default: 0] }
    }

    /// The folder of `hostSelection`.
    func hostCheckout(_ hosts: [HostStatus]) -> String? { hostSelection(hosts)?.path }

    /// A shared host's checkout as sbd's `new` takes it: absolute, or below `~`. `sb spawn` resolves a relative
    /// `repos` folder in the host's home, so this puts it below `~`.
    static func hostFolder(_ checkout: String) -> String {
      checkout.hasPrefix("/") || checkout.hasPrefix("~") ? checkout : "~/\(checkout)"
    }

    /// Whether the chosen host gives each session its own devbox, whose name comes from the branch.
    func perSession(_ hosts: [HostStatus]) -> Bool {
      chosenHost(hosts)?.layout == HostLayout.perSession.rawValue
    }

    /// Why Start can't send a session to the chosen host, or nil when it can or the session runs on this Mac. A
    /// session on a host runs Claude under the host's login, so sbd refuses it in a project of a Codex account.
    func hostRefusal(_ hosts: [HostStatus], accounts: [AccountInfo] = [], groups: [GroupSummary] = []) -> String? {
      guard let host else { return nil }
      guard chosenHost(hosts) != nil else { return "Switchboard is reading the hosts…" }
      if let folder = groupAccount(groups), AccountInfo.agent(ofFolder: folder, in: accounts) == .codex {
        return
          "This project runs its sessions under the Codex account \(Account.name(ofFolder: folder)), and a session on \(host) runs Claude. Pick another project."
      }
      if hostRepos(hosts).isEmpty { return "\(host) names no repos. Add its checkouts under repos in config.json." }
      if let named = hostRepo ?? repoName, hostCheckout(hosts) == nil {
        return "\(host) has no checkout of \(named). Pick a repository."
      }
      if perSession(hosts) && branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return "\(host) gives each session its own devbox, named from the branch, so enter a branch."
      }
      return nil
    }

    func choose(group: String?) {
      self.group = group
      offer(offered.repos, sessions: offered.sessions)
    }

    /// The account folder of the chosen group, or nil when it names none.
    func groupAccount(_ groups: [GroupSummary]) -> String? {
      groups.first { $0.id == group }?.account
    }

    /// Why Start can't send manual or plan mode, or nil when it can. sbd runs the session under the group's account,
    /// else the chosen one, else the parent's, else the active one, which is a Claude account. sbd can't confirm that
    /// Codex asks before it acts, and no flag starts Codex in plan mode, so it refuses both modes on a Codex account.
    func codexModeRefusal(accounts: [AccountInfo], groups: [GroupSummary], parent: SessionSummary?) -> String? {
      let chosen = account.trimmingCharacters(in: .whitespacesAndNewlines)
      guard manualMode || planMode, host == nil,
        let folder = groupAccount(groups) ?? (chosen.isEmpty ? nil : chosen) ?? parent?.account,
        AccountInfo.agent(ofFolder: folder, in: accounts) == .codex
      else { return nil }
      let name = Account.name(ofFolder: folder)
      return manualMode
        ? "\(name) is a Codex account, and Switchboard can't confirm that Codex asks before it acts. Pick a Claude account, or a project that runs under one."
        : "Codex has no plan mode, so a session on \(name) can't start in it."
    }

    /// What Start sends, or nil before a repository is chosen or while `hostRefusal` refuses. The branch goes with a
    /// worktree, or to a perSession host, where it names the session's devbox. A group with an account gets no
    /// account, because sbd refuses one that differs from the group's.
    ///
    /// A session on a host gets no account, because it runs under the host's Claude login. On a perSession host it
    /// runs in its own devbox's checkout on the branch, so it gets no worktree, and sbd takes its folder only as
    /// the host's `repos` type it. A session on this Mac whose parent runs on a host names this Mac, because sbd
    /// refuses a request from this Mac that names no host there.
    func request(
      worktree: Bool, groups: [GroupSummary], hosts: [HostStatus] = [], accounts: [AccountInfo] = []
    ) -> NewSession? {
      func optional(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
      }
      let path: String
      var onOwnBox = false
      var sentAccount: String?
      let sessionHost: String?
      if let host {
        guard hostRefusal(hosts, accounts: accounts, groups: groups) == nil, let checkout = hostCheckout(hosts) else {
          return nil
        }
        onOwnBox = perSession(hosts)
        path = onOwnBox ? checkout : Self.hostFolder(checkout)
        sessionHost = host
      } else {
        guard let repo else { return nil }
        path = repo.path
        sentAccount = groupAccount(groups) == nil ? optional(account) : nil
        sessionHost = parentHost == nil ? nil : SessionHost.local
      }
      return NewSession(
        path: path, branch: worktree || onOwnBox ? optional(branch) : nil, name: optional(name),
        worktree: onOwnBox ? nil : worktree,
        prompt: optional(prompt), parent: parent, account: sentAccount, group: group, planMode: planMode ? true : nil,
        manualMode: manualMode ? true : nil, host: sessionHost, issue: issue,
        requestId: requestId)
    }

    /// Sends `request` through `create`, whose callback takes whether sbd made the session. A session on this Mac
    /// closes the sheet at once. sbd refuses a session on a stopped box while it starts the box, so a session on a
    /// host closes the sheet only once sbd made it, and a refusal keeps the form for the next Start.
    func start(
      _ request: NewSession, create: (NewSession, @escaping (Bool) -> Void) -> Void, close: @escaping () -> Void
    ) {
      guard SessionHost.namesRemote(request.host) else {
        create(request) { _ in }
        close()
        return
      }
      starting = true
      create(request) { made in
        self.starting = false
        self.startRefused = !made
        if made { close() }
      }
    }
  }

  @EnvironmentObject var model: BoardModel
  @Environment(\.dismiss) private var dismiss
  static let createWorktreeKey = "createWorktree"
  /// The user's last choice of the toggle, which a later sheet starts from.
  @AppStorage(Self.createWorktreeKey) private var createWorktree = false
  @StateObject private var form: Form
  /// This sheet's toggle. A request that names a branch starts with it on and leaves the saved choice alone.
  @State private var worktree: Bool

  init(request: NewSessionRequest) {
    _form = StateObject(wrappedValue: Form(request: request))
    _worktree = State(initialValue: request.branch != nil || UserDefaults.standard.bool(forKey: Self.createWorktreeKey))
  }

  var body: some View {
    let parentSession = form.parent.flatMap(model.summary)
    let hosts = Form.usable(model.hosts)
    let codexModeRefusal = form.codexModeRefusal(accounts: model.accounts, groups: model.groups, parent: parentSession)
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text("New Session").font(TypeScale.name.font)
        if let parentSession { Text("Started by \(parentSession.name)").secondaryText() }
      }
      SwiftUI.Form {
        let perSession = form.perSession(hosts)
        if !hosts.isEmpty || form.host != nil {
          Picker("Run on", selection: $form.host) {
            Text("This Mac").tag(String?.none)
            ForEach(hosts, id: \.name) { Text($0.name).tag(Optional($0.name)) }
          }
          .help("Run the session's claude and shell on this Mac or on a host from config.json")
        }
        if form.host != nil {
          let repos = form.hostRepos(hosts)
          if !repos.isEmpty {
            Picker(
              "Repository", selection: Binding(get: { form.hostSelection(hosts)?.name }, set: { form.hostRepo = $0 })
            ) {
              ForEach(repos, id: \.name) { Text($0.name).tag(Optional($0.name)) }
            }
          }
        } else {
          LabeledContent("Repository") {
            RepoPicker(selection: Binding(get: { form.repo }, set: { form.pick($0) }))
          }
        }
        if perSession {
          TextField("Branch", text: $form.branch, prompt: Text("required: names the session's devbox"))
        } else {
          worktreeFields
        }
        TextField("Name", text: $form.name, prompt: Text("optional: the branch or folder name"))
        if !model.groups.isEmpty || form.group != nil {
          Picker("Project", selection: Binding(get: { form.group }, set: { form.choose(group: $0) })) {
            Text(BoardRows.ungroupedTitle).tag(String?.none)
            ForEach(model.groups) { Text($0.name).tag(Optional($0.id)) }
          }
        }
        // A session on a host runs under the host's Claude login, so the sheet offers no account for it.
        if form.host == nil, let account = form.groupAccount(model.groups) {
          Text(GroupAccountMenu.label(account, accounts: model.accounts, usage: model.usage))
            .help("This project runs its sessions under this account")
        } else if form.host == nil, model.accounts.count > 1 {
          Picker("Account", selection: $form.account) {
            Text(Self.defaultAccountLabel(parent: parentSession, active: model.activeAccount)).tag("")
            ForEach(model.accounts) { Text($0.name).tag($0.folder) }
          }
        }
        Toggle("Start in plan mode", isOn: $form.planMode)
          .help("Claude writes a plan and waits for your approval before it edits a file")
          .clickAnchor("new-session-plan-mode")
        if let codexModeRefusal {
          Text(codexModeRefusal).secondaryCaption()
        }
        if let hostRefusal = form.hostRefusal(hosts, accounts: model.accounts, groups: model.groups) {
          Text(hostRefusal).secondaryCaption()
        }
        if form.startRefused, let error = model.actionError {
          Text(error).secondaryCaption().textSelection(.enabled)
          Text("Pressing Start again in this sheet doesn't make a second session.").secondaryCaption()
        }
        if form.manualMode {
          Text("Starts in manual mode, because someone outside your team wrote the issue.")
            .secondaryCaption()
        }
        VStack(alignment: .leading) {
          Text("First prompt")
          TextEditor(text: $form.prompt)
            .font(TypeScale.body.font.monospaced())
            .frame(minHeight: 120)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.separator))
        }
      }
      // The request that sbd holds has the fields as they were at Start, so a later edit would be lost.
      .disabled(form.starting)
      HStack {
        Spacer()
        // sbd goes on with a Start that it got, so the sheet can't cancel one.
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
          .disabled(form.starting)
        let request = form.request(
          worktree: worktree, groups: model.groups, hosts: hosts, accounts: model.accounts)
        if form.starting { ProgressView().controlSize(.small) }
        Button("Start") {
          if let request {
            form.start(request, create: { model.create($0, done: $1) }, close: { dismiss() })
          } else {
            dismiss()
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(request == nil || codexModeRefusal != nil || form.starting)
        .clickAnchor("new-session-start")
      }
    }
    .padding(20)
    .frame(width: 560)
    .onAppear {
      form.startOn(parentHost: parentSession?.host)
      form.offer(model.knownRepos, sessions: model.allSessions)
      model.loadRepos()
      model.loadHosts()
    }
    .onChange(of: model.knownRepos) { form.offer(model.knownRepos, sessions: model.allSessions) }
  }

  /// The worktree toggle, and the branch field while it is on.
  @ViewBuilder private var worktreeFields: some View {
    Toggle(
      "Create a worktree",
      isOn: Binding(
        get: { worktree },
        set: {
          worktree = $0
          createWorktree = $0
        })
    )
    .help("Start in a new worktree of the repository")
    if worktree {
      TextField("Branch", text: $form.branch, prompt: Text("optional: made from the name when blank"))
    }
  }

  /// sbd runs a session that names no account under its parent's account, or else under the active one.
  static func defaultAccountLabel(parent: SessionSummary?, active: AccountInfo?) -> String {
    guard let parent else { return "Active (\(active?.name ?? "default"))" }
    guard let account = parent.account else { return "Same as \(parent.name)" }
    return "Same as \(parent.name) (\(Account.name(ofFolder: account)))"
  }
}

/// Asks for the folder of a session whose report or item names no repository, or returns nil when the user cancels.
@MainActor
func chooseCheckout() -> String? { chooseFolder(message: "Choose the folder to start the session in") }

/// Asks for a folder, or returns nil when the user cancels.
@MainActor
func chooseFolder(message: String? = nil, at start: String? = nil) -> String? {
  let panel = NSOpenPanel()
  panel.canChooseDirectories = true
  panel.canChooseFiles = false
  if let message { panel.message = message }
  if let start { panel.directoryURL = URL(fileURLWithPath: start.expandingTilde) }
  return panel.runModal() == .OK ? panel.url?.path : nil
}
