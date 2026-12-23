import Foundation

/// A model prompt or guide that lives in `prompts/<name>.md` instead of in a Swift literal, so an edit to its
/// text needs no recompile. A file marks each value that code supplies with `{{key}}`.
public enum Prompt: String, CaseIterable, Sendable {
  case operatorRole = "operator"
  case operatorChat = "operator-chat"
  case managerGuide = "manager-guide"
  case chatGuide = "chat-guide"
  case skillClassifier = "skill-classifier"
  case mergeBrief = "merge-brief"
  case planBrief = "plan-brief"
  case quickAsk = "quick-ask"
  case explain
  case triageSummarizer = "triage-summarizer"
  case topupPick = "topup-pick"
  case operatorReplyGate = "operator-reply-gate"
  case operatorCIFailure = "operator-ci-failure"
  case sessionNamer = "session-namer"
  case planUpdates = "plan-updates"
  case triageCard = "triage-card"
  case slackThreads = "slack-threads"
  case slackSelf = "slack-self"
  case slackJudge = "slack-judge"

  public var fileName: String { rawValue + ".md" }

  /// The values that fill the file's placeholders. A file must name exactly these keys.
  var values: [String: String] {
    switch self {
    case .operatorRole:
      return ["managerOperatorName": Manager.operatorName]
    case .managerGuide:
      return [
        "childQuestionsGuidance": ChildQuestions.guidance, "sessionLinkGuidance": SessionLink.guidance,
        "managerOperatorName": Manager.operatorName, "eventSubscriptionsGuidance": EventSubscriptions.guidance,
        "mcpToolServerDefaultEventLimit": String(MCPToolServer.defaultEventLimit),
      ]
    case .chatGuide:
      return ["childQuestionsGuidance": ChildQuestions.guidance, "sessionLinkGuidance": SessionLink.guidance]
    case .operatorChat:
      return ["managerOperatorName": Manager.operatorName]
    case .skillClassifier, .mergeBrief, .planBrief, .quickAsk, .explain, .topupPick, .operatorReplyGate, .sessionNamer:
      return [:]
    case .triageSummarizer:
      return Self.triageLimits.merging(["triageSummarizerMaxDrafts": String(TriageSummarizer.maxDrafts)]) { $1 }
    case .operatorCIFailure:
      return ["ciFailureMaxMessage": String(OperatorJudge.CIFailure.maxMessage)]
    case .planUpdates:
      return ["planUpdatesCellLength": String(PlanUpdates.cellLength)]
    case .slackThreads, .slackJudge:
      return ["slackPollReadTool": SlackPoll.readTool]
    case .slackSelf:
      return ["slackPollProfileTool": SlackPoll.profileTool]
    case .triageCard:
      return Self.triageLimits.merging([
        "pendingDecisionDetailLength": String(PendingDecision.detailLength),
        "pauseReasonLimit": String(Pause.reasonLimit),
        "triageDraftsReplyToLength": String(TriageDrafts.replyToLength),
        "triageDraftsMaxDrafts": String(TriageDrafts.maxDrafts),
        "reviewCallsMaxCalls": String(MergeDetails.maxThreadDetails),
      ]) { $1 }
    }
  }

  /// The limits that both the summarizer's prompt and the card format quote.
  private static var triageLimits: [String: String] {
    [
      "triageTitleLength": String(Triage.titleLength), "triageCardLineLength": String(TriageCard.lineLength),
      "triageSummarizerMaxDecisions": String(TriageSummarizer.maxDecisions),
      "triageCardMaxOptions": String(TriageCard.maxOptions),
      "triageCardMaxCallouts": String(TriageCard.maxCallouts),
      "triageCardLabelLength": String(TriageCard.labelLength),
      "pendingDecisionHeaderLength": String(PendingDecision.headerLength),
      "pendingDecisionQuestionLength": String(PendingDecision.questionLength),
      "pendingDecisionContextLength": String(PendingDecision.contextLength),
      "pendingDecisionMinOptions": String(PendingDecision.minOptions),
      "pendingDecisionMaxOptions": String(PendingDecision.maxOptions),
    ]
  }
}

/// A review prompt that lives in `prompts/<name>.md` and that code fills each time it sends one, because its
/// values, such as the PR and its threads, change with each call. sbd adds the rules that it relies on after the
/// filled text, so a file holds only the part that a person may reword.
public enum ReviewPrompt: String, CaseIterable, Sendable {
  case evaluate = "review-evaluate"
  case address = "review-address"
  case addressFix = "review-address-fix"
  case addressDecline = "review-address-decline"
  case changesRequested = "review-changes-requested"
  case changesRequestedUnnamed = "review-changes-requested-unnamed"

  public var fileName: String { rawValue + ".md" }

  /// The keys that a file may name.
  public var keys: Set<String> {
    let pr: Set<String> = ["repo", "number", "url"]
    switch self {
    case .evaluate, .addressFix, .addressDecline: return pr.union(["threads"])
    case .address, .changesRequestedUnnamed: return pr
    case .changesRequested: return pr.union(["names"])
    }
  }

  /// The keys that a file must name. A thread list must reach the session, because each draft reply names its
  /// thread by the URL that the list gives.
  public var required: Set<String> { keys.intersection(["threads"]) }

  /// Whether the filled text is the whole message. sbd adds nothing after it, so a blank file would send an empty
  /// message.
  var isWholeMessage: Bool { self == .changesRequested || self == .changesRequestedUnnamed }

  /// The values of a prompt about PR `number` of `repo`. `threads` and `names` fill the keys of the prompts that
  /// name them.
  public static func values(
    repo: String, number: Int, url: String, threads: String? = nil, names: String? = nil
  ) -> [String: String] {
    var values = ["repo": repo, "number": String(number), "url": url]
    values["threads"] = threads
    values["names"] = names
    return values
  }

  /// Throws unless `text` is a file that sbd can send as this prompt.
  func check(_ text: String, file: String) throws {
    try PromptTemplate.check(text, keys: keys, required: required, file: file)
    if isWholeMessage && text.isBlank {
      throw PromptError(description: "\(file): it is empty, and it is the whole message")
    }
  }
}

public struct PromptError: Error, CustomStringConvertible, Equatable {
  public var description: String
}

/// Fills `{{key}}` placeholders. It fills in one pass, so a value that contains `{{` stays as it is.
enum PromptTemplate {
  static func placeholders(in text: String) -> [String] {
    var names: [String] = []
    var rest = Substring(text)
    while let open = rest.range(of: "{{") {
      let afterOpen = rest[open.upperBound...]
      guard let close = afterOpen.range(of: "}}") else { break }
      let name = String(afterOpen[..<close.lowerBound])
      if !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber }) { names.append(name) }
      rest = afterOpen[close.upperBound...]
    }
    return names
  }

  /// Throws unless the text names exactly the keys of `values`, and every `{{` opens a placeholder.
  static func fill(_ text: String, with values: [String: String], file: String) throws -> String {
    try check(text, keys: Set(values.keys), required: Set(values.keys), file: file)
    return substitute(text, with: values)
  }

  /// Throws unless every placeholder of the text is one of `keys`, the text names each of `required`, and every
  /// `{{` opens a placeholder.
  static func check(_ text: String, keys: Set<String>, required: Set<String>, file: String) throws {
    let found = placeholders(in: text)
    let names = Set(found)
    let missing = names.subtracting(keys).sorted()
    let unused = required.subtracting(names).sorted()
    var problems: [String] = []
    if !missing.isEmpty {
      problems.append("it names no value for \(missing.map { "{{\($0)}}" }.joined(separator: ", "))")
    }
    if !unused.isEmpty { problems.append("it never uses \(unused.map { "{{\($0)}}" }.joined(separator: ", "))") }
    if text.components(separatedBy: "{{").count - 1 != found.count {
      problems.append("it has a `{{` that is not a placeholder like {{name}}")
    }
    guard problems.isEmpty else { throw PromptError(description: "\(file): \(problems.joined(separator: "; "))") }
  }

  /// Fills each placeholder of a text that `check` passed. A placeholder without a value fills with nothing, so a
  /// caller's missing value can't stop sbd. `PromptLibrary.review` asserts that none is missing.
  static func substitute(_ text: String, with values: [String: String]) -> String {
    var out = ""
    var rest = Substring(text)
    while let open = rest.range(of: "{{") {
      out += rest[..<open.lowerBound]
      let afterOpen = rest[open.upperBound...]
      let close = afterOpen.range(of: "}}")!
      out += values[String(afterOpen[..<close.lowerBound])] ?? ""
      rest = afterOpen[close.upperBound...]
    }
    return out + rest
  }
}

/// Every prompt, read once. A `Prompt` is filled at once. A `ReviewPrompt` is checked at once and filled per call.
public struct PromptLibrary: Sendable {
  public let directory: URL
  let texts: [Prompt: String]
  let reviewTexts: [ReviewPrompt: String]
  /// What is wrong with the files in the overrides folder, one line each. A prompt whose override has a problem
  /// keeps its shipped text.
  public let problems: [String]

  /// Reads every prompt from `directory`. It throws, naming the file, when one is missing, unreadable, or
  /// does not name the placeholders that code fills. A file in `overrides` replaces the review prompt of the same
  /// name. A bad override never throws, because a user's file must not stop sbd. `problems` names it instead.
  public init(directory: URL, overrides: URL? = nil) throws {
    var texts: [Prompt: String] = [:]
    for prompt in Prompt.allCases {
      let url = directory.appendingPathComponent(prompt.fileName)
      texts[prompt] = try PromptTemplate.fill(Self.read(url), with: prompt.values, file: url.path)
    }
    var reviewTexts: [ReviewPrompt: String] = [:]
    for prompt in ReviewPrompt.allCases {
      let url = directory.appendingPathComponent(prompt.fileName)
      let text = try Self.read(url)
      try prompt.check(text, file: url.path)
      reviewTexts[prompt] = text
    }
    var problems: [String] = []
    if let overrides { Self.readOverrides(overrides, into: &reviewTexts, problems: &problems) }
    self.directory = directory
    self.texts = texts
    self.reviewTexts = reviewTexts
    self.problems = problems
  }

  /// Replaces each review prompt that `folder` holds a good file for. A folder that doesn't exist holds none.
  private static func readOverrides(
    _ folder: URL, into texts: inout [ReviewPrompt: String], problems: inout [String]
  ) {
    guard FileManager.default.fileExists(atPath: folder.path) else { return }
    let files: [String]
    do { files = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
      problems.append("can't read \(folder.path): \(error.localizedDescription)")
      return
    }
    // Finder leaves .DS_Store in a folder that it showed.
    for file in files.sorted() where !file.hasPrefix(".") {
      let url = folder.appendingPathComponent(file)
      guard let prompt = ReviewPrompt.allCases.first(where: { $0.fileName == file }) else {
        problems.append("\(url.path): no review prompt has this name, so sbd ignores the file")
        continue
      }
      do {
        let text = try read(url)
        try prompt.check(text, file: url.path)
        texts[prompt] = text
      } catch {
        problems.append("\(error). sbd sends the shipped text")
      }
    }
  }

  static func read(_ url: URL) throws -> String {
    var text: String
    do { text = try String(contentsOf: url, encoding: .utf8) } catch {
      throw PromptError(description: "can't read prompt \(url.path): \(error.localizedDescription)")
    }
    // An editor adds a newline at the end of a file. A prompt ends with its last character.
    if text.hasSuffix("\n") { text.removeLast() }
    return text
  }

  /// The review prompt filled with `values`, which must hold a value for each of the prompt's keys. The fill is
  /// one pass, so a value that holds `{{`, such as a thread author, stays as it is.
  public func review(_ prompt: ReviewPrompt, _ values: [String: String]) -> String {
    assert(prompt.keys.isSubset(of: values.keys), "\(prompt) needs a value for each of \(prompt.keys.sorted())")
    return PromptTemplate.substitute(reviewTexts[prompt]!, with: values)
  }
}

public enum Prompts {
  public static let folderName = "Prompts"

  private nonisolated(unsafe) static var current: PromptLibrary?
  private static let lock = NSLock()

  /// Where the prompt files are, in this order:
  /// 1. `SB_PROMPTS_DIR`, for a test or an edit that needs no build.
  /// 2. `Contents/Resources/Prompts` of the Switchboard app that holds `executable`.
  /// 3. `prompts` in the checkout that compiled this module, for a SwiftPM build.
  public static func folder(
    executable: URL = ownExecutable(), environment: [String: String] = ProcessInfo.processInfo.environment,
    sourceFile: String = #filePath
  ) -> URL {
    if let path = environment["SB_PROMPTS_DIR"], !path.isEmpty { return URL(fileURLWithPath: path) }
    if let app = AppBundle.containing(executable: executable) {
      return app.appendingPathComponent("Contents/Resources/\(folderName)")
    }
    var root = URL(fileURLWithPath: sourceFile)
    for _ in 0..<3 { root.deleteLastPathComponent() }
    return root.appendingPathComponent("prompts")
  }

  /// Reads every prompt and makes them the ones that `text` returns. sbd calls it at start, so a missing or
  /// broken file stops sbd with an error and never reaches a model. A bad file in `overrides` doesn't stop sbd.
  /// `problems` names it.
  @discardableResult
  public static func load(directory: URL = folder(), overrides: URL? = nil) throws -> PromptLibrary {
    let library = try PromptLibrary(directory: directory, overrides: overrides)
    lock.withLock { current = library }
    return library
  }

  /// The folder that the loaded prompts came from, or the one `load` would read.
  public static var folderInUse: URL {
    lock.withLock { current?.directory ?? folder() }
  }

  /// The prompt's text. A process that did not call `load` reads the files on first use. It exits when it
  /// can't, because a program can't run without its prompts.
  public static func text(_ prompt: Prompt) -> String {
    library.texts[prompt]!
  }

  /// The loaded prompts. A process that did not call `load` reads the files on first use, without overrides.
  public static var library: PromptLibrary {
    lock.withLock {
      if current == nil {
        do { current = try PromptLibrary(directory: folder()) } catch {
          FileHandle.standardError.write(Data("switchboard: \(error)\n".utf8))
          exit(EX_CONFIG)
        }
      }
      return current!
    }
  }
}
