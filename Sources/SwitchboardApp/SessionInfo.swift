import SwiftUI
import SwitchboardCore

/// The facts about a session that the session header and a card's Details show.
struct SessionInfo {
  let session: SessionSummary

  struct Fact: Equatable {
    enum Kind: Hashable {
      case host, agent, account
      case repo, pr, head, stack, codeOwners, issue, item, branch, folder, commits

      /// Whether the fact says where the session works. Every other fact is about its PR, issue, or work item.
      var isPlace: Bool {
        switch self {
        case .repo, .branch, .folder, .commits: true
        case .host, .agent, .account, .pr, .head, .stack, .codeOwners, .issue, .item: false
        }
      }

      /// Whether the fact is about the PR before it, so no dot divides the two.
      var continuesPR: Bool {
        switch self {
        case .head, .stack, .codeOwners: true
        case .host, .agent, .account, .repo, .pr, .issue, .item, .branch, .folder, .commits: false
        }
      }
    }
    var kind: Kind
    var text: String
    var help: String
    var url: URL?
  }

  struct TitledPR {
    var label: Text
    var url: URL?
  }

  /// How the session runs: its host, whether its agent runs and in which permission mode, and its account.
  var runFacts: [Fact] {
    var facts: [Fact] = []
    if let host = HostBadge.shown(session) { facts.append(Fact(kind: .host, text: host.place, help: host.help)) }
    if session.runsClaude {
      let caption = SessionHeaderLine.caption(for: session)
      facts.append(Fact(kind: .agent, text: caption, help: caption))
    }
    if session.kind.offersAccountAndServers, let folder = session.account {
      facts.append(
        Fact(
          kind: .account, text: Account.name(ofFolder: folder), help: SessionAccountControl.help(session, moves: false))
      )
    }
    return facts
  }

  /// The repo, the PR, the issue, the work item, the branch, and the branch's commit counts, in that order. The folder
  /// shows in place of a missing branch, and names itself in the branch's help otherwise. A session without a folder,
  /// such as a docket row, shows none.
  var facts: [Fact] {
    var facts: [Fact] = []
    if let repo = RepoLabels.fullLabel(for: session) {
      facts.append(Fact(kind: .repo, text: RepoLabels.capped(repo), help: "Repo: \(repo)"))
    }
    facts += pullRequest
    if let issues = session.issues, !issues.isEmpty {
      facts.append(
        Fact(
          kind: .issue, text: IssueBadge.label(for: issues, prRepo: session.pr?.repo, prHost: session.pr?.gitlabHost),
          help: IssueBadge.tooltip(for: issues, prRepo: session.pr?.repo, prHost: session.pr?.gitlabHost)))
    }
    if let work = session.item?.value {
      let help = ["Work item \(work.id)", work.title].compactMap { $0 }.joined(separator: ": ")
      facts.append(Fact(kind: .item, text: work.id, help: help, url: work.url.flatMap { URL(httpsOnly: $0) }))
    }
    if let branch = session.branch {
      let folder = session.cwd.isEmpty ? "" : "\nFolder: \(session.cwd)"
      facts.append(Fact(kind: .branch, text: branch, help: "Branch: \(branch)\(folder)"))
      if let commits { facts.append(commits) }
    } else if !session.cwd.isEmpty {
      facts.append(Fact(kind: .folder, text: session.cwd, help: "Folder: \(session.cwd)"))
    }
    return facts
  }

  /// The PR, its branch when the folder is not on it, its place in its stack, and its code owners. A PR whose url
  /// is not https has no link, so it is left out. A docket row has the PR that docket reviews and ignores its `pr`, so
  /// one PR never shows beside another PR's stack or code owners.
  private var pullRequest: [Fact] {
    if let docket = session.docket {
      guard let url = docket.link else { return [] }
      let label = DocketRef(docket.pullRequest).map { "#\($0.number)" } ?? docket.pullRequest
      let title = docket.review?.title.flatMap { $0.isEmpty ? nil : $0 }
      let help = [docket.pullRequest, title].compactMap { $0 }.joined(separator: ": ")
      return [Fact(kind: .pr, text: label, help: help, url: url)]
    }
    guard let pr = session.pr, let url = pr.link else { return [] }
    var fact = Fact(kind: .pr, text: pr.line, help: "\(pr.repo): \(pr.title)", url: url)
    if let source = pr.source {
      fact.text += pr.sourceSuffix
      fact.help +=
        source == "events"
        ? "\nsbd learns of this PR's changes from GitHub Event Streams." : "\nsbd polls GitHub for this PR's changes."
    }
    var facts = [fact]
    if let head = pr.head, head != session.branch {
      let folder = session.branch.map { " This folder is on the branch \($0)." } ?? ""
      facts.append(Fact(kind: .head, text: "from \(head)", help: "The PR's branch is \(head).\(folder)"))
    }
    if let stack = session.stack {
      facts.append(Fact(kind: .stack, text: StackChip.text(for: stack), help: StackChip.help(for: stack)))
    }
    if let owners = pr.codeOwners {
      let label = CodeOwnerShield.label(for: owners)
      facts.append(Fact(kind: .codeOwners, text: label, help: label))
    }
    return facts
  }

  /// The commits ahead of the base as "↑1" and behind it as "↓3", leaving out a count of 0. Nil when both are 0.
  /// Without a count from the folder, an open PR's commit count stands for the commits ahead. A finished PR's count
  /// says nothing about the branch, which may have moved on.
  private var commits: Fact? {
    let ahead = session.divergence?.ahead ?? (session.pr?.state == .open ? session.pr?.commitCount : nil) ?? 0
    let behind = session.divergence?.behind ?? 0
    let text = [ahead > 0 ? "↑\(ahead)" : nil, behind > 0 ? "↓\(behind)" : nil].compactMap { $0 }
    guard !text.isEmpty else { return nil }
    let fact = { (help: String) in Fact(kind: .commits, text: text.joined(separator: " "), help: help) }
    guard let d = session.divergence else { return fact("\(commitCount(ahead)) on the PR") }
    let counts =
      switch (ahead > 0, behind > 0) {
      case (true, true): "\(commitCount(ahead)) ahead of \(d.base) and \(behind) behind it"
      case (true, false): "\(commitCount(ahead)) ahead of \(d.base)"
      default: "\(commitCount(behind)) behind \(d.base)"
      }
    return fact(counts + ", as of the folder's last fetch")
  }

  private func commitCount(_ n: Int) -> String { "\(n) \(n == 1 ? "commit" : "commits")" }

  /// The PR's status line and title. A PR whose url is not https has no link and leaves out its title.
  var titledPR: TitledPR? {
    guard let pr = session.pr else { return nil }
    guard let url = pr.link else { return TitledPR(label: Text(pr.line)) }
    // `Text` isolates the direction of an interpolated value. In a `String`, a right-to-left title reorders its words.
    return TitledPR(label: Text("\(pr.line): \(pr.title)"), url: url)
  }
}
