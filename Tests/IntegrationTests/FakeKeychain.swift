import Foundation
import SwitchboardCore

/// A stub of /usr/bin/security for config.json's `argocd.security` and `extensions.security`, so no test reads or writes the login Keychain. Each
/// run appends its arguments to a log. With `-i` it reads one line from stdin, takes
/// `add-generic-password -U -s S -a A -w V`, and keeps V in a file named for S and A.
/// `find-generic-password -s S -a A -w` prints V, or exits 44 when there is none, as `security` does.
/// `delete-generic-password -s S` deletes one item of S, or exits 44 when there is none.
///
/// A line that `security -i` would split fails as the real one does: the stub prints the overflow to stderr as an
/// unknown command and exits 1. So a test that searches every output for a token finds a guard that lets a long line
/// through.
struct FakeKeychain {
  let path: String
  let folder: String

  init(in dir: String) throws {
    path = "\(dir)/argocd-security-stub"
    folder = "\(dir)/fake-keychain"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let script = #"""
      #!/bin/sh
      set -f
      dir='\#(folder)'
      printf '%s\n' "$*" >> "$dir/calls.log"
      case "$1" in
      -i)
        IFS= read -r line || exit 1
        if [ ${#line} -gt 4094 ]; then
          printf 'security: unknown command "%s"\n' "$(printf '%s' "$line" | cut -c4096-)" >&2
          exit 1
        fi
        set -- $line
        [ "$1" = add-generic-password ] || exit 1
        shift
        s=
        a=
        w=
        while [ $# -gt 0 ]; do
          case "$1" in
          -U) shift ;;
          -s) s=$2; shift 2 ;;
          -a) a=$2; shift 2 ;;
          -w) w=$2; shift 2 ;;
          *) exit 1 ;;
          esac
        done
        [ -n "$s" ] && [ -n "$a" ] && [ -n "$w" ] || exit 1
        [ -e "$dir/fail-writes" ] && exit 45
        printf '%s' "$w" > "$dir/item-$s-$a"
        printf '%s\n' "$w" >> "$dir/written.log"
        exit 0
        ;;
      find-generic-password)
        shift
        s=
        a=
        while [ $# -gt 0 ]; do
          case "$1" in
          -s) s=$2; shift 2 ;;
          -a) a=$2; shift 2 ;;
          -w) shift ;;
          *) exit 1 ;;
          esac
        done
        [ -e "$dir/fail-reads" ] && exit 45
        [ -f "$dir/item-$s-$a" ] || exit 44
        cat "$dir/item-$s-$a"
        printf '\n'
        exit 0
        ;;
      delete-generic-password)
        [ "$2" = -s ] || exit 1
        [ -e "$dir/fail-deletes" ] && exit 45
        set +f
        for item in "$dir/item-$3-"*; do
          [ -f "$item" ] || exit 44
          rm "$item"
          exit 0
        done
        exit 44
        ;;
      esac
      exit 1

      """#
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  /// The arguments of each run, one line per run.
  var calls: [String] { lines("calls.log") }

  /// Every value that a write stored, oldest first.
  var written: [String] { lines("written.log") }

  /// The item's value, or nil when there is none.
  func value(account: String, service: String = ArgoCD.keychainService) -> String? {
    try? String(contentsOfFile: "\(folder)/item-\(service)-\(account)", encoding: .utf8)
  }

  /// Stores an item as an earlier login would have.
  func store(_ value: String, account: String, service: String = ArgoCD.keychainService) throws {
    try value.write(toFile: "\(folder)/item-\(service)-\(account)", atomically: true, encoding: .utf8)
  }

  /// Makes every later write exit 45, as `security` does for a duplicate without `-U`.
  func failWrites() {
    FileManager.default.createFile(atPath: "\(folder)/fail-writes", contents: nil)
  }

  /// Makes every later deletion exit 45 and delete nothing.
  func failDeletes() {
    FileManager.default.createFile(atPath: "\(folder)/fail-deletes", contents: nil)
  }

  /// Makes every later read exit 45, as `security` does for a locked Keychain.
  func failReads() {
    FileManager.default.createFile(atPath: "\(folder)/fail-reads", contents: nil)
  }

  /// Ends `failWrites`, `failDeletes`, and `failReads`.
  func recover() {
    for name in ["fail-writes", "fail-deletes", "fail-reads"] {
      try? FileManager.default.removeItem(atPath: "\(folder)/\(name)")
    }
  }

  /// The accounts that hold an item of the service.
  func accounts(service: String) -> [String] {
    let prefix = "item-\(service)-"
    return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(prefix) }
      .map { String($0.dropFirst(prefix.count)) }.sorted()
  }

  private func lines(_ name: String) -> [String] {
    ((try? String(contentsOfFile: "\(folder)/\(name)", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
  }
}
