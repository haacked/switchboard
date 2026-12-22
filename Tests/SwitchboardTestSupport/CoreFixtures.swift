import Foundation

/// IntegrationTests, SwitchboardServiceTests, and bin/test-gui read this folder by its path too.
let coreFixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .appendingPathComponent("SwitchboardCoreTests/Fixtures")
