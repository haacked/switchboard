import Foundation
import SwitchboardCore

/// The text that sbd and a host's `/bin/sh` exchange over one connection. Every function is pure.
enum RemoteShellProtocol {
  static let maxLineBytes = 256

  /// The `stat` that the host has. Both formats print `<bytes> <seconds>.<nanoseconds>`.
  enum StatFormat: String, Sendable {
    case gnu, bsd

    var arguments: [String] {
      switch self {
      case .gnu: return ["-c", "%s %.9Y"]
      case .bsd: return ["-f", "%z %Fm"]
      }
    }
  }

  struct Ready: Sendable {
    var stat: StatFormat
  }

  struct Header {
    var status: Int32
    var stdoutBytes: Int
    var stderrBytes: Int
  }

  /// The text that a host's shell must print before a ready line counts as the handshake.
  static func readyPrefix(token: String) -> String { "SB1 ready \(token) " }

  /// The functions that the host's shell needs, then the ready line. `token` is 32 hex digits.
  ///
  /// `sb_run` removes the files `$sb_d/i`, `$sb_d/o`, and `$sb_d/e` after it prints the answer, so
  /// each command opens files that no earlier command had open. A process that outlives its
  /// command keeps the removed files, and no later command reads what it writes or gives it
  /// input. The shell exits when it can't remove them.
  ///
  /// A timeout is a subshell that runs a `sleep` in the background and waits for it. When the
  /// `sleep` ends, the subshell ends the program. `sb_run` sends the subshell SIGTERM when the
  /// program ends in time. The subshell's trap then sends SIGKILL to the `sleep`, because ending a
  /// subshell does not end its child. A SIGTERM can arrive after the fork and before `sb_k` holds
  /// the pid, so the trap sets `sb_q` and the subshell checks it once `sb_k` is set. The `sleep`
  /// gets SIGKILL rather than SIGTERM, because a child that has not run exec yet still runs the
  /// subshell's trap. Only `sb_q` stops the subshell from ending the program. A `sleep` that
  /// fails, or that the host lacks, then ends the program at once instead of leaving it without a
  /// timeout. No process of the subshell waits on the shell, so once the subshell starts, it ends
  /// the program within the timeout and 2 s, also after the shell dies.
  ///
  /// The subshell creates `$sb_d/t` before it ends the program. It runs `true` rather than `:`
  /// for that, because a failed redirect on `:` ends a POSIX shell. The redirect fails when the
  /// EXIT trap has already removed `$sb_d`. A program that exits 0 on the signal, as a tmux
  /// client does, then still answers with 143, so a command that its timeout ended never reads as
  /// one that succeeded.
  ///
  /// Bash 5.1 to 5.3.9 on Linux run the EXIT trap in a subshell that gets SIGTERM before its first
  /// command, so the trap removes `$sb_d` only in the process whose pid is `$$`. Bash 3.2, dash,
  /// and busybox ash do not set `BASHPID` and do not have that bug. The trap uses `case` because the
  /// first simple command that it runs in that subshell reports status 127 whatever it did, so
  /// `[ ... ] || rm` would run the `rm`.
  ///
  /// `sb_emit` runs one `wc` on both files from inside `$sb_d`, so the words of its output are
  /// `<stdout bytes> o <stderr bytes> e <sum> total` whatever the folder's name holds.
  static func bootScript(token: String) -> String {
    #"""
    sb_d=$(mktemp -d "${TMPDIR:-/tmp}/sb-sh.XXXXXX") || exit 97
    trap 'case ${BASHPID:-$$} in $$) rm -rf "$sb_d" ;; esac' EXIT
    if sb_p=$(stat -c '%s %.9Y' -- / 2>/dev/null); then sb_s=gnu
    elif sb_p=$(stat -f '%z %Fm' -- / 2>/dev/null); then sb_s=bsd
    else sb_s=none; sb_p='0 0'; fi
    [ "$(printf aGk= | base64 -d 2>/dev/null)" = hi ] || sb_s=none
    sb_emit() {
      sb_n=$1; sb_x=$2
      set -- $(cd -- "$sb_d" >/dev/null && wc -c o e)
      sb_o=$((${1:-0})); sb_e=$((${3:-0}))
      printf 'SB1 %s %s %s %s\n' "$sb_n" "$sb_x" "$sb_o" "$sb_e"
      [ "$sb_o" -gt 0 ] && head -c "$sb_o" "$sb_d/o"
      [ "$sb_e" -gt 0 ] && head -c "$sb_e" "$sb_d/e"
      :
    }
    sb_run() {
      sb_n=$1; sb_t=$2; shift 2
      ( exec "$@" ) <"$sb_d/i" >"$sb_d/o" 2>"$sb_d/e" & sb_c=$!
      sb_w=
      if [ -n "$sb_t" ]; then
        (
          sb_k=; sb_q=
          trap 'sb_q=1; [ -z "$sb_k" ] || kill -KILL "$sb_k"' TERM
          sleep "$sb_t" & sb_k=$!
          [ -z "$sb_q" ] || kill -KILL "$sb_k"
          wait "$sb_k"
          [ -z "$sb_q" ] || exit
          trap - TERM
          true >"$sb_d/t"; kill -TERM "$sb_c"; sleep 2; kill -KILL "$sb_c"
        ) >/dev/null 2>&1 & sb_w=$!
      fi
      wait "$sb_c" 2>/dev/null; sb_x=$?
      if [ -n "$sb_w" ]; then
        kill "$sb_w" 2>/dev/null; wait "$sb_w" 2>/dev/null
        if [ -e "$sb_d/t" ]; then
          rm -f "$sb_d/t" || exit 97
          [ "$sb_x" -ne 0 ] || sb_x=143
        fi
      fi
      sb_emit "$sb_n" "$sb_x"
      rm -f "$sb_d/i" "$sb_d/o" "$sb_d/e" || exit 97
    }

    """# + "printf 'SB1 ready %s %s %s\\n' \(shellQuote(token)) \"$sb_s\" \"$sb_p\"\n"
  }

  private static func isEnvironmentName(_ name: String) -> Bool {
    func isLetter(_ b: UInt8) -> Bool {
      (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z")) || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
        || b == UInt8(ascii: "_")
    }
    guard let first = name.utf8.first, isLetter(first) else { return false }
    return name.utf8.allSatisfy { isLetter($0) || isDigit($0) }
  }

  private static func isDigit(_ b: UInt8) -> Bool { b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") }

  /// The block that runs one command. It refuses an empty program, a NUL in any word, an
  /// environment name that is not an identifier, and a timeout that is not finite and above 0.
  /// The shell would read each of those as something else.
  static func request(seq: Int, argv: [String], env: [String: String]?, input: Data?, timeout: Double?) throws
    -> Data
  {
    guard let executable = argv.first, !executable.isEmpty else {
      throw HostCommandInvalid(description: "a command needs a program to run")
    }
    var words = argv
    if let env {
      if let name = env.keys.first(where: { !isEnvironmentName($0) }) {
        throw HostCommandInvalid(
          description: "\(String(reflecting: name)) can't be the name of an environment variable")
      }
      words =
        ["/usr/bin/env", "-i"] + env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        + ["/bin/sh", "-c", #"exec "$0" "$@""#] + argv
    }
    guard !words.contains(where: { $0.utf8.contains(0) }) else {
      throw HostCommandInvalid(description: "a command for a host can't hold a NUL byte")
    }
    var seconds = ""
    if let timeout {
      guard timeout.isFinite, timeout > 0 else {
        throw HostCommandInvalid(description: "a timeout must be a number of seconds above 0")
      }
      seconds = String(format: "%.3f", max(1, (timeout * 1000).rounded()) / 1000)
    }
    let run = "sb_run \(seq) '\(seconds)' " + words.map(shellQuote).joined(separator: " ") + "\n"
    guard let input, !input.isEmpty else { return Data((": >\"$sb_d/i\"\n" + run).utf8) }
    let base64 = input.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
    return Data(
      ("if base64 -d >\"$sb_d/i\" <<'_SB_'\n\(base64)\n_SB_\nthen \(run)else printf 'SB1 %s x 0 0\\n' \(seq)\nfi\n")
        .utf8)
  }

  private static func wholeNumber(_ text: Substring) -> Int? {
    guard !text.isEmpty, text.utf8.allSatisfy(isDigit) else { return nil }
    return Int(text)
  }

  /// The answer's first line, without its newline. It throws for anything but
  /// `SB1 <seq> <status> <stdoutBytes> <stderrBytes>` with the sequence number that was sent.
  static func parseHeader(_ line: String, seq: Int) throws -> Header {
    let broken = APIError("the host's answer does not start with the header of command \(seq)")
    guard line.utf8.count <= maxLineBytes else { throw broken }
    let fields = line.utf8.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false).map { Substring($0) }
    guard fields.count == 5, fields[0].utf8.elementsEqual("SB1".utf8),
      fields[1].utf8.elementsEqual(String(seq).utf8)
    else { throw broken }
    if fields[2].utf8.elementsEqual("x".utf8) { throw APIError("the host could not decode the command's input") }
    guard let status = wholeNumber(fields[2]).flatMap({ Int32(exactly: $0) }), let stdoutBytes = wholeNumber(fields[3]),
      let stderrBytes = wholeNumber(fields[4])
    else { throw broken }
    return Header(status: status, stdoutBytes: stdoutBytes, stderrBytes: stderrBytes)
  }

  /// What follows `SB1 ready <token> ` on the ready line: `<gnu|bsd|none> <size> <mtime>`.
  static func parseReady(_ text: String) throws -> Ready {
    let fields = text.utf8.split(separator: UInt8(ascii: " "), maxSplits: 1, omittingEmptySubsequences: false).map {
      String(Substring($0))
    }
    if fields.first == "none" { throw APIError("the host has no stat or base64 that Switchboard can use") }
    guard fields.count == 2, let stat = StatFormat(rawValue: fields[0]), parseStat(fields[1]) != nil else {
      throw APIError("the host's stat printed text that Switchboard can't read: \(String(reflecting: text))")
    }
    return Ready(stat: stat)
  }

  /// `<bytes> <seconds>[.<fraction>]` with an optional newline at the end, as both stat formats print.
  static func parseStat(_ text: String) -> (size: UInt64, modified: Date)? {
    var bytes = Substring(text).utf8
    if bytes.last == UInt8(ascii: "\n") { bytes = bytes.dropLast() }
    let fields = bytes.split(separator: UInt8(ascii: " "), omittingEmptySubsequences: false)
    guard fields.count == 2, !fields[0].isEmpty, fields[0].allSatisfy(isDigit),
      let size = UInt64(Substring(fields[0]))
    else { return nil }
    let time = fields[1].split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
    guard time.count == 1 || time.count == 2, time.allSatisfy({ !$0.isEmpty && $0.allSatisfy(isDigit) }),
      let seconds = Double(Substring(fields[1])), seconds.isFinite
    else { return nil }
    return (size, Date(timeIntervalSince1970: seconds))
  }

  // The file scripts. Each is the argv of one command, and the path is an argv word.

  /// The status with which a file script answers no: the file is missing, is not of the kind that the script
  /// reads, or can't be read. No tool that a script runs exits with it, so a tool's own failure, a shell that
  /// can't run the script, and a timeout each give another status.
  static let noStatus: Int32 = 3

  private static func script(_ text: String, _ arguments: [String]) -> [String] {
    ["/bin/sh", "-c", text, "sb"] + arguments
  }

  /// A shell command that pipes `producer` into `consumer` and fails when either fails. A plain pipe reports only the
  /// status of `consumer`. The status of `producer` goes through fd 3, and the output of `consumer` through fd 4.
  static func pipe(_ producer: String, into consumer: String) -> String {
    #"{ exec 4>&1; s=$({ { \#(producer); echo $? >&3; } | \#(consumer) >&4; } 3>&1) && [ "$s" = 0 ]; }"#
  }

  private static func statArguments(_ format: StatFormat) -> String {
    format.arguments.map(shellQuote).joined(separator: " ")
  }

  /// It refuses anything but a regular file before it opens it, so a FIFO can't block the shell.
  /// `head -c 0` fails on macOS, so a count of 0 has its own branch. A shell ends with its own status when
  /// `exec` can't open the file, so the script checks that it can read the file first.
  ///
  /// With a count, the script ends with status 1 when `tail` or `head` fails. `tail` can fail after `head` printed every
  /// byte that the caller asked for, because `head` then closes the pipe. So that status is a failed read only when
  /// fewer bytes than the count came back. Without a count, `exec` lets the timeout's signal end `tail` itself.
  static func read(_ path: String, from offset: UInt64, count: Int?) -> [String] {
    let start = offset >= UInt64(Int64.max) ? Int64.max : Int64(offset) + 1
    return script(
      #"[ -f "$1" ] && [ -r "$1" ] || exit \#(noStatus); exec <"$1"; "#
        + #"if [ "$3" = all ]; then exec tail -c "+$2"; elif [ "$3" -ne 0 ]; then "#
        + pipe(#"tail -c "+$2""#, into: #"head -c "$3""#) + " || exit 1; fi",
      [path, String(start), count.map { String($0) } ?? "all"])
  }

  static func size(_ path: String, _ format: StatFormat) -> [String] {
    script(
      #"[ -f "$1" ] && [ -r "$1" ] || exit \#(noStatus); exec stat -L \#(statArguments(format)) -- "$1""#, [path])
  }

  static func exists(_ path: String) -> [String] { script(#"[ -e "$1" ] || exit \#(noStatus)"#, [path]) }

  static func isFolder(_ path: String) -> [String] { script(#"[ -d "$1" ] || exit \#(noStatus)"#, [path]) }

  static func modified(_ path: String, _ format: StatFormat) -> [String] {
    script(
      #"[ -e "$1" ] || [ -L "$1" ] || exit \#(noStatus); exec stat \#(statArguments(format)) -- "$1""#, [path])
  }

  /// Prints each name in the folder with a NUL after it.
  static func list(_ folder: String) -> [String] {
    script(
      #"cd -- "$1" 2>/dev/null || exit \#(noStatus); for f in * .*; do case $f in .|..) continue;; esac; "#
        + #"[ -e "$f" ] || [ -L "$f" ] || continue; printf '%s\0' "$f"; done"#,
      [folder])
  }

  /// Prints the path of `name` in the first folder of `parent` that holds it. It starts no program for a folder, so
  /// many folders cost little more than one.
  ///
  /// The script prints the path that it tested. It does not `cd` to the parent, because the shell resolves `..` after
  /// a link by the text of the path, and a `cd` to a relative path can print the folder when the host sets CDPATH.
  static func find(_ name: String, inFoldersOf parent: String) -> [String] {
    script(
      #"[ -d "$1" ] || exit \#(noStatus); "#
        + #"for f in "$1"/* "$1"/.*; do case $f in */.|*/..) continue;; esac; "#
        + #"[ -e "$f/$2" ] || continue; printf '%s' "$f/$2"; exit; done; exit \#(noStatus)"#,
      [parent, name])
  }

  static func createFolder(_ path: String) -> [String] { script(#"exec mkdir -p -- "$1""#, [path]) }

  static func signal(name: String, pid: Int) -> [String] { script(#"kill -s "$1" "$2""#, [name, String(pid)]) }
}
