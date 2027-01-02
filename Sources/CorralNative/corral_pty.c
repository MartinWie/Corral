#include "CorralNative.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#ifdef __linux__
#include <pty.h>
#else
#include <util.h>
#endif

int corral_pty_spawn(const char *path, char *const argv[], char *const envp[], const char *cwd,
                     unsigned short cols, unsigned short rows, int *master_out, pid_t *pid_out) {
    struct winsize ws;
    memset(&ws, 0, sizeof ws);
    ws.ws_col = cols;
    ws.ws_row = rows;
    // Where to start when cwd is gone: HOME, as a terminal does. Read now: the child makes only
    // async-signal-safe calls.
    const char *home = NULL;
    for (char *const *e = envp; e && *e; e++)
        if (strncmp(*e, "HOME=", 5) == 0) home = *e + 5;
    int master = -1;
    pid_t pid = forkpty(&master, NULL, NULL, &ws);
    if (pid < 0) return errno ? errno : EIO;
    if (pid == 0) {
        // Child: forkpty made it a session leader with the tty as stdio and controlling terminal.
        sigset_t none;
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, NULL);
        for (int sig = 1; sig < NSIG; sig++) signal(sig, SIG_DFL);
        int max = getdtablesize();
        if (max > 4096) max = 4096;
        for (int fd = 3; fd < max; fd++) close(fd);
        if (cwd && *cwd && chdir(cwd) != 0 && !(home && *home && chdir(home) == 0)) (void)chdir("/");
        execve(path, argv, envp);
        static const char failed[] = "corral-server: can't run ";
        (void)write(2, failed, sizeof failed - 1);
        (void)write(2, path, strlen(path));
        (void)write(2, "\r\n", 2);
        tcdrain(2);  // macOS drops what nobody read by the time a process is gone
        _exit(127);
    }
    fcntl(master, F_SETFD, FD_CLOEXEC);
    *master_out = master;
    *pid_out = pid;
    return 0;
}
