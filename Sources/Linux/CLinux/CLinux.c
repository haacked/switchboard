#define _GNU_SOURCE
#include "CLinux.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

int linux_peer_pid(int fd) {
  struct ucred peer;
  socklen_t length = sizeof(peer);
  if (getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &length) != 0) return -1;
  // The kernel answers pid 0 for a peer whose pid this process's namespace can't see.
  if (length != sizeof(peer) || peer.pid <= 0) {
    errno = ESRCH;
    return -1;
  }
  return peer.pid;
}

int linux_rename_exclusive(int from_folder, const char *from, int to_folder, const char *to) {
  return renameat2(from_folder, from, to_folder, to, RENAME_NOREPLACE);
}

int linux_has_acl(int fd) {
  const char *names[] = {"system.posix_acl_access", "system.posix_acl_default"};
  for (int i = 0; i < 2; i++) {
    if (fgetxattr(fd, names[i], NULL, 0) >= 0) return 1;
    if (errno != ENODATA && errno != ENOTSUP) return -1;
  }
  return 0;
}

// Another thread can hold any lock at the fork, so the child calls only async-signal-safe functions.
int linux_spawn_stopped(const char *program, char *const argv[], char *const envp[], const char *folder, int output) {
  sigset_t all, before;
  sigfillset(&all);
  // A signal that arrives between the fork and the reset below would run this process's handler in the child.
  pthread_sigmask(SIG_SETMASK, &all, &before);
  pid_t parent = getpid();
  pid_t pid = fork();
  if (pid == 0) {
    for (int sig = 1; sig < NSIG; sig++) signal(sig, SIG_DFL);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
    int in = open("/dev/null", O_RDONLY);
    if (setsid() < 0 || in < 0 || dup2(in, 0) < 0 || dup2(output, 1) < 0 || dup2(output, 2) < 0 ||
        close_range(3, ~0U, 0) != 0 || chdir(folder) != 0 || access(program, X_OK) != 0) {
      _exit(errno);
    }
    // A stopped child has none of envp yet, so a restarted sbd couldn't find it by its marker. The kernel kills the
    // child if sbd dies first. The second check catches an sbd that died before the prctl.
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || getppid() != parent) _exit(ESRCH);
    raise(SIGSTOP);
    prctl(PR_SET_PDEATHSIG, 0);
    execve(program, argv, envp);
    _exit(127);
  }
  int error = errno;
  pthread_sigmask(SIG_SETMASK, &before, NULL);
  if (pid < 0) {
    errno = error;
    return -1;
  }
  // The caller's SIGCONT has no effect on a child that hasn't stopped yet.
  int status;
  while (waitpid(pid, &status, WUNTRACED) < 0) {
    if (errno != EINTR) return -1;
  }
  if (WIFSTOPPED(status)) return pid;
  errno = WIFEXITED(status) ? WEXITSTATUS(status) : EINTR;
  return -1;
}
