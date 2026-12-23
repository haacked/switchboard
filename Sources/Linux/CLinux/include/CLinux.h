// The Linux calls that Swift's Glibc module doesn't declare.
#pragma once

// The pid of the process that connected the Unix socket, or -1 with errno set.
int linux_peer_pid(int fd);

// Renames `from` to `to`. It fails with EEXIST when `to` exists.
int linux_rename_exclusive(const char *from, const char *to);
