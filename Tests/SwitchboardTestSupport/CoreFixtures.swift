import Foundation

/// IntegrationTests reads this folder by its path too.
let coreFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("SwitchboardCoreTests/Fixtures")
