// SPDX-License-Identifier: GPL-2.0
/*
 * Helper for the vminitd gate suite: join a cgroup, do ONE ordinary file
 * operation, exit with a code the driver asserts on.
 *
 *   gate_child <cgroup-dir|-> write <path>   → 0 ok, 13 open failed with EPERM, 1 other
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	if (argc != 4)
		return 2;
	if (strcmp(argv[1], "-") != 0) {
		char p[512], pid[16];
		snprintf(p, sizeof(p), "%s/cgroup.procs", argv[1]);
		int len = snprintf(pid, sizeof(pid), "%d", getpid());
		int fd = open(p, O_WRONLY);
		if (fd < 0 || write(fd, pid, len) != len)
			return 3;
		close(fd);
	}
	if (strcmp(argv[2], "write") == 0) {
		int fd = open(argv[3], O_WRONLY | O_CREAT, 0644);
		if (fd < 0)
			return errno == EPERM ? 13 : 1;
		int ok = write(fd, "x", 1) == 1;
		close(fd);
		return ok ? 0 : 1;
	}
	return 2;
}
