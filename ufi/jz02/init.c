// SPDX-License-Identifier: GPL-2.0-only
#define _DEFAULT_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <termios.h>
#include <unistd.h>

static int kmsg = -1;
static int uart = -1;

static void log_line(const char *message)
{
	if (kmsg >= 0)
		dprintf(kmsg, "<5>jz02-ramdiag: %s\n", message);
	if (uart >= 0)
		dprintf(uart, "jz02-ramdiag: %s\r\n", message);
}

static void fail(const char *operation)
{
	char message[256];
	snprintf(message, sizeof(message), "%s: %s", operation, strerror(errno));
	log_line(message);
	dprintf(STDERR_FILENO, "%s\n", message);
	for (;;)
		pause();
}

static void make_dir(const char *path)
{
	if (mkdir(path, 0755) < 0)
		fail(path);
}

static void set_attr(const char *path, const char *value)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	size_t len = strlen(value);
	if (fd < 0)
		fail(path);
	ssize_t n = write(fd, value, len);
	if (n < 0)
		fail(path);
	if ((size_t)n != len) {
		errno = EIO;
		fail(path);
	}
	if (close(fd) < 0)
		fail(path);
}

static void bind_udc(void)
{
	log_line("waiting for USB device controller");
	for (;;) {
		DIR *dir = opendir("/sys/class/udc");
		if (dir) {
			struct dirent *entry;
			while ((entry = readdir(dir))) {
				if (entry->d_name[0] != '.') {
					set_attr("UDC", entry->d_name);
					closedir(dir);
					return;
				}
			}
			closedir(dir);
		}
		sleep(1);
	}
}

static void publish_usb(const char *product)
{
	if (mount("configfs", "/sys/kernel/config", "configfs",
		  MS_NODEV | MS_NOEXEC | MS_NOSUID, NULL) < 0)
		fail("mount configfs");
	make_dir("/sys/kernel/config/usb_gadget/jz02");
	if (chdir("/sys/kernel/config/usb_gadget/jz02") < 0)
		fail("chdir gadget");
	set_attr("idVendor", "0x1d6b");
	set_attr("idProduct", "0x0104");
	set_attr("bDeviceClass", "0xef");
	set_attr("bDeviceSubClass", "0x02");
	set_attr("bDeviceProtocol", "0x01");
	make_dir("strings/0x409");
	set_attr("strings/0x409/manufacturer", "ImmortalWrt RAM diagnostics");
	set_attr("strings/0x409/product", product);
	set_attr("strings/0x409/serialnumber", "JZ02RAMDIAG1");
	make_dir("configs/c.1");
	make_dir("functions/acm.usb0");
	if (symlink("/sys/kernel/config/usb_gadget/jz02/functions/acm.usb0",
		    "configs/c.1/acm.usb0") < 0)
		fail("link acm.usb0");
	bind_udc();
}

static void broadcast_status(const char *banner)
{
	int fd = -1;
	for (;;) {
		if (fd < 0) {
			fd = open("/dev/ttyGS0", O_RDWR | O_NOCTTY | O_NONBLOCK);
			if (fd >= 0) {
				struct termios settings;
				if (tcgetattr(fd, &settings) < 0)
					fail("tcgetattr ttyGS0");
				cfmakeraw(&settings);
				if (tcsetattr(fd, TCSANOW, &settings) < 0)
					fail("tcsetattr ttyGS0");
			}
		}
		if (fd >= 0 && write(fd, banner, strlen(banner)) < 0 &&
		    errno != EAGAIN && errno != EINTR) {
			close(fd);
			fd = -1;
		}
		sleep(2);
	}
}

int main(void)
{
	struct utsname system;
	char model[128], product[128], banner[384];

	if (getpid() != 1)
		return EXIT_FAILURE;
	if (mount("devtmpfs", "/dev", "devtmpfs", MS_NOSUID | MS_NOEXEC, NULL) < 0)
		fail("mount devtmpfs");
	kmsg = open("/dev/kmsg", O_WRONLY | O_NONBLOCK);
	uart = open("/dev/ttyMSM0", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	log_line("RAM init started");
	if (mount("sysfs", "/sys", "sysfs", MS_NODEV | MS_NOEXEC | MS_NOSUID, NULL) < 0)
		fail("mount sysfs");
	if (uname(&system) < 0)
		fail("uname");
	int fd = open("/sys/firmware/devicetree/base/model", O_RDONLY);
	if (fd < 0)
		fail("open board model");
	ssize_t n = read(fd, model, sizeof(model) - 1);
	if (n <= 0) {
		if (n == 0)
			errno = ENODATA;
		fail("read board model");
	}
	close(fd);
	model[n] = '\0';
	snprintf(product, sizeof(product), "JZ02 RAM diag %.12s %.52s [%.40s]",
		 system.machine, system.release, model);
	snprintf(banner, sizeof(banner), "JZ02RAMDIAG1 kernel=%s machine=%s model=%s\r\n",
		 system.release, system.machine, model);
	log_line(product);
	publish_usb(product);
	log_line("USB ACM bound");
	broadcast_status(banner);
	return EXIT_SUCCESS;
}
