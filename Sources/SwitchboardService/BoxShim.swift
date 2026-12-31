import Foundation
import SwitchboardCore

/// What sbd writes on a host for the claudes there: the shim at `~/.sb/bin/sb-shim`, the hook settings at
/// `~/.sb/claude-settings.json`, and the `sb` wrapper at `~/.sb/bin/sb`.
enum BoxShim {
  /// The shim, a Python 3 script. `sb-shim hook` reads a hook payload on stdin, appends the event to
  /// `$SB_HOME/spool.jsonl` under a lock, and sends it to `$SB_HOME/sbd.sock`, the far end of the forward to
  /// sbd. It prints sbd's answer only for a hook that waits, which is the rule of `HostHook.waits`. It exits 0
  /// and prints nothing on any failure, because Claude Code shows a failed hook in the conversation.
  /// `sb-shim spool-drop <count> <sha256> [<n>]` is the spool cut. It exits 0 only after it removed exactly the
  /// first `count` bytes of the spool and, with `n`, appended to `unknownSpool` the `n` lines whose zero-based numbers
  /// stdin holds as a JSON array. It prints an error that stops it on stderr. See `spool_drop` for what it checks
  /// first.
  /// `sb-shim cli <argv…>` sends the argv in one `cli` request to `$SB_HOME/sbd.sock`, writes the bytes of the
  /// answer's two streams, and exits with its status. It reads stdin only for `summary set`, the one command
  /// that reads stdin and runs through a host. It never spools. It exits 1 with the reason on stderr when it
  /// can't reach sbd or sbd fails the request. For a `new` without `--request-id` it picks the request id and sends it
  /// as `requestId`. When it can't read an answer to that request, sbd marks the answer as interrupted, or a signal
  /// ends the shim before it wrote the answer, it prints the id.
  /// Until the answer arrives, a child of the shim runs with `HostPlacement.mark` of the request's `place` in its argv,
  /// so sbd can find the shim's place on the host.
  static let source = #"""
    #!/usr/bin/env python3
    # Written by Switchboard's sbd on each connect. Changes here are overwritten.
    import base64
    import fcntl
    import hashlib
    import json
    import os
    import re
    import socket
    import stat
    import sys
    import time

    CONNECT_SECONDS = 2
    # sbd ends a cli run after 600 s and answers within a few seconds of that.
    CLI_ANSWER_SECONDS = 660
    # A signal ends a `new` after this long when stderr doesn't take the hint.
    HINT_SECONDS = 2


    def waits(payload):
        kind = payload.get("hook_event_name")
        return kind == "PermissionRequest" or (kind == "PreToolUse" and payload.get("tool_name") == "AskUserQuestion")


    def encode(value):
        # A NaN or a lone surrogate raises, so a line that sbd could not read never reaches the spool.
        return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


    def refuse_constant(name):
        raise ValueError(name)


    def event_id():
        return "%020d-%d-%04x" % (time.time_ns(), os.getpid(), int.from_bytes(os.urandom(2), "big"))


    def spool(home, session, payload):
        """Appends the event's line under the lock and returns the event's id."""
        lock = os.open(os.path.join(home, "spool.lock"), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            # The id is made under the lock, so the lines of the spool are in the order of their clocks.
            event = event_id()
            line = encode({"v": 1, "id": event, "session": session, "payload": payload}) + b"\n"
            fd = os.open(os.path.join(home, "spool.jsonl"), os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
            try:
                while line:
                    line = line[os.write(fd, line):]
            finally:
                os.close(fd)
            return event
        finally:
            os.close(lock)


    def read_line(connection):
        data = b""
        while not data.endswith(b"\n"):
            more = connection.recv(65536)
            if not more:
                return None
            data += more
        return data


    def hook():
        # Claude Code writes the payload whether or not the hook reads it, so the hook reads it first.
        text = sys.stdin.buffer.read()
        session = os.environ.get("SB_SESSION_ID")
        home = os.environ.get("SB_HOME")
        if not session or not home:
            return
        payload = json.loads(text.decode("utf-8"), parse_constant=refuse_constant)
        if not isinstance(payload, dict):
            return
        try:
            event = spool(home, session, payload)
        except OSError:
            # A spool that can't be written keeps no copy for the next reconnect. The event still goes to sbd.
            event = event_id()
        request = encode({"op": "hook", "args": {"session": session, "payload": payload, "id": event}}) + b"\n"
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.settimeout(CONNECT_SECONDS)
        connection.connect(os.path.join(home, "sbd.sock"))
        connection.sendall(request)
        if not waits(payload):
            return
        # The answer comes when the card is answered. Claude Code's own timeout ends the hook.
        connection.settimeout(None)
        line = read_line(connection)
        if line is None:
            return
        answer = json.loads(line.decode("utf-8"))
        result = answer.get("result") if isinstance(answer, dict) and answer.get("ok") is True else None
        if isinstance(result, dict) and result:
            sys.stdout.write(json.dumps(result))
            sys.stdout.flush()


    EVENT_ID = re.compile(r"[0-9]{20}-[0-9]{1,10}-[0-9a-f]{4}")


    def spool_line(raw):
        """Whether the bytes of one line, without the newline, are a spool line."""
        try:
            fields = json.loads(raw.decode("utf-8"))
        except ValueError:
            return False
        if not isinstance(fields, dict) or isinstance(fields.get("v"), bool) or fields.get("v") != 1:
            return False
        event = fields.get("id")
        if not isinstance(event, str) or not EVENT_ID.fullmatch(event) or int(event[:20]) >= 2 ** 64:
            return False
        return isinstance(fields.get("session"), str) and isinstance(fields.get("payload"), dict)


    def lines_aside(count):
        """The <count> line numbers that stdin holds as a JSON array, lowest first, or None for anything else."""
        numbers = json.loads(sys.stdin.buffer.read().decode("utf-8"))
        if not isinstance(numbers, list) or len(numbers) != count:
            return None
        if not all(type(number) is int and number >= 0 for number in numbers):
            return None
        return numbers if all(a < b for a, b in zip(numbers, numbers[1:])) else None


    def set_aside(home, lines):
        """Appends the lines to spool-unknown.jsonl and syncs the file, after it synced the folder.

        It raises when it can't, or when the name does not lead to a file that holds the lines afterwards. It cuts
        the file back to its old size only when the append or the sync of the file raised. Nothing truncates the
        file after that sync, because the spool can lose the lines at any time and this file may hold the only copy.
        """
        path = os.path.join(home, "\#(unknownSpool)")
        fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise OSError("spool-unknown.jsonl is not a file")
            # The sync of a file does not cover its name, which a new file has only in the folder. The folder is
            # synced before the append, so a host that refuses that sync gains no copy of the lines on each try.
            folder = os.open(home, os.O_RDONLY)
            try:
                os.fsync(folder)
            finally:
                os.close(folder)
            # A run that was killed can leave a part of a line at the end.
            torn = info.st_size > 0 and os.pread(fd, 1, info.st_size - 1) != b"\n"
            size = info.st_size + torn + sum(len(line) + 1 for line in lines)
            try:
                # Joining the lines first would hold a second copy of up to 64 MB.
                with os.fdopen(fd, "ab", closefd=False) as out:
                    if torn:
                        out.write(b"\n")
                    out.writelines(line + b"\n" for line in lines)
                os.fsync(fd)
            except BaseException:
                # A file that someone emptied must not be extended.
                if os.fstat(fd).st_size > info.st_size:
                    os.ftruncate(fd, info.st_size)
                raise
            # Someone can delete, replace, or empty the file after the open, and the lines are then gone.
            now = os.lstat(path)
            if not os.path.samestat(now, info) or now.st_size < size:
                raise OSError("spool-unknown.jsonl changed during the append")
        finally:
            os.close(fd)


    def write_rest(source, rest):
        """Writes what is left to read of the source to a new file at <rest> and syncs it."""
        # A drop that ended early can leave this file. A link at this name must not be written through.
        try:
            os.unlink(rest)
        except FileNotFoundError:
            pass
        fd = os.open(rest, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        try:
            while True:
                block = source.read(1 << 20)
                if not block:
                    break
                while block:
                    block = block[os.write(fd, block):]
            os.fsync(fd)
        finally:
            os.close(fd)


    def spool_drop(arguments):
        """Removes the first <count> bytes of the spool and returns True, or removes nothing and returns False.

        It removes them only when the spool's folder is a folder and not a link, and when, under the spool lock,
        the file starts with <count> bytes whose SHA-256 is <digest> and those bytes are whole spool lines. The
        file is replaced in one rename, so a drop that ends early leaves the file from before or the file without
        the bytes. A third argument is the count of lines to set aside, whose zero-based numbers stdin holds as a
        JSON array. Those lines are in spool-unknown.jsonl, which is synced with its folder, before the rename. A
        drop that fails removes the file that it staged for the rename. A drop that fails after it synced the lines,
        or that is killed, can leave them in both files, and the next drop then appends them again. A drop that is
        killed can also leave the staged file.
        """
        if len(arguments) not in (2, 3):
            return False
        count, digest = arguments[:2]
        numbers = []
        if len(arguments) == 3:
            if not re.fullmatch(r"[0-9]{1,18}", arguments[2]):
                return False
            numbers = lines_aside(int(arguments[2]))
            if numbers is None:
                return False
        if not re.fullmatch(r"[0-9]{1,18}", count) or not re.fullmatch(r"[0-9a-f]{64}", digest):
            return False
        count = int(count)
        home = os.environ.get("SB_HOME") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        # A link at the folder would move the rewrite and the rename into the folder that it leads to.
        if os.path.islink(home) or not os.path.isdir(home):
            return False
        path = os.path.join(home, "spool.jsonl")
        if not os.path.isfile(path):
            return False
        lock = os.open(os.path.join(home, "spool.lock"), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with open(path, "rb") as source:
                head = source.read(count)
                if len(head) != count or hashlib.sha256(head).hexdigest() != digest:
                    return False
                if count == 0:
                    return not numbers
                lines = head[:-1].split(b"\n")
                if not head.endswith(b"\n") or not all(spool_line(raw) for raw in lines):
                    return False
                if numbers and numbers[-1] >= len(lines):
                    return False
                aside = [lines[number] for number in numbers]
                del lines
                rest = path + ".drop"
                try:
                    write_rest(source, rest)
                    if aside:
                        set_aside(home, aside)
                    # A hook opens the spool by its name after it takes the lock, so the next hook appends to this
                    # file.
                    os.replace(rest, path)
                except BaseException:
                    try:
                        os.unlink(rest)
                    except OSError:
                        pass
                    raise
            return True
        finally:
            os.close(lock)


    def summary_set(argv):
        """Whether sb reads argv as `summary set`, the one command of a host that reads stdin."""
        if argv[:1] != ["summary"]:
            return False
        return [word for word in argv[1:] if not word.startswith("--")][:1] == ["set"]


    def read_answer(receive):
        """The bytes of one line that the calls of receive return, without the newline, or None when the connection
        ends first."""
        chunks = []
        while True:
            more = receive()
            if not more:
                return None
            end = more.find(b"\n")
            if end >= 0:
                chunks.append(more[:end])
                return b"".join(chunks)
            chunks.append(more)


    def start_holder():
        """Starts a child that runs until its stdin closes, and returns it with the request's place.

        It raises when the child can't start, so no command reaches sbd without a place.

        The child's argv holds the SHA-256 of the place. Every process on the host can read that argv, but only this
        shim knows the place. sbd finds the child by the hash and places the request in the session whose pane the
        child runs below.
        """
        # Only cli starts a child. A hook runs on each tool call and skips this import.
        import subprocess

        place = os.urandom(16).hex()
        mark = "sb-place-" + hashlib.sha256(place.encode("ascii")).hexdigest()
        try:
            # The child gets no environment. A shell that inherits TMOUT ends `read` after that many seconds. A
            # shell that inherits an exported function named `read` runs that function in place of `read`.
            holder = subprocess.Popen(
                ["/bin/sh", "-c", "read line", mark], env={},
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except OSError as error:
            raise RuntimeError("can't start the process that shows Switchboard which session runs sb: %s" % error)
        return holder, place


    def cli(argv):
        """Runs argv as sb on the Mac and returns the exit status."""
        holder, place = start_holder()
        try:
            return send_cli(argv, place)
        finally:
            holder.stdin.close()
            holder.wait()


    def message(error):
        return str(error) or type(error).__name__


    class Refused(Exception):
        """sbd answered that it didn't run the command."""


    def exchange(connection, request):
        """Sends the request and returns the exit status, the bytes of both streams, and whether sb on the Mac was
        interrupted, as sbd answers them.

        It raises Refused when sbd refuses the request, and another exception when no answer that it can read
        arrives. The command may have run then. It reads only the answer that sbd writes: a status from 0 to 255,
        both streams, and a boolean `interrupted`, which an older sbd leaves out.
        """
        # Python can miss a signal that arrives just before a call blocks, and runs the handler only when the call ends.
        # So each wait for sbd is short.
        connection.settimeout(1)

        def patient(call, argument):
            """The call's result. It repeats a call that times out, for at most CLI_ANSWER_SECONDS."""
            deadline = time.monotonic() + CLI_ANSWER_SECONDS
            while True:
                try:
                    return call(argument)
                except socket.timeout:
                    if time.monotonic() > deadline:
                        raise

        left = memoryview(request)
        while left:
            # sendall doesn't tell how much it sent before a timeout.
            left = left[patient(connection.send, left):]
        line = read_answer(lambda: patient(connection.recv, 1 << 20))
        if line is None:
            raise RuntimeError("Switchboard on the Mac closed the connection before it answered")
        answer = json.loads(line.decode("utf-8"))
        ok = answer.get("ok") if isinstance(answer, dict) else None
        if ok is False:
            error = answer.get("error")
            raise Refused(error if isinstance(error, str) else "Switchboard on the Mac failed")
        if ok is not True:
            raise RuntimeError("Switchboard on the Mac sent an answer that sb can't read")
        result = answer.get("result")
        status = result.get("status") if isinstance(result, dict) else None
        if not isinstance(status, int) or isinstance(status, bool) or not 0 <= status <= 255:
            raise RuntimeError("Switchboard on the Mac answered no exit status")
        streams = [result.get(name) for name in ("stdout", "stderr")]
        if not all(isinstance(stream, str) for stream in streams):
            raise RuntimeError("Switchboard on the Mac answered without the command's output")
        interrupted = result.get("interrupted", False)
        if not isinstance(interrupted, bool):
            raise RuntimeError("Switchboard on the Mac sent an answer that sb can't read")
        stdout, stderr = [base64.b64decode(stream, validate=True) for stream in streams]
        return status, stdout, stderr, interrupted


    def print_on_signal(text):
        """Makes Ctrl-C, and each signal that ends the shim by default, print a line and the text before the shim ends.

        The first of them prints, and the shim ends at most HINT_SECONDS after it, even when nothing reads stderr.
        Ctrl-C exits 1, and another signal ends the shim as that signal. It returns each signal that it handles with
        the action that the signal had. It leaves a signal that the shim inherited as ignored, as from nohup.
        """
        # A hook runs on each tool call and skips this import.
        import signal

        first = []

        def finish():
            if first[0] == signal.SIGINT:
                os._exit(1)
            signal.signal(first[0], signal.SIG_DFL)
            os.kill(os.getpid(), first[0])

        def end(number, frame):
            # A handler inside the handler of each earlier signal would use up the stack.
            if first:
                return
            first.append(number)
            name = "KeyboardInterrupt" if number == signal.SIGINT else "ended by %s" % signal.Signals(number).name
            left = ("sb: %s\n%s" % (name, text)).encode("utf-8")
            # A write to a full stderr that nothing reads never returns, so the timer ends it.
            # Python can miss a signal that arrives just before the write blocks, so the timer repeats.
            deadline = time.monotonic() + HINT_SECONDS

            def expire(*ignored):
                # Another process can send SIGALRM too.
                if time.monotonic() >= deadline:
                    finish()

            signal.signal(signal.SIGALRM, expire)
            # The shim can inherit a mask that blocks the timer's signal.
            signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGALRM])
            signal.setitimer(signal.ITIMER_REAL, HINT_SECONDS, 0.1)
            # The signal can arrive during a write to sys.stderr, which refuses a second write then.
            # With stderr closed, descriptor 2 can be the socket to sbd.
            try:
                while left and sys.stderr is not None:
                    try:
                        left = left[os.write(2, left):]
                    except BlockingIOError:
                        time.sleep(0.05)
            except OSError:
                pass
            finish()

        numbers = (signal.SIGHUP, signal.SIGQUIT, signal.SIGALRM, signal.SIGTERM, signal.SIGUSR1, signal.SIGUSR2)
        actions = {number: signal.SIG_DFL for number in numbers}
        actions[signal.SIGINT] = signal.default_int_handler
        handled = {number: action for number, action in actions.items() if signal.getsignal(number) == action}
        for number in handled:
            signal.signal(number, end)
        return handled


    def write_streams(stdout, stderr):
        sys.stdout.buffer.write(stdout)
        sys.stdout.buffer.flush()
        sys.stderr.buffer.write(stderr)
        sys.stderr.buffer.flush()


    def send_new(connection, request, request_id):
        """Sends a `new` with the id that the shim picked, writes the answer, and returns the exit status.

        It prints the id when it can't read an answer, when sbd marks the answer as interrupted, and when a signal
        arrives before the answer is written. A failed write of an unmarked answer prints no id.
        """
        import signal

        # sb on the Mac prints the same advice, which the shim shows only when the answer arrives.
        advice = (
            "sb: the session may exist. To try again without making a second one, add --request-id %s to the same "
            "command\n" % request_id)
        outcome_unknown = True
        handled = print_on_signal(advice)
        try:
            status, stdout, stderr, outcome_unknown = exchange(connection, request)
            write_streams(stdout, stderr)
            if outcome_unknown:
                sys.stderr.write(advice)
                sys.stderr.flush()
            return status
        except Refused:
            raise
        except BaseException as error:
            # sbd answered with the outcome, and only the write of the answer failed.
            if not outcome_unknown:
                raise
            sys.stderr.write("sb: %s\n%s" % (message(error), advice))
            sys.stderr.flush()
            return 1
        finally:
            # Python before 3.9 buffers a piped stderr, so each hint above is flushed before a signal ends the shim
            # without one.
            for number, action in handled.items():
                signal.signal(number, action)


    def send_cli(argv, place):
        # The shim sits at <home>/bin/sb-shim, as spool-drop finds it.
        home = os.environ.get("SB_HOME") or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        args = {"argv": argv, "cwd": os.getcwd(), "place": place}
        if os.environ.get("SB_SESSION_ID"):
            args["session"] = os.environ["SB_SESSION_ID"]
        # sb on the Mac reads CLAUDECODE as sb on this host would, so it goes as set, even when empty.
        if "CLAUDECODE" in os.environ:
            args["claudecode"] = os.environ["CLAUDECODE"]
        request_id = None
        if argv[:1] == ["new"] and "--request-id" not in argv:
            request_id = args["requestId"] = os.urandom(16).hex()
        if summary_set(argv):
            args["stdin"] = base64.b64encode(sys.stdin.buffer.read()).decode("ascii")
        request = encode({"op": "cli", "args": args}) + b"\n"
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        connection.settimeout(CONNECT_SECONDS)
        try:
            connection.connect(os.path.join(home, "sbd.sock"))
        except OSError as error:
            sys.stderr.write("sb: can't reach Switchboard on the Mac: %s\n" % error)
            return 1
        if request_id is not None:
            return send_new(connection, request, request_id)
        status, stdout, stderr, _ = exchange(connection, request)
        write_streams(stdout, stderr)
        return status


    def run_cli(argv):
        try:
            status = cli(argv)
        except BaseException as error:
            try:
                sys.stderr.write("sb: %s\n" % message(error))
            except BaseException:
                pass
            status = 1
        try:
            sys.stderr.flush()
        except BaseException:
            pass
        os._exit(status)


    if __name__ == "__main__":
        if sys.argv[1:2] == ["cli"]:
            run_cli(sys.argv[2:])
        drops = sys.argv[1:2] == ["spool-drop"]
        status = 1 if drops else 0
        try:
            if sys.argv[1:] == ["hook"]:
                hook()
            elif drops and spool_drop(sys.argv[2:]):
                status = 0
        except BaseException as error:
            # Claude Code shows a failed hook in the conversation, so only the drop prints its error.
            if drops:
                try:
                    sys.stderr.write("%s: %s\n" % (type(error).__name__, error))
                    sys.stderr.flush()
                except BaseException:
                    pass
        os._exit(status)

    """#

  /// The name, beside the spool, of the file that takes the spool lines of sessions that sbd doesn't know. sbd
  /// never reads it.
  static let unknownSpool = "spool-unknown.jsonl"

  /// The shim's arguments and stdin for a cut whose bytes have the digest. A cut that sets lines aside names their
  /// count in the arguments, so the shim refuses when stdin doesn't hold their numbers.
  static func drop(_ cut: SpoolCut, digest: String) -> (arguments: [String], input: Data?) {
    let arguments = ["spool-drop", String(cut.length), digest]
    guard !cut.setAside.isEmpty else { return (arguments, nil) }
    let numbers = cut.setAside.map(String.init).joined(separator: ",")
    return (arguments + [String(cut.setAside.count)], Data("[\(numbers)]".utf8))
  }

  /// The text of the host's `claude-settings.json`: the events and timeouts of this Mac's settings, with each
  /// hook run as `<python> <home>/.sb/bin/sb-shim hook`.
  static func settings(for facts: BoxFacts) -> String {
    JSON.object(Service.hookSettings(command: "\(shellQuote(facts.python)) \(shellQuote(shimPath(for: facts))) hook"))
      .text
  }

  /// The text of the host's `~/.sb/bin/sb`, which runs `<python> <home>/.sb/bin/sb-shim cli` with every
  /// argument.
  static func wrapper(for facts: BoxFacts) -> String {
    """
    #!/bin/sh
    # Written by Switchboard's sbd on each connect. Changes here are overwritten.
    exec \(shellQuote(facts.python)) \(shellQuote(shimPath(for: facts))) cli "$@"

    """
  }

  static func shimPath(for facts: BoxFacts) -> String { "\(facts.folder)/bin/sb-shim" }

  /// The far end of the forward, which the shim connects to.
  static func socketPath(for facts: BoxFacts) -> String { "\(facts.folder)/sbd.sock" }
}
