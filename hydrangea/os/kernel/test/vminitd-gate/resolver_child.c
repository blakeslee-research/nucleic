// SPDX-License-Identifier: GPL-2.0
/*
 * Helper for the vminitd resolver suite (patch #22).
 *
 *   resolver_child lo-up
 *       bring the loopback interface up (the suite is PID 1 of a bare initramfs).
 *   resolver_child <cgroup-dir> lookup <name> <port>
 *       join the cgroup, then do what getaddrinfo does against the resolv.conf
 *       "nameserver 127.0.0.53": one UDP query for <name> (type A); if the reply
 *       is truncated, retry over TCP; then connect() to the first A answer on
 *       <port>. The connect is expected to fail (no route in the test VM); the
 *       gate reports it before the protocol runs.
 *   Exit: 0 resolved + connect attempted, 20 no usable answer, 21 no reply, 3 cgroup.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static int build_query(const char *name, unsigned char *out)
{
	int n = 0;
	out[n++] = 0x4a; out[n++] = 0x11;	/* id */
	out[n++] = 0x01; out[n++] = 0x00;	/* RD */
	out[n++] = 0; out[n++] = 1;		/* qdcount */
	for (int i = 0; i < 6; i++)
		out[n++] = 0;
	const char *p = name;
	while (*p) {
		const char *dot = strchr(p, '.');
		int len = dot ? (int)(dot - p) : (int)strlen(p);
		out[n++] = (unsigned char)len;
		memcpy(out + n, p, len);
		n += len;
		p += len + (dot ? 1 : 0);
	}
	out[n++] = 0;
	out[n++] = 0; out[n++] = 1;		/* A */
	out[n++] = 0; out[n++] = 1;		/* IN */
	return n;
}

/* Skip a name (labels or a pointer) starting at off; returns the offset past it. */
static int skip_name(const unsigned char *m, int len, int off)
{
	while (off < len) {
		if (m[off] == 0)
			return off + 1;
		if ((m[off] & 0xC0) == 0xC0)
			return off + 2;
		off += 1 + m[off];
	}
	return -1;
}

/* First A record in the reply, or -1. */
static int first_a(const unsigned char *m, int len, struct in_addr *out)
{
	if (len < 12)
		return -1;
	int qd = m[4] << 8 | m[5], an = m[6] << 8 | m[7];
	int off = 12;
	for (int i = 0; i < qd; i++) {
		off = skip_name(m, len, off);
		if (off < 0)
			return -1;
		off += 4;
	}
	for (int i = 0; i < an; i++) {
		off = skip_name(m, len, off);
		if (off < 0 || off + 10 > len)
			return -1;
		int type = m[off] << 8 | m[off + 1], rdlen = m[off + 8] << 8 | m[off + 9];
		off += 10;
		if (off + rdlen > len)
			return -1;
		if (type == 1 && rdlen == 4) {
			memcpy(out, m + off, 4);
			return 0;
		}
		off += rdlen;
	}
	return -1;
}

static int udp_query(const unsigned char *q, int qlen, unsigned char *r, int cap)
{
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(53) };
	inet_pton(AF_INET, "127.0.0.53", &a.sin_addr);
	int fd = socket(AF_INET, SOCK_DGRAM, 0);
	if (fd < 0 || sendto(fd, q, qlen, 0, (struct sockaddr *)&a, sizeof(a)) != qlen)
		return -1;
	struct pollfd p = { .fd = fd, .events = POLLIN };
	if (poll(&p, 1, 3000) <= 0)
		return -1;
	int n = recv(fd, r, cap, 0);
	close(fd);
	return n;
}

static int tcp_query(const unsigned char *q, int qlen, unsigned char *r, int cap)
{
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(53) };
	inet_pton(AF_INET, "127.0.0.53", &a.sin_addr);
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof(a)) != 0)
		return -1;
	struct timeval tv = { .tv_sec = 3 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
	unsigned char buf[600];
	buf[0] = qlen >> 8; buf[1] = qlen & 0xff;
	memcpy(buf + 2, q, qlen);
	if (write(fd, buf, qlen + 2) != qlen + 2)
		return -1;
	unsigned char hdr[2];
	if (read(fd, hdr, 2) != 2)
		return -1;
	int len = hdr[0] << 8 | hdr[1], got = 0;
	if (len > cap)
		return -1;
	while (got < len) {
		int n = read(fd, r + got, len - got);
		if (n <= 0)
			return -1;
		got += n;
	}
	close(fd);
	return len;
}

int main(int argc, char **argv)
{
	if (argc == 2 && strcmp(argv[1], "lo-up") == 0) {
		int fd = socket(AF_INET, SOCK_DGRAM, 0);
		struct ifreq ifr;
		memset(&ifr, 0, sizeof(ifr));
		strcpy(ifr.ifr_name, "lo");
		if (fd < 0 || ioctl(fd, SIOCGIFFLAGS, &ifr) < 0)
			return 1;
		ifr.ifr_flags |= IFF_UP;
		return ioctl(fd, SIOCSIFFLAGS, &ifr) < 0 ? 1 : 0;
	}
	if (argc != 5 || strcmp(argv[2], "lookup") != 0)
		return 2;
	char p[512], pid[16];
	snprintf(p, sizeof(p), "%s/cgroup.procs", argv[1]);
	int len = snprintf(pid, sizeof(pid), "%d", getpid());
	int fd = open(p, O_WRONLY);
	if (fd < 0 || write(fd, pid, len) != len)
		return 3;
	close(fd);

	unsigned char q[300], r[4096];
	int qlen = build_query(argv[3], q);
	int n = udp_query(q, qlen, r, sizeof(r));
	if (n < 12)
		return 21;
	if (r[2] & 0x02) {	/* TC: retry over TCP, as every stub resolver does */
		n = tcp_query(q, qlen, r, sizeof(r));
		if (n < 12)
			return 21;
	}
	struct sockaddr_in dst = { .sin_family = AF_INET, .sin_port = htons(atoi(argv[4])) };
	if (first_a(r, n, &dst.sin_addr) != 0)
		return 20;
	int s = socket(AF_INET, SOCK_STREAM, 0);
	connect(s, (struct sockaddr *)&dst, sizeof(dst));	/* fails: no route; the gate has already seen it */
	return 0;
}
