import Testing

@testable import SwitchboardCore

/// The `reclaim.keep` that config.json starts with.
private let defaultKeep = [".notes", ".env", ".env.*", ".claude/settings.local.json"]

private func classify(_ path: String, keep: [String] = defaultKeep, rebuildable: Set<String> = []) -> IgnoredPath.Kind {
  IgnoredPath.classify(path, keep: keep, rebuildable: rebuildable)
}

@Suite struct IgnoredPathTests {
  // MARK: Keep

  /// git lists an ignored folder with a trailing slash and a file without one.
  @Test(arguments: [".notes/", ".notes"])
  func topLevelNotesIsKept(_ path: String) {
    #expect(classify(path) == .keep)
  }

  /// ruff-style caches make git list the files inside a folder, so a file inside a kept folder must stay kept.
  @Test(arguments: [".notes/go-state.md", ".notes/plans/a.md"])
  func fileInsideTopLevelNotesIsKept(_ path: String) {
    #expect(classify(path) == .keep)
  }

  #if os(macOS)
    /// git lists a name in its composed form on macOS. config.json can hold either form.
    @Test(arguments: ["caf\u{e9}", "cafe\u{301}"], ["caf\u{e9}", "cafe\u{301}"])
    func aKeepGlobMatchesEitherFormOfAnAccent(_ glob: String, _ name: String) {
      #expect(classify("\(name)/build/", keep: [glob]) == .keep)
    }
  #endif

  @Test(arguments: ["a/.notes/x", "a/.notes/", "pkg/.notes/plans/a.md"])
  func nestedNotesIsNotKept(_ path: String) {
    #expect(classify(path) != .keep)
  }

  /// BuildOutput counts top-level `.notes` as build output for `sb cleanup`. Reclaim drops that rule, so `.notes`
  /// that no keep glob covers must still never be deleted.
  @Test(arguments: [".notes/", ".notes/go-state.md", ".notes/plans/a.md"])
  func notesWithNoKeepGlobIsNotRebuildable(_ path: String) {
    #expect(classify(path, keep: []) != .rebuildable)
  }

  @Test(arguments: [".env", ".env.local", ".env.production", ".claude/settings.local.json"])
  func defaultKeepGlobsMatchTopLevelFiles(_ path: String) {
    #expect(classify(path) == .keep)
  }

  @Test func envLocalMatchesEnvStar() {
    #expect(classify(".env.local", keep: [".env.*"]) == .keep)
  }

  /// Keep globs match the whole path relative to the worktree root.
  @Test(arguments: ["frontend/.env", "frontend/.env.local", "a/.claude/settings.local.json"])
  func nestedFileThatMatchesOnlyByNameIsNotKept(_ path: String) {
    #expect(classify(path) != .keep)
  }

  @Test(arguments: [".envrc", ".environment", ".notes.md", ".notes-old/"])
  func lookalikeOfAKeepGlobIsNotKept(_ path: String) {
    #expect(classify(path) != .keep)
  }

  // MARK: Rebuildable

  @Test(arguments: ["node_modules/", "node_modules", "frontend/node_modules/", ".flox/cache/", "rust/target/"])
  func buildOutputIsRebuildable(_ path: String) {
    #expect(classify(path) == .rebuildable)
  }

  @Test(arguments: [".venv/", "pkg/__pycache__/", "pkg/c.pyc", ".ruff_cache/0.15.20/", ".pytest_cache/v/"])
  func otherToolOutputIsRebuildable(_ path: String) {
    #expect(classify(path) == .rebuildable)
  }

  @Test(arguments: [".scratch/", "web/.scratch/", ".scratch/a.bin"])
  func nameInTheReposRebuildableListIsRebuildable(_ path: String) {
    #expect(classify(path, rebuildable: [".scratch"]) == .rebuildable)
  }

  @Test func nameOutsideTheReposRebuildableListIsUnknown() {
    #expect(classify(".scratch/", rebuildable: []) == .unknown)
  }

  // MARK: Keep wins

  @Test func pathThatIsBothKeptAndRebuildableIsKept() {
    #expect(classify("node_modules/", keep: defaultKeep + ["node_modules"]) == .keep)
  }

  @Test func keptNameInTheReposRebuildableListIsKept() {
    #expect(classify(".env", rebuildable: [".env"]) == .keep)
  }

  /// `node_modules` is a tool folder, so BuildOutput counts it rebuildable wherever it sits.
  @Test(arguments: [".notes/node_modules/", ".notes/node_modules/x/index.js", ".notes/build/"])
  func buildOutputInsideAKeptFolderIsKept(_ path: String) {
    #expect(classify(path) == .keep)
  }

  @Test func keepGlobForANestedPathKeepsThatPath() {
    #expect(classify("web/node_modules/", keep: defaultKeep + ["web/node_modules"]) == .keep)
  }

  /// gitignore writes a folder with a trailing slash and anchors a path with a leading one.
  @Test(arguments: ["web/node_modules/", "/web/node_modules", "/web/node_modules/"])
  func keepGlobWithASlashAtEitherEndKeepsThatPath(_ glob: String) {
    #expect(classify("web/node_modules/", keep: defaultKeep + [glob]) == .keep)
  }

  @Test(arguments: [".venv/", "/.venv"])
  func topLevelKeepGlobWithASlashAtEitherEndKeepsThatFolder(_ glob: String) {
    #expect(classify(".venv/", keep: defaultKeep + [glob]) == .keep)
  }

  @Test func keepGlobWithATrailingSlashReachesIntoAFolder() {
    #expect(classify("build/", keep: defaultKeep + ["build/config.local/"]) == .keep)
  }

  @Test func keepGlobForANestedPathLeavesTheTopLevelNameRebuildable() {
    #expect(classify("node_modules/", keep: defaultKeep + ["web/node_modules"]) == .rebuildable)
  }

  /// git lists a wholly ignored folder as one path, so a folder that holds a kept file stays whole.
  @Test(arguments: ["build/", "web/build/", ".claude/"])
  func folderHoldingAKeepGlobsPathIsKept(_ path: String) {
    #expect(classify(path, keep: defaultKeep + ["build/config.local", "*/build/*.local"]) == .keep)
  }

  @Test func folderThatAKeepGlobDoesNotReachStaysRebuildable() {
    #expect(classify("frontend/build/", keep: defaultKeep + ["build/config.local"]) == .rebuildable)
  }

  // MARK: Unknown

  @Test(arguments: ["secrets.txt", ".idea/", "scratch.bin", "build/notes.txt", "my-node_modules/", "target.txt"])
  func otherIgnoredPathIsUnknown(_ path: String) {
    #expect(classify(path) == .unknown)
  }

  @Test func nestedNotesFileIsUnknown() {
    #expect(classify("a/.notes/x") == .unknown)
  }

  // MARK: sb cleanup keeps its rule

  @Test(arguments: [".notes/", ".notes/go-state.md"])
  func cleanupStillCountsTopLevelNotesAsBuildOutput(_ path: String) {
    #expect(BuildOutput.contains(path))
  }
}
