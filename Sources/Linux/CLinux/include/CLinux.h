// The Linux calls that Swift's Glibc module doesn't declare.
#pragma once

// The pid of the process that connected the Unix socket, or -1 with errno set.
int linux_peer_pid(int fd);

// Renames `from` in one open folder to `to` in another. It fails with EEXIST when `to` exists.
int linux_rename_exclusive(int from_folder, const char *from, int to_folder, const char *to);

// 1 when the open file has an access control list besides its mode, 0 when it has none, and -1 with errno set when the
// kernel can't say.
int linux_has_acl(int fd);

// Starts a child as the leader of a new session, stopped before it runs `program`. SIGCONT starts the program. Its
// stdin is /dev/null, and its stdout and stderr are `output`. Every signal has its default action and none is blocked.
// Returns the child's pid, or -1 with errno set when the folder or the program can't be used. A program that the
// kernel then refuses to run exits with status 127.
//
// The kernel kills the child if the calling thread ends before the program starts. That thread must send the SIGCONT and
// stay alive until then.
int linux_spawn_stopped(const char *program, char *const argv[], char *const envp[], const char *folder, int output);
