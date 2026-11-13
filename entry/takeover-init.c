/* SPDX-License-Identifier: MIT
 * Experimental takeover PID 1 helper. Compiled STATIC before staging in RAM.
 * Mode 1: after systemd's re-exec, pivot_root into RAM and exec this helper.
 * Mode 2: minimal signal-aware PID 1 zombie reaper (never touches disks).
 * Inspired by the approach demonstrated in marcan/takeover.sh (MIT).
 * This is NOT guaranteed to work with all systemd versions or boot layouts.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define RAM_ROOT "/run/nokvm-live"
#define SELF "/usr/local/sbin/nokvm-takeover-init"

static void die(const char *message) {
    perror(message);
    /* PID 1 must remain alive if pivot/reexec fails. */
    for (;;) pause();
}

static void reboot_machine(void) {
    sync();
    reboot(RB_AUTOBOOT);
    /* PID 1 must not exit if the reboot syscall fails. */
    for (;;) pause();
}

static void reap(void) {
    sigset_t mask;
    siginfo_t info;
    sigemptyset(&mask);
    sigaddset(&mask, SIGCHLD);
    sigaddset(&mask, SIGTERM);
    sigaddset(&mask, SIGINT);
    if (sigprocmask(SIG_BLOCK, &mask, NULL) < 0) die("sigprocmask");
    for (;;) {
        int status;
        while (waitpid(-1, &status, WNOHANG) > 0) { }
        if (sigwaitinfo(&mask, &info) < 0) {
            if (errno == EINTR) continue;
            die("sigwaitinfo");
        }
        if (info.si_signo == SIGTERM || info.si_signo == SIGINT) reboot_machine();
    }
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--self-test") == 0) {
        puts("nokvm-takeover-init static helper OK");
        return 0;
    }
    if (getpid() != 1) {
        fputs("Refusing: not PID 1\n", stderr);
        return 2;
    }
    if (argc == 2 && strcmp(argv[1], "--reap") == 0) reap();
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) < 0) die("private mounts");
    if (chdir(RAM_ROOT) < 0) die("RAM root unavailable");
    if (syscall(SYS_pivot_root, ".", "old_root") < 0) die("pivot_root");
    if (chdir("/") < 0) die("chdir new root");
    char *args[] = {SELF, "--reap", NULL};
    execv(SELF, args);
    die("new root PID 1 exec");
    return 1;
}
