import SwiftUI
import SwitchboardCore

/// The texts of the Free Disk Space alert and the restore menu items.
enum ReclaimOffer {
  /// A work session on this Mac whose claude is stopped and whose files are in place. A session whose cleanup is
  /// ready offers Clean Up instead, which frees more.
  static func canReclaim(_ s: SessionSummary) -> Bool {
    s.kind == .work && s.host == nil && !s.live && s.reclaim == nil && s.removal == nil && !s.cwd.isEmpty
      && s.state != .notStarted && s.cleanup?.state != .ready && s.cleanup?.state != .removed
  }

  static let message =
    "sbd deletes the ignored files of the worktree that a tool makes again, such as node_modules, and keeps the checkout, .notes, and .env. Before claude next starts, it runs the repo's restore command from config.json, and messages wait until that ends. sbd refuses while a process uses the folder."

  static let restoreHelp = "Run the repo's restore command now, then start claude"
  static let skipHelp = "End the reclaim without the restore command, then start claude"
}

/// "Freed 7.2 GB" in a capsule while a reclaim holds the session, with what happens next as its help.
struct ReclaimedBadge: View {
  let reclaim: Reclaim

  var body: some View {
    Text(Self.title(reclaim))
      .capsuleBadge()
      .help(Self.help(reclaim))
      .accessibilityLabel("\(Self.title(reclaim)). \(Self.help(reclaim))")
  }

  static func title(_ reclaim: Reclaim) -> String {
    switch reclaim.state {
    case .reclaiming: "Freeing space"
    case .restoring: "Restoring"
    case .failed: "Restore failed"
    case .reclaimed:
      reclaim.freedBytes.map { "Freed \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" } ?? "Freed"
    }
  }

  static func help(_ reclaim: Reclaim) -> String {
    switch reclaim.state {
    case .reclaiming, .reclaimed:
      "sbd deleted this worktree's rebuildable files. They come back before claude next starts."
    case .restoring:
      reclaim.waitsForSlot
        ? "The restore waits for another restore to end. Claude starts after it."
        : "The repo's restore command runs. Claude starts when it ends."
    case .failed: "The restore failed: \(reclaim.failure ?? ""). Restore again, or start without restoring."
    }
  }
}
