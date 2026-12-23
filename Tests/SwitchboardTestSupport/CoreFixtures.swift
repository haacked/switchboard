import Foundation

/// Other test targets and scripts read this folder by its path too. Search for the path before you move it.
public let coreFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("SwitchboardCoreTests/Fixtures")
