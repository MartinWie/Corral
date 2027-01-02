#ifndef CORRAL_SYS_H
#define CORRAL_SYS_H

#include <sys/types.h>

/// A pidfd for `pid` (Linux 5.3+) through the raw syscall, so glibc older than 2.36 has it too; -1
/// with errno set where the kernel or platform has none.
int corral_pidfd_open(pid_t pid);

#ifdef __linux__
#include <spawn.h>
/// posix_spawn_file_actions_addclosefrom_np, which glibc 2.35 declares only with _GNU_SOURCE: Swift doesn't see it.
int corral_spawn_closefrom(posix_spawn_file_actions_t *files, int from);
#endif

#endif
