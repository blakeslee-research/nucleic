// SPDX-License-Identifier: GPL-2.0
/*
 * PID 1 shim for the vminitd gate suite: the static Swift runtime resolves its
 * own path from /proc before main() runs, so mount /proc and /sys first, then
 * exec the Swift suite. exec keeps PID 1, so the suite still drives the gate as
 * init (the module only accepts control writes from init-ns tgid 1).
 */
#include <stdio.h>
#include <sys/mount.h>
#include <unistd.h>

int main(void)
{
	mount("proc", "/proc", "proc", 0, NULL);
	mount("sysfs", "/sys", "sysfs", 0, NULL);
	char *argv[] = { "/gatetest", NULL };
	char *envp[] = { "PATH=/bin", NULL };
	execve("/gatetest", argv, envp);
	perror("execve /gatetest");
	return 1;
}
