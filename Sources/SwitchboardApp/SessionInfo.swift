import SwiftUI
import SwitchboardCore

/// The facts about a session that the session header, the Inbox detail's bar, and a card's Details show.
struct SessionInfo {
  let session: SessionSummary

  struct Fact: Equatable {
    enum Kind: Hashable { case repo, pr, issue, item, branch, folder, commits }
    var kind: Kind
    var text: String
    var help: String
    var url: URL?
  }

  /// A PR as its number alone, with the rest in its help.
  struct PRNumber: Equatable {
    /// The PR number, such as "#4812".
    var label: String
    /// The PR's status, title, and head branch, which the label leaves out.
    var help: String
    var status = ""
    var url: URL
    var owners: CodeOwnerStatus?
    /// The PR's branch when the folder is on another branch.
    var head: String?
  }

  struct TitledPR {
    var label: Text
    var url: URL?
  }

  /// The repo, the PR, the issue, the work item, the branch, and the branch's commit counts, in that order. The folder
  /// shows in place of a missing branch, and names itself in the branch's help otherwise. A PR whose url is not https
  /// has no link, so it is left out.
  var facts: [Fact] {
    var facts: [Fact] = []
    if let repo = RepoLabels.label(for: session) {
      facts.append(Fact(kind: .repo, text: repo, help: "The repo this session works in"))
    }
    if let pr = session.pr, let url = pr.link {
      var fact = Fact(kind: .pr, text: pr.line, help: "\(pr.repo): \(pr.title)", url: url)
      if let source = pr.source {
        fact.text += pr.sourceSuffix
        fact.help +=
          source == "events"
          ? "\nsbd learns of this PR's changes from GitHub Event Streams." : "\nsbd polls GitHub for this PR's changes."
      }
      facts.append(fact)
    }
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
      facts.append(Fact(kind: .branch, text: branch, help: "Folder: \(session.cwd)"))
      if let commits { facts.append(commits) }
    } else {
      facts.append(Fact(kind: .folder, text: session.cwd, help: "The session's folder"))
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

  /// The PR's number, with the code owners of that PR. A docket row has the PR that docket reviews and ignores its
  /// `pr`, so one PR's number never shows beside another PR's code owners.
  var prNumber: PRNumber? {
    if let docket = session.docket {
      guard let url = docket.link else { return nil }
      let label = DocketRef(docket.pullRequest).map { "#\($0.number)" } ?? docket.pullRequest
      let title = docket.review?.title.flatMap { $0.isEmpty ? nil : $0 }
      return PRNumber(
        label: label, help: [docket.pullRequest, title].compactMap { $0 }.joined(separator: ": "), url: url)
    }
    guard let pr = session.pr, let url = pr.link else { return nil }
    let head = pr.otherBranch(than: session.branch)
    var help = pr.line
    if !pr.title.isEmpty { help += " · \(pr.repo): \(pr.title)" }
    if let prBranch = pr.head, !prBranch.isEmpty { help += ". The PR's branch is \(prBranch)." }
    if head != nil { help += " This folder is on \(session.branch ?? "another branch")." }
    return PRNumber(
      label: pr.numberLabel, help: help, status: pr.status.rawValue, url: url, owners: pr.codeOwners, head: head)
  }

  /// The PR's status line and title. A PR whose url is not https has no link and leaves out its title.
  var titledPR: TitledPR? {
    guard let pr = session.pr else { return nil }
    guard let url = pr.link else { return TitledPR(label: Text(pr.line)) }
    // `Text` isolates the direction of an interpolated value. In a `String`, a right-to-left title reorders its words.
    return TitledPR(label: Text("\(pr.line): \(pr.title)"), url: url)
  }
}
