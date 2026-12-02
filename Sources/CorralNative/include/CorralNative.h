#ifndef CORRAL_NATIVE_H
#define CORRAL_NATIVE_H

#include <sys/types.h>

// libghostty-vt (static): terminal state for sessions the server runs.
#define GHOSTTY_STATIC
#include <ghostty/vt.h>

/// Starts `path` on a new pseudo-terminal of `cols` x `rows`: session leader with the terminal as its
/// controlling tty, in `cwd`, with only stdio open and signals at their defaults. Returns 0 and the
/// master descriptor (close-on-exec) and pid, or an errno value. Swift can't fork: the child side runs
/// here, between fork and exec, calling only async-signal-safe functions.
int corral_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                     unsigned short cols, unsigned short rows, int *master_out, pid_t *pid_out);

#endif
