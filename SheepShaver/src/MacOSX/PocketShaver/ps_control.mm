/*
 *  ps_control.mm - host-side control port for PocketShaver
 *
 *  Injects ADB keys and mouse clicks from outside the emulated Mac. A
 *  modal dialog or a hung application can block a helper that runs inside
 *  the guest (for example a remote-control daemon); this port still
 *  reaches the Mac's input, so the dialog can be answered from the host.
 *
 *  Listens on 127.0.0.1:9121 only (nothing on the network sees it); reach
 *  it over USB with
 *    iproxy 9121 9121 -u <udid>
 *  One text command per line, one reply line each:
 *    PING                  -> PONG
 *    KEY <code>            press and release an ADB key code (decimal or 0x..)
 *    RETURN                KEY 0x24 (the default button of a dialog)
 *    CLICK <x> <y>         move to guest pixel x,y and click
 *    MOVE <x> <y>          move only
 *    POWER                 ADB power key (shut-down dialog)
 *    REBOOT                Control-Command-Power (forced restart)
 */

#include "sysdeps.h"
#include "adb.h"

#include <arpa/inet.h>
#include <errno.h>
#include <signal.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

static const int kControlPort = 9121;

static void key_press(int code)
{
	ADBKeyDown(code);
	usleep(60000);
	ADBKeyUp(code);
}

static void handle(const char *line, char *reply, size_t n)
{
	char cmd[16] = {0};
	char a[32] = {0}, b[32] = {0};
	int argc = sscanf(line, "%15s %31s %31s", cmd, a, b);
	if (argc < 1) {
		snprintf(reply, n, "ERR empty");
		return;
	}
	if (!strcasecmp(cmd, "PING")) {
		snprintf(reply, n, "PONG");
	} else if (!strcasecmp(cmd, "KEY") && argc >= 2) {
		int code = (int)strtol(a, NULL, 0);
		if (code < 0 || code > 0x7f) {
			snprintf(reply, n, "ERR key code 0..0x7f");
			return;
		}
		key_press(code);
		snprintf(reply, n, "OK KEY 0x%02X", code);
	} else if (!strcasecmp(cmd, "RETURN")) {
		key_press(0x24);
		snprintf(reply, n, "OK RETURN");
	} else if ((!strcasecmp(cmd, "CLICK") || !strcasecmp(cmd, "MOVE")) && argc >= 3) {
		int x = atoi(a), y = atoi(b);
		ADBMouseMoved(x, y);
		if (!strcasecmp(cmd, "CLICK")) {
			usleep(50000);
			ADBMouseClick(0);
		}
		snprintf(reply, n, "OK %s %d %d", cmd, x, y);
	} else if (!strcasecmp(cmd, "POWER")) {
		key_press(0x7f);
		snprintf(reply, n, "OK POWER");
	} else if (!strcasecmp(cmd, "REBOOT")) {
		ADBKeyDown(0x36);	// Control
		ADBKeyDown(0x37);	// Command
		usleep(30000);
		key_press(0x7f);	// Power
		usleep(30000);
		ADBKeyUp(0x37);
		ADBKeyUp(0x36);
		snprintf(reply, n, "OK REBOOT");
	} else {
		snprintf(reply, n, "ERR unknown command (PING KEY RETURN CLICK MOVE POWER REBOOT)");
	}
}

// The emulator uses signals for interrupts; a signal that lands on this
// thread must not end the connection or lose a reply.
static void send_all(int fd, const char *p, size_t n)
{
	while (n > 0) {
		ssize_t w = send(fd, p, n, 0);
		if (w < 0 && errno == EINTR)
			continue;
		if (w <= 0)
			return;
		p += w;
		n -= (size_t)w;
	}
}

static void serve_client(int fd)
{
	char buf[256];
	size_t len = 0;
	for (;;) {
		ssize_t r = recv(fd, buf + len, sizeof(buf) - 1 - len, 0);
		if (r < 0 && errno == EINTR)
			continue;
		if (r <= 0)
			break;
		len += (size_t)r;
		buf[len] = 0;
		char *nl;
		while ((nl = strpbrk(buf, "\r\n")) != NULL) {
			*nl = 0;
			if (buf[0]) {
				char reply[256];
				handle(buf, reply, sizeof(reply));
				strlcat(reply, "\n", sizeof(reply));
				send_all(fd, reply, strlen(reply));
			}
			size_t used = (size_t)(nl + 1 - buf);
			memmove(buf, nl + 1, len - used + 1);
			len -= used;
		}
		if (len >= sizeof(buf) - 1)
			len = 0;	// overlong line: drop it
	}
	close(fd);
}

static void *control_thread(void *)
{
	pthread_setname_np("ps-control");
	// Leave asynchronous signals (interrupts, timers) to the emulator threads.
	sigset_t mask;
	sigfillset(&mask);
	sigdelset(&mask, SIGSEGV);
	sigdelset(&mask, SIGBUS);
	sigdelset(&mask, SIGILL);
	sigdelset(&mask, SIGFPE);
	pthread_sigmask(SIG_BLOCK, &mask, NULL);
	int s = socket(AF_INET, SOCK_STREAM, 0);
	if (s < 0)
		return NULL;
	int one = 1;
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(kControlPort);
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0 || listen(s, 2) < 0) {
		fprintf(stderr, "ps-control: cannot listen on 127.0.0.1:%d\n", kControlPort);
		close(s);
		return NULL;
	}
	for (;;) {
		int c = accept(s, NULL, NULL);
		if (c < 0)
			continue;	// EINTR or a failed handshake: wait for the next one
		int one = 1;
		setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
		serve_client(c);
	}
	return NULL;
}

void ps_start_control_port(void)
{
	pthread_t t;
	if (pthread_create(&t, NULL, control_thread, NULL) == 0)
		pthread_detach(t);
}
