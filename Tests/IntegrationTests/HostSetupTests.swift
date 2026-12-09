import Foundation
import SwitchboardCore
import Testing

private let host = Instance.hogliHostName
private let workspace = "devbox-\(Instance.coderUser)"
private let defaultStart = ["devbox:start", "@\(Instance.coderUser)", "--region", "us-east-1"]

/// The checks that run on this Mac, in the order of the plan's D15, by the names that `sb host setup` and
/// `sb host doctor` give them.
private let macChecks = ["hogli", "coder", "coder-login"]
/// The checks that run over the link.
private let linkChecks = ["tmux", "git", "python3", "claude", "token", "shim", "signing-key"]
/// Every check of a shared hogli host, in order.
private let hogliChecks = macChecks + ["box"] + linkChecks

/// A public key that the box's git signs with and the box's agent lists.
private let signingKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHN3aXRjaGJvYXJkLXRlc3Qta2V5LW9ubHk tester@box"
/// A public key that the box's agent lists in place of `signingKey`.
private let otherKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG90aGVyLXN3aXRjaGJvYXJkLXRlc3Qta2V5LW9ubHk other@box"

/// `sb host setup` and `sb host doctor` run the checks of the plan's D15 for a host. Each prints one line per check
/// (its result, ok, fail, or skip, then its name and its detail), or `[{check, result, detail}]` with `--json`, and
/// exits 1 when a check fails. Doctor never opens a link and never starts a box. Setup starts a stopped box whatever
/// `autoStart` says, opens the link, installs tmux when it is missing, runs the automatic setup, and then runs the
/// doctor's checks.
@Suite(.blocking(timeLimit: .seconds(300))) struct HostSetupTests {
  // MARK: Fixtures

  private struct Check: Equatable, CustomStringConvertible {
    var check: String
    var result: String
    var detail: String
    var description: String { "\(result) \(check) \(detail)" }
  }

  /// Runs `sb host <verb> <host> --json` and returns its exit status and its checks.
  private func checks(_ sbd: Instance, _ verb: String, _ name: String = host) throws -> (status: Int32, checks: [Check])
  {
    let r = try sbd.run(["host", verb, name, "--json"], timeout: 120)
    let rows = try #require(JSON.parse(r.stdout)?.array, "\(text(r))")
    let checks = try rows.map { row in
      Check(
        check: try #require(row["check"]?.string, "\(row.text)"),
        result: try #require(row["result"]?.string, "\(row.text)"), detail: row["detail"]?.string ?? "")
    }
    return (r.status, checks)
  }

  private func check(_ checks: [Check], _ name: String) -> Check? { checks.first { $0.check == name } }

  /// A sbd with the shared hogli host on the box, where every check passes once the automatic setup ran: the
  /// connection carries a Claude token, the box's git signs with a key that the box's agent lists, and a login shell
  /// on the box finds the box's bin first. An empty `token` stands for a connection without one.
  private func healthyBox(
    box: JSON? = Instance.coderWorkspace("running"), host extra: [String: JSON] = [:], token: String = "test-token",
    startingSbd: Bool = true
  ) throws -> Instance {
    let sbd = try Instance.remoteHogli(box: box, host: extra, boxBin: true, startingSbd: false)
    sbd.sbdEnvironment["CLAUDE_CODE_OAUTH_TOKEN"] = token
    let path = "PATH='\(sbd.boxBin)':\"$PATH\"\nexport PATH\n"
    for profile in [".profile", ".zprofile"] {
      try path.write(toFile: "\(sbd.boxHome)/\(profile)", atomically: true, encoding: .utf8)
    }
    try "[user]\n\tsigningkey = \(signingKey)\n[gpg]\n\tformat = ssh\n".write(
      toFile: "\(sbd.boxHome)/.gitconfig", atomically: true, encoding: .utf8)
    try sbd.writeBoxProgram(
      "ssh-add",
      """
      #!/bin/sh
      [ "$1" = -L ] || exit 2
      echo '\(signingKey)'

      """)
    if startingSbd { try sbd.startSbd() }
    return sbd
  }

  /// A `sudo` on the box that logs its arguments and, for `-n apt-get install -y tmux`, installs tmux in the box's bin
  /// by linking the real one.
  private func installFakeSudo(_ sbd: Instance) throws {
    let tmux = try #require(findExecutable("tmux"))
    try sbd.writeBoxProgram(
      "sudo",
      """
      #!/bin/sh
      printf '%s\\n' "$*" >>'\(sudoLogFile(sbd))'
      if [ "$*" = "-n apt-get install -y tmux" ]; then
        ln -sf '\(tmux)' '\(sbd.boxBin)/tmux'
        exit 0
      fi
      echo 'sudo: a password is required' >&2
      exit 1

      """)
  }

  private func sudoLogFile(_ sbd: Instance) -> String { "\(sbd.home.path)/box-sudo.log" }

  private func sudoLog(_ sbd: Instance) -> [String] {
    ((try? String(contentsOfFile: sudoLogFile(sbd), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }

  /// Each regular file under the folder with its size and modification time, and every other entry by name.
  private func files(under folder: String) -> [String: String] {
    let names = FileManager.default.enumerator(atPath: folder)?.compactMap { $0 as? String } ?? []
    return Dictionary(
      uniqueKeysWithValues: names.map { name -> (String, String) in
        let attributes = (try? FileManager.default.attributesOfItem(atPath: "\(folder)/\(name)")) ?? [:]
        guard attributes[.type] as? FileAttributeType == .typeRegular else { return (name, "entry") }
        let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        return (name, "\(size) \(modified)")
      })
  }

  // MARK: Doctor

  @Test func doctorReportsEachCheck() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()

    let json = try checks(sbd, "doctor")
    let printed = try sbd.run(["host", "doctor", host], timeout: 120)
    let lines = printed.stdout.split(separator: "\n").map(fields)

    #expect(json.status == 0, "\(json.checks)")
    #expect(json.checks.map(\.check) == hogliChecks)
    #expect(json.checks.allSatisfy { $0.result == "ok" }, "\(json.checks)")
    #expect(printed.status == 0, "\(text(printed))")
    #expect(lines.map { $0.first ?? "" } == Array(repeating: "ok", count: hogliChecks.count), "\(printed.stdout)")
    #expect(lines.map { $0.count > 1 ? $0[1] : "" } == hogliChecks, "\(printed.stdout)")
  }

  @Test func doctorExits1WhenACheckFails() throws {
    let sbd = try healthyBox(token: "")
    _ = try sbd.stoppedSession()

    let printed = try sbd.run(["host", "doctor", host], timeout: 120)
    let lines = printed.stdout.split(separator: "\n").map(fields)

    #expect(printed.status == 1, "\(text(printed))")
    #expect(lines.first { $0.count > 1 && $0[1] == "token" }?.first == "fail", "\(printed.stdout)")
    let others = lines.filter { $0.count > 1 && $0[1] != "token" }
    #expect(others.count == hogliChecks.count - 1, "\(printed.stdout)")
    #expect(others.allSatisfy { $0.first == "ok" }, "\(printed.stdout)")
  }

  @Test func doctorOpensNoLinkAndWritesNothing() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()
    try sbd.sb("host", "disconnect", host)
    try sbd.waitForLink(host, .disconnected)
    let masters = sbd.sshStubMasters().count
    let before = files(under: sbd.boxSB)

    let json = try checks(sbd, "doctor")

    #expect(json.checks.map(\.check) == hogliChecks)
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(try sbd.hostLink() == .disconnected)
    #expect(!before.isEmpty)
    #expect(files(under: sbd.boxSB) == before)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func doctorSkipsBoxChecksWhenTheLinkIsClosed() throws {
    let sbd = try healthyBox()

    let json = try checks(sbd, "doctor")

    #expect(json.status == 0, "\(json.checks)")
    #expect(json.checks.map(\.check) == hogliChecks)
    #expect(json.checks.filter { macChecks.contains($0.check) }.allSatisfy { $0.result == "ok" }, "\(json.checks)")
    #expect(check(json.checks, "box")?.result == "ok", "\(json.checks)")
    #expect(check(json.checks, "box")?.detail.contains("running") == true, "\(json.checks)")
    #expect(json.checks.filter { linkChecks.contains($0.check) }.allSatisfy { $0.result == "skip" }, "\(json.checks)")
    #expect(json.checks.contains { $0.detail.contains("sb host setup") }, "\(json.checks)")
    #expect(sbd.sshStubMasters().isEmpty, "\(sbd.sshStubMasters())")
  }

  /// A stopped box with autoStart on: doctor reports it and leaves it stopped.
  @Test func doctorReportsAStoppedBox() throws {
    let sbd = try healthyBox(box: Instance.coderWorkspace("stopped", build: 2))

    let json = try checks(sbd, "doctor")
    try tick(sbd)

    #expect(check(json.checks, "box")?.detail.contains("stopped") == true, "\(json.checks)")
    #expect(json.checks.filter { linkChecks.contains($0.check) }.allSatisfy { $0.result == "skip" }, "\(json.checks)")
    #expect(sbd.hogliLog().isEmpty, "\(sbd.hogliLog())")
    #expect(sbd.coderStatus(workspace) == "stopped")
    #expect(sbd.sshStubMasters().isEmpty, "\(sbd.sshStubMasters())")
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
  }

  @Test func doctorReportsCoderLoginNeeded() throws {
    let sbd = try healthyBox()
    try sbd.setBoxTool("whoami.error", "error: You are not logged in. Try logging in using 'coder login <url>'.\n")

    let json = try checks(sbd, "doctor")

    let login = try #require(check(json.checks, "coder-login"), "\(json.checks)")
    #expect(json.status == 1)
    #expect(login.result == "fail")
    #expect(login.detail.contains("Tailscale"), "\(login.detail)")
    #expect(login.detail.contains("hogli devbox:setup"), "\(login.detail)")
    #expect(sbd.coderLog().contains(["whoami"]), "\(sbd.coderLog())")
  }

  @Test func doctorOnAPerSessionHostRunsOnlyTheMacChecks() throws {
    let sbd = try Instance(
      config: Instance.hostsConfig(["boxes": ["kind": "hogli", "layout": "perSession"]]))

    let json = try checks(sbd, "doctor", "boxes")

    #expect(json.status == 0, "\(json.checks)")
    #expect(json.checks.map(\.check) == macChecks)
    #expect(json.checks.allSatisfy { $0.result == "ok" }, "\(json.checks)")
    #expect(sbd.sshStubMasters().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func doctorOnAnSSHHostRunsOnlyTheLinkChecks() throws {
    let sbd = try Instance.remote()
    try sbd.connectHost()

    let json = try checks(sbd, "doctor", "mini")
    let printed = try sbd.run(["host", "doctor", "mini"], timeout: 120)
    let lines = printed.stdout.split(separator: "\n").map(fields)

    #expect(json.checks.map(\.check) == linkChecks, "\(json.checks)")
    #expect(lines.map { $0.count > 1 ? $0[1] : "" } == linkChecks, "\(printed.stdout)")
    #expect(sbd.coderLog().isEmpty, "\(sbd.coderLog())")
    #expect(sbd.hogliLog().isEmpty, "\(sbd.hogliLog())")
  }

  // MARK: Setup

  /// The host's `tmux` names a program that is missing until the box's `sudo` installs it.
  @Test func setupInstallsTmuxWithSudoAptWhenMissing() throws {
    let sbd = try healthyBox(startingSbd: false)
    let tmux = "\(sbd.boxBin)/tmux"
    try sbd.set("hosts", to: [host: Instance.hogliHost(workspace, ["tmux": .string(tmux)])])
    try installFakeSudo(sbd)
    try sbd.startSbd()

    let json = try checks(sbd, "setup")

    #expect(sudoLog(sbd) == ["-n apt-get install -y tmux"])
    #expect(FileManager.default.fileExists(atPath: tmux))
    #expect(check(json.checks, "tmux")?.result == "ok", "\(json.checks)")
    #expect(json.status == 0, "\(json.checks)")
  }

  /// Without tmux and without a password-free sudo, setup reports tmux as failed.
  @Test func setupReportsTmuxWhenSudoRefuses() throws {
    let sbd = try healthyBox(startingSbd: false)
    try sbd.set("hosts", to: [host: Instance.hogliHost(workspace, ["tmux": .string("\(sbd.boxBin)/tmux")])])
    try sbd.writeBoxProgram(
      "sudo",
      """
      #!/bin/sh
      echo 'sudo: a password is required' >&2
      exit 1

      """)
    try sbd.startSbd()

    let json = try checks(sbd, "setup")

    #expect(json.status == 1)
    #expect(check(json.checks, "tmux")?.result == "fail", "\(json.checks)")
  }

  @Test func setupWritesTheShimAndSettings() throws {
    let sbd = try healthyBox()
    let before = [sbd.boxShim, sbd.boxSettings].filter { FileManager.default.fileExists(atPath: $0) }

    let json = try checks(sbd, "setup")

    #expect(before.isEmpty, "\(before)")
    #expect(FileManager.default.fileExists(atPath: sbd.boxShim))
    #expect(FileManager.default.fileExists(atPath: sbd.boxSettings))
    #expect(check(json.checks, "shim")?.result == "ok", "\(json.checks)")
    #expect(json.status == 0, "\(json.checks)")
    #expect(try sbd.hostLink() == .connected)
  }

  @Test func setupStartsAStoppedBoxWithAutoStartFalse() throws {
    let sbd = try healthyBox(box: Instance.coderWorkspace("stopped", build: 2), host: ["autoStart": false])

    let json = try checks(sbd, "setup")

    #expect(json.status == 0, "\(json.checks)")
    #expect(sbd.hogliLog() == [defaultStart])
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(check(json.checks, "box")?.result == "ok", "\(json.checks)")
    #expect(try sbd.hostLink() == .connected)
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
  }

  /// Setup answers as soon as hogli's start fails. It does not wait until hogli's time limit passes.
  @Test func setupReportsAFailedBoxStart() throws {
    let sbd = try healthyBox(box: Instance.coderWorkspace("stopped", build: 2), host: ["autoStart": false])
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    let json = try checks(sbd, "setup")

    let tmux = try #require(check(json.checks, "tmux"), "\(json.checks)")
    #expect(json.status == 1, "\(json.checks)")
    #expect(tmux.result == "fail")
    #expect(tmux.detail.contains(Instance.capacityLine), "\(tmux.detail)")
    #expect(sbd.hogliLog() == [defaultStart])
  }

  /// Both commands print each check as an object of exactly `check`, `result`, and `detail`, and the text output
  /// gives the same results and names in the same order.
  @Test(arguments: ["setup", "doctor"])
  func setupAndDoctorJSON(verb: String) throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()

    let r = try sbd.run(["host", verb, host, "--json"], timeout: 120)
    let printed = try sbd.run(["host", verb, host], timeout: 120)

    let rows = try #require(JSON.parse(r.stdout)?.array, "\(text(r))")
    #expect(rows.allSatisfy { Set($0.object?.keys.map { $0 } ?? []) == ["check", "result", "detail"] }, "\(r.stdout)")
    let results = rows.map { $0["result"]?.string ?? "" }
    let names = rows.map { $0["check"]?.string ?? "" }
    #expect(results.allSatisfy { ["ok", "fail", "skip"].contains($0) }, "\(results)")
    #expect(names == hogliChecks)
    let lines = printed.stdout.split(separator: "\n").map(fields)
    #expect(lines.map { $0.first ?? "" } == results, "\(printed.stdout)")
    #expect(lines.map { $0.count > 1 ? $0[1] : "" } == names, "\(printed.stdout)")
  }

  @Test(arguments: ["setup", "doctor"])
  func setupAndDoctorRefuseAnUnknownHost(verb: String) throws {
    let sbd = try Instance.remoteHogli()

    let r = try sbd.run(["host", verb, "nope"], timeout: 60)

    #expect(r.status != 0)
    #expect(r.stderr.contains("nope"), "\(r.stderr)")
    #expect(!r.stderr.contains("unknown host command"), "\(r.stderr)")
    #expect(sbd.sshStubMasters().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func anUnknownHostCommandNamesSetupAndDoctor() throws {
    let sbd = try Instance(startingSbd: false)

    let r = try sbd.run("host", "frob", host)

    #expect(r.status != 0)
    #expect(r.stderr.contains("setup"), "\(r.stderr)")
    #expect(r.stderr.contains("doctor"), "\(r.stderr)")
  }

  /// A signing key that the box's agent lacks is a warning. Doctor prints it as failed and still exits 0.
  @Test func aSigningKeyThatTheAgentLacksIsAWarning() throws {
    let sbd = try healthyBox(startingSbd: false)
    try sbd.writeBoxProgram(
      "ssh-add",
      """
      #!/bin/sh
      [ "$1" = -L ] || exit 2
      echo '\(otherKey)'

      """)
    try sbd.startSbd()
    _ = try sbd.stoppedSession()

    let json = try checks(sbd, "doctor")
    let printed = try sbd.run(["host", "doctor", host], timeout: 120)

    let key = try #require(check(json.checks, "signing-key"), "\(json.checks)")
    #expect(key.result == "fail")
    #expect(key.detail.hasPrefix("warning:"), "\(key.detail)")
    #expect(key.detail.contains("does not hold user.signingkey"), "\(key.detail)")
    #expect(json.checks.filter { $0.check != "signing-key" }.allSatisfy { $0.result == "ok" }, "\(json.checks)")
    #expect(json.status == 0)
    #expect(printed.status == 0, "\(text(printed))")
    #expect(printed.stdout.split(separator: "\n").map(fields).contains { $0.prefix(2) == ["fail", "signing-key"] })
  }

  /// Setup writes the files again on a connection where it already ran, so it repairs a file that changed.
  @Test func setupRewritesAChangedSettingsFileOnTheSameConnection() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()
    let settings = try String(contentsOfFile: sbd.boxSettings, encoding: .utf8)
    let masters = sbd.sshStubMasters().count

    try "{}".write(toFile: sbd.boxSettings, atomically: true, encoding: .utf8)
    let doctor = try checks(sbd, "doctor")
    let setup = try checks(sbd, "setup")

    #expect(check(doctor.checks, "shim")?.result == "fail", "\(doctor.checks)")
    #expect(setup.status == 0, "\(setup.checks)")
    #expect(check(setup.checks, "shim")?.result == "ok", "\(setup.checks)")
    #expect(try String(contentsOfFile: sbd.boxSettings, encoding: .utf8) == settings)
    #expect(sbd.sshStubMasters().count == masters)
  }

  /// ssh's mux answers a forward that the master already holds and binds nothing. Setup on a connection where it
  /// already ran removes the socket file, so it cancels the forward first, and the box's `sb` still reaches sbd.
  @Test func setupAgainOnTheSameConnectionKeepsTheSocketForward() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()
    let masters = sbd.sshStubMasters().count

    let setup = try checks(sbd, "setup")
    let listed = try sbd.boxSb(["ls"])

    #expect(setup.status == 0, "\(setup.checks)")
    #expect(sbd.sshStubMasters().count == masters)
    #expect(listed.status == 0, "\(text(listed))")
  }

  /// Doctor fails a wrapper that is not executable and tells the user to run setup, so setup makes it executable.
  @Test func setupMakesAWrapperThatIsNotExecutableExecutable() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()
    let wrapper = "\(sbd.boxSB)/bin/sb"

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: wrapper)
    let setup = try checks(sbd, "setup")

    #expect(setup.status == 0, "\(setup.checks)")
    #expect(check(setup.checks, "shim")?.result == "ok", "\(setup.checks)")
    #expect(FileManager.default.isExecutableFile(atPath: wrapper))
  }

  /// A wrapper that is not executable can't run, so doctor reports it.
  @Test func doctorFailsAWrapperThatIsNotExecutable() throws {
    let sbd = try healthyBox()
    _ = try sbd.stoppedSession()

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: "\(sbd.boxSB)/bin/sb")
    let doctor = try checks(sbd, "doctor")

    let shim = try #require(check(doctor.checks, "shim"), "\(doctor.checks)")
    #expect(doctor.status == 1)
    #expect(shim.result == "fail")
    #expect(shim.detail.contains("not executable"), "\(shim.detail)")
  }

  /// hogli finds `devbox:start` in the hogli.yaml of its checkout, so a hogli outside any checkout fails the check.
  @Test func doctorFailsAHogliOutsideACheckout() throws {
    let sbd = try healthyBox(startingSbd: false)
    let outside = "\(sbd.home.path)/no-checkout/hogli"
    try FileManager.default.createDirectory(
      atPath: "\(sbd.home.path)/no-checkout", withIntermediateDirectories: true)
    try FileManager.default.copyItem(atPath: Instance.hogliStub, toPath: outside)
    try sbd.set("hogli", to: .string(outside))
    try sbd.startSbd()

    let doctor = try checks(sbd, "doctor")

    let hogli = try #require(check(doctor.checks, "hogli"), "\(doctor.checks)")
    #expect(hogli.result == "fail")
    #expect(hogli.detail.contains("holds hogli.yaml"), "\(hogli.detail)")
  }
}
