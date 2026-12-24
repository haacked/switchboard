import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `resumeUnfinished` in a session's summary, from which the app knows that sbd refuses to start claude until a resume.
@Suite struct DoneWorktreeSummaryTests {
  enum Shape: CaseIterable, Sendable {
    case plain, brokenOff, brokenOffAfterDone, folderBackBeforeAResume, filesWait, filesSettled
    case removedWithSavedFiles, filesWaitWithoutFolderOrRecord
    case movingAsideWithSavedFiles, releasingWithSavedFiles, setAside, setAsideWithSavedFiles

    var isUnfinished: Bool {
      ![.plain, .filesSettled, .removedWithSavedFiles].contains(self) && !isBeingRemoved && !isSetAside
    }
    /// sbd holds the folder, so it refuses a resume too.
    var isBeingRemoved: Bool { self == .movingAsideWithSavedFiles || self == .releasingWithSavedFiles }
    var isSetAside: Bool { self == .setAside || self == .setAsideWithSavedFiles }
    var hasFolder: Bool {
      self != .removedWithSavedFiles && self != .filesWaitWithoutFolderOrRecord && !isBeingRemoved && !isSetAside
    }
    var hasSavedFiles: Bool {
      ![.plain, .brokenOff, .brokenOffAfterDone, .folderBackBeforeAResume, .setAside].contains(self)
    }
    var state: DoneWorktree.State? {
      switch self {
      case .brokenOffAfterDone, .setAside, .setAsideWithSavedFiles: .kept
      case .folderBackBeforeAResume, .removedWithSavedFiles: .removed
      case .movingAsideWithSavedFiles: .movingAside
      case .releasingWithSavedFiles: .releasing
      default: nil
      }
    }
  }

  /// The summary's field and the refusal of an `open` must agree, or the app shows an error in place of Resume. After
  /// an ordinary removal, the state `removed` already says that a resume comes first, and nothing broke off.
  @Test(arguments: Shape.allCases)
  func theSummarySaysWhetherAResumeMustFinishFirst(_ shape: Shape) throws {
    try withService { service, home in
      let folder = "\(home.path)/worktree"
      if shape.hasFolder {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      }
      var s = session("s1", .work)
      s.cwd = folder
      s.repo = "\(home.path)/repo"
      s.started = true
      if shape == .brokenOff || shape == .brokenOffAfterDone { s.worktreeResuming = true }
      if shape == .filesSettled { s.savedFilesSettled = true }
      s.doneWorktree = shape.state.map {
        var record = DoneWorktree(marked: 1, notBefore: 1)
        record.state = $0
        return Box(record)
      }
      if shape.hasSavedFiles {
        try FileManager.default.createDirectory(atPath: home.savedFiles("s1"), withIntermediateDirectories: true)
        try "mine".write(toFile: "\(home.savedFiles("s1"))/.env", atomically: true, encoding: .utf8)
      }
      let aside = home.doneWorktreeFolder("s1")
      if shape.isSetAside || shape.isBeingRemoved {
        try FileManager.default.createDirectory(atPath: aside, withIntermediateDirectories: true)
      }

      let (summary, refusal) = try service.queue.sync {
        try service.addEntry(s)
        return (service.summary("s1"), service.unfinishedResumeRefusal(s))
      }

      #expect((summary.resumeUnfinished == true) == shape.isUnfinished)
      if shape != .removedWithSavedFiles, !shape.isBeingRemoved, !shape.isSetAside {
        #expect((summary.resumeUnfinished == true) == (refusal != nil))
      }
      #expect(summary.savedFilesFolder == (shape.hasSavedFiles ? home.savedWorktree("s1") : nil))
      #expect(summary.worktreeSetAside == (shape.isSetAside ? aside : nil))
      #expect(!summary.needsWorktreeResume || !(shape.isBeingRemoved || shape.isSetAside))
    }
  }

  /// sbd didn't make what is at the aside path then, so the session keeps its terminals.
  @Test func aFolderAtBothPathsIsNotSetAside() throws {
    try withService { service, home in
      var s = session("s1", .work)
      s.cwd = "\(home.path)/worktree"
      s.repo = "\(home.path)/repo"
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = .kept
      s.doneWorktree = Box(record)
      for folder in [s.cwd, home.doneWorktreeFolder("s1")] {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      }

      let summary = try service.queue.sync {
        try service.addEntry(s)
        return service.summary("s1")
      }

      #expect(summary.worktreeSetAside == nil)
      #expect(summary.hasTerminals)
    }
  }

  /// What is on the disk for a kept record, and whether its reason still holds. In a reason, `<cwd>`, `<aside>`, and
  /// `<saved>` stand for the session's folders.
  struct KeptCase: Sendable, CustomTestStringConvertible {
    var reason: String
    var folder = true
    var aside = false
    var files = false
    /// The reason in the summary, when it isn't `reason`.
    var shown: String?
    var testDescription: String { "\(reason), folder \(folder), aside \(aside), files \(files)" }
  }

  static let keptCases: [KeptCase] = {
    let place = "The folder's place is <cwd>, and sbd set it aside at <aside>."
    let files = " Files that sbd moved out of it are in <saved>."
    let changed = "<cwd> has uncommitted files (1)."
    let inUse = "processes still use the folder of <cwd>: 12 (open <aside>/a, <saved>/files/b)."
    let saved = "sbd still has files of <cwd> from an earlier removal in <saved>. Move or delete them."
    return [
      KeptCase(reason: changed, shown: changed),
      KeptCase(reason: changed, folder: false),
      KeptCase(reason: "a prompt came.", folder: false, shown: "a prompt came."),
      KeptCase(reason: "the branch moved. \(place)", folder: false, aside: true, shown: "the branch moved. \(place)"),
      KeptCase(
        reason: "something was at both paths. \(place)", aside: true, shown: "something was at both paths. \(place)"),
      KeptCase(reason: "the branch moved. \(place)"),
      KeptCase(reason: "the branch moved. \(place)", folder: false),
      KeptCase(reason: inUse, shown: inUse),
      KeptCase(reason: inUse, folder: false),
      KeptCase(
        reason: "the branch moved. \(place)\(files)", folder: false, aside: true, files: true,
        shown: "the branch moved. \(place)\(files)"),
      KeptCase(
        reason: "the branch moved. \(place)\(files)", folder: false, aside: true, shown: "the branch moved. \(place)"),
      KeptCase(reason: saved, files: true, shown: saved),
      KeptCase(reason: saved),
    ]
  }()

  /// The user can move each folder after sbd stored the reason, and `sb open` can start claude without a resume.
  @Test(arguments: keptCases)
  func aKeptReasonGoesOnceWhatItDescribesIsGone(_ c: KeptCase) throws {
    try withService { service, home in
      var s = session("s1", .work)
      s.cwd = "\(home.path)/worktree"
      s.repo = "\(home.path)/repo"
      let paths = ["<cwd>": s.cwd, "<aside>": home.doneWorktreeFolder("s1"), "<saved>": home.savedWorktree("s1")]
      let named = { (text: String) in paths.reduce(text) { $0.replacingOccurrences(of: $1.key, with: $1.value) } }
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = .kept
      record.reason = named(c.reason)
      s.doneWorktree = Box(record)
      for (folder, exists) in [
        (s.cwd, c.folder), (home.doneWorktreeFolder("s1"), c.aside), ("\(home.savedFiles("s1"))/config", c.files),
      ] where exists {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      }

      let summary = try service.queue.sync {
        try service.addEntry(s)
        return service.summary("s1")
      }

      #expect(summary.doneWorktree?.reason == c.shown.map(named))
      #expect(summary.doneWorktree?.state == .kept)
      if !c.folder, !c.aside {
        #expect(summary.needsWorktreeResume && !summary.hasTerminals)
      }
    }
  }

  @Test func theReasonOfAnUnfinishedResumeGoesOnceNoResumeIsUnfinished() throws {
    try withService { service, home in
      var s = session("s1", .work)
      s.cwd = "\(home.path)/worktree"
      s.repo = "\(home.path)/repo"
      s.worktreeResuming = true
      try FileManager.default.createDirectory(atPath: s.cwd, withIntermediateDirectories: true)
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = .kept
      record.reason = service.unfinishedResumeReason(s)
      s.doneWorktree = Box(record)

      let (before, after) = try service.queue.sync {
        try service.addEntry(s)
        let before = service.summary("s1")
        try service.update("s1") { $0.worktreeResuming = nil }
        return (before, service.summary("s1"))
      }

      #expect(before.doneWorktree?.reason == record.reason)
      #expect(after.doneWorktree?.reason == nil)
    }
  }

  /// A resume makes only a worktree again that sbd made.
  @Test func aGoneFolderThatSbdDidNotMakeOffersNoResume() throws {
    try withService { service, home in
      var s = session("s1", .work)
      s.cwd = "\(home.path)/worktree"
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = .kept
      s.doneWorktree = Box(record)

      let summary = try service.queue.sync {
        try service.addEntry(s)
        return service.summary("s1")
      }

      #expect(!summary.needsWorktreeResume)
    }
  }
}
