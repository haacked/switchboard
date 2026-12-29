import Foundation
import SwitchboardCore
import SwitchboardService

// sbd: the Switchboard service. It keeps session state in $SB_HOME, runs the
// terminals, takes hook events from `sb hook`, and stops idle sessions.
// Usage: sbd [--home <folder>] [--check-prompts]

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("sbd: \(message)\n".utf8))
  exit(1)
}

var homePath: String?
var checkPrompts = false
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
  switch arg {
  case "--home": homePath = args.popFirst()
  case "--version":
    print("sbd \(Version.text)")
    exit(0)
  case "--check-prompts": checkPrompts = true
  default: fail("unknown argument \(arg). Usage: sbd [--home <folder>] [--check-prompts]")
  }
}

let home = Home(path: homePath)
let promptOverrides = URL(fileURLWithPath: home.prompts)

// A missing or broken prompt file stops sbd here, before it takes the lock or serves a client.
let prompts: PromptLibrary
do { prompts = try Prompts.load(overrides: promptOverrides) } catch {
  fail(checkPrompts ? "\(error)" : "\(error). Reinstall Switchboard with bin/install.")
}
if checkPrompts {
  // bin/bundle runs this on the finished app, so a bundle that lacks its prompts fails the build.
  guard prompts.problems.isEmpty else { fail(prompts.problems.joined(separator: "\nsbd: ")) }
  print("prompts ok: \(prompts.directory.path)")
  exit(0)
}
// sbd logs a broken override of the user's and sends the shipped text in its place.
for problem in prompts.problems { logLine(problem) }

do { try home.create() } catch { fail("can't create \(home.path): \(error)") }
// The lock lives as long as this process. O_CLOEXEC keeps the terminals that
// sbd starts from inheriting it, which would hold the lock after sbd exits.
let lockFile = open(home.lock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
if lockFile < 0 { fail("can't open \(home.lock): \(UnixSocket.errnoText())") }
if flock(lockFile, LOCK_EX | LOCK_NB) != 0 {
  if errno == EWOULDBLOCK { fail("another sbd already serves \(home.socket)") }
  fail("can't lock \(home.lock): \(UnixSocket.errnoText())")
}

// A claude without USER keeps its login in the keychain under the account "unknown", apart from the user's own login.
// The programs that sbd starts on this machine inherit this USER. The env of config.json can replace it.
if (ProcessInfo.processInfo.environment["USER"] ?? "").isEmpty { setenv("USER", NSUserName(), 1) }

// A client that disconnects mid-reply raises SIGPIPE, which would end sbd. A host's shim does that for most
// hooks, and the hosts' sockets take requests from the moment they listen.
signal(SIGPIPE, SIG_IGN)

let service: Service
let server: Server
do {
  service = try Service(home: home, sbPath: siblingExecutable("sb"), boxTools: BoxTools.real)
  let loadStart = Date()
  try service.load()
  logLine(String(format: "loaded the sessions in %.1f s", Date().timeIntervalSince(loadStart)))
  // The hosts' sockets listen before sbd's own, so a client that reaches sbd finds them.
  HostServer.start(service: service)
  server = try Server(service: service)
} catch {
  fail("\(error)")
}

var signals: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
  signal(sig, SIG_IGN)
  let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
  source.setEventHandler {
    unlink(home.socket)
    exit(0)
  }
  source.resume()
  signals.append(source)
}

server.run()
service.startPollers()
let ticker = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "sbd.tick"))
ticker.schedule(deadline: .now() + service.tickSeconds, repeating: service.tickSeconds)
ticker.setEventHandler { service.tick() }
ticker.resume()
logLine("sbd \(Version.text) serving \(home.socket)")
dispatchMain()
