#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>
#include <util.h>
#include <stdio.h>
#include <errno.h>

extern char **environ;

/* A short-lived posix_spawn target. It becomes the shell under the same PID;
   no AppKit/SwiftUI initialization, server, or persistent process is involved. */
int main(int argc, char **argv) {
    const char *enabled = getenv("FUGUE_PTY_BOOTSTRAP");
    bool custom = argc >= 5 && strcmp(argv[1], "--fugue-pty-child-argv") == 0;
    bool legacy = argc >= 4 && strcmp(argv[1], "--fugue-pty-child") == 0;
    if ((!custom && !legacy) || !enabled || strcmp(enabled, "1") != 0 || !isatty(STDIN_FILENO)) return 125;
    unsetenv("FUGUE_PTY_BOOTSTRAP");
    if (chdir(argv[2]) != 0) return 126;
    if (login_tty(STDIN_FILENO) != 0) return 125;
    if (custom) execvp(argv[3], &argv[4]);
    else execve(argv[3], &argv[3], environ);
    fprintf(stderr, "Fugue: unable to execute %s: %s\r\n", argv[3], strerror(errno));
    return 127;
}
