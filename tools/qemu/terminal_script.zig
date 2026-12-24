//! Host-side serial dialogue for the four-CPU guest. Match each marker
//! once across arbitrary read boundaries and send no unsolicited input.

const std = @import("std");
const Step = struct {
    expect: []const u8,
    send: []const u8 = "",
};

const prompt = "cater:/$ ";
const steps = [_]Step{
    .{ .expect = "[TTY] line ready", .send = "a" },
    .{ .expect = "a", .send = "c" },
    .{ .expect = "c", .send = "\x7f" },
    .{ .expect = "\x08 \x08", .send = "b" },
    .{ .expect = "b", .send = "\n" },
    .{ .expect = "[TTY] eof ready", .send = "\x04" },
    .{ .expect = "[TTY] binary ready", .send = "\x03\x00\x7f" },
    .{ .expect = "[TTY] interbyte ready", .send = "z" },
    .{ .expect = "[TTY] flush ready", .send = "p" },
    .{ .expect = "[TTY] start shell" },
    .{ .expect = prompt, .send = "echo discard\x03" },
    .{ .expect = "^C" },
    .{ .expect = prompt, .send = "utest --terminal-worker | tee | cat\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "jobs\n" },
    .{ .expect = "jobs\r\n[1] Stopped" },
    .{ .expect = prompt, .send = "bg %1\n" },
    .{ .expect = "[1] Running" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg %1\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x03" },
    .{ .expect = "terminated by signal 2" },
    .{ .expect = prompt, .send = "timeout -g 15 utest --terminal-worker\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x1c" },
    .{ .expect = prompt, .send = "time -v utest --terminal-worker\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x03" },
    .{ .expect = "exit 130" },
    .{ .expect = prompt, .send = "busybox sleep 90 &\n" },
    .{ .expect = "busybox sleep 90 &\r\n[1] Running" },
    .{ .expect = prompt, .send = "kill -STOP %1\n" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "bg\n" },
    .{ .expect = "[1] Running" },
    .{ .expect = prompt, .send = "kill %1\n" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Done" },
    .{ .expect = prompt, .send = "top -p 0 -d 10\n" },
    .{ .expect = "CPU(ms) COMMAND" },
    .{ .expect = "1 cores\r\n", .send = "1\n" },
    .{ .expect = "CPU3 " },
    .{ .expect = "1 cores\r\n", .send = "q\n" },
    .{ .expect = prompt, .send = "script -qt/tmp/tty.tim /tmp/tty.out\n" },
    .{ .expect = prompt, .send = "tty\n" },
    .{ .expect = "/dev/pts/0\r\n" },
    .{ .expect = prompt, .send = "utest --terminal-worker\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x03" },
    .{ .expect = "terminated by signal 2" },
    .{ .expect = prompt, .send = "exit\n" },
    .{ .expect = prompt, .send = "tty\n" },
    .{ .expect = "/dev/console\r\n" },
    .{ .expect = prompt, .send = "echo 'a&b' | cat\n" },
    .{ .expect = "\r\na&b\r\n" },
    .{ .expect = prompt, .send = "echo pipe-copy | tee /tmp/tee-out | cat | cat | cat | cat | cat | cat\n" },
    .{ .expect = "\r\npipe-copy\r\n" },
    .{ .expect = prompt, .send = "cat /tmp/tee-out\n" },
    .{ .expect = "\r\npipe-copy\r\n" },
    .{ .expect = prompt, .send = "rm /tmp/tee-out\n" },
    .{ .expect = prompt, .send = "a|b|c|d|e|f|g|h|i\n" },
    .{ .expect = "at most 8 commands per pipeline" },
    .{ .expect = prompt, .send = "/etc/motd\n" },
    .{ .expect = "sh: cannot execute /etc/motd (invalid format or wrong architecture)" },
    .{ .expect = prompt, .send = "/no-such-command\n" },
    .{ .expect = "sh: command not found: /no-such-command" },
    .{ .expect = prompt, .send = "\x04" },
};

const ipv6_steps = [_]Step{
    .{ .expect = prompt, .send = "musl-test --ipv6-link\n" },
    .{ .expect = prompt, .send = "dynamic-test --ipv6-link\n" },
    .{ .expect = prompt, .send = "ping -6\n" },
    .{ .expect = prompt, .send = "ping -6 2001:db8:ca7e:1::123\n" },
    .{ .expect = prompt, .send = "nslookup v6.test 2001:db8:ca7e:1::123\n" },
    .{ .expect = prompt, .send = "nslookup -6 v6.test\n" },
    .{ .expect = prompt, .send = "httpget -6 http://v6.test:8080/check\n" },
    .{ .expect = prompt, .send = "httpget http://[2001:db8:aa::42]:8080/check\n" },
    .{ .expect = prompt, .send = "musl-test --ipv6-wire\n" },
    .{ .expect = prompt, .send = "dynamic-test --ipv6-wire\n" },
    .{ .expect = prompt, .send = "netstat -6t\n" },
    .{ .expect = prompt, .send = "netinfo -6\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};

const routing_steps = [_]Step{
    .{ .expect = prompt, .send = "musl-test --netlink-interfaces\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-interfaces\n" },
    .{ .expect = prompt, .send = "musl-test --netlink-socket\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-socket\n" },
    .{ .expect = prompt, .send = "musl-test --netlink-dump\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-dump\n" },
    .{ .expect = prompt, .send = "musl-test --netlink-errors\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-errors\n" },
    .{ .expect = prompt, .send = "musl-test --netlink-concurrent\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-concurrent\n" },
    .{ .expect = prompt, .send = "musl-test --netlink-routes\n" },
    .{ .expect = prompt, .send = "dynamic-test --netlink-routes\n" },
};

const media_steps = [_]Step{
    .{ .expect = prompt, .send = "ls /media\n" },
    .{ .expect = prompt, .send = "cat /media/hello.txt\n" },
    .{ .expect = prompt, .send = "cat /media/EMPTY.TXT\n" },
    .{ .expect = prompt, .send = "cp /media/BLOCKS.BIN /data/copied\n" },
    .{ .expect = prompt, .send = "busybox sha256sum /data/copied\n" },
    .{ .expect = prompt, .send = "chmod 600 /media/HELLO.TXT\n" },
    .{ .expect = prompt, .send = "echo denied > /media/HELLO.TXT\n" },
    .{ .expect = prompt, .send = "cat /media/HELLO.TXT\n" },
};
const ntfs_steps = media_steps ++ [_]Step{
    .{ .expect = prompt, .send = "cat '/media/Two words.txt'\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};
const iso_steps = media_steps ++ [_]Step{
    .{ .expect = prompt, .send = "cd /media/nested\n" },
    .{ .expect = "cater:/media/NESTED$ ", .send = "pwd\n" },
    .{ .expect = "cater:/media/NESTED$ ", .send = "cat INNER.TXT\n" },
    .{ .expect = "cater:/media/NESTED$ ", .send = "cat ../HELLO.TXT\n" },
    .{ .expect = "cater:/media/NESTED$ ", .send = "poweroff\n" },
};

/// Check the fixture contents independently of echoed command lines.
pub fn verifyMedia(log: []const u8, ntfs: bool) !void {
    const mount = if (ntfs) "Mounted /media (ntfs, read-only)" else "Mounted /media (iso9660, read-only)";
    const required = [_][]const u8{
        mount,
        "- BLOCKS.BIN\r\n",
        "- EMPTY.TXT\r\n",
        "- HELLO.TXT\r\n",
        "chmod: /media/HELLO.TXT: read-only filesystem",
        "sh: cannot open: /media/HELLO.TXT:",
        "cat /media/EMPTY.TXT\r\ncater:/$ ",
        "1cc81d96965c461696522916a912570538e2c23be0f9cbbe890cda8a9f08319b  /data/copied",
    };
    for (required) |marker| {
        if (std.mem.indexOf(u8, log, marker) == null) return error.MissingMediaEvidence;
    }
    if (std.mem.count(u8, log, "\r\nCater import works\r\n") != 3 or
        std.mem.indexOf(u8, log, "KERNEL PANIC:") != null or
        std.mem.indexOf(u8, log, "[USER PANIC]") != null) return error.InvalidMediaContents;
    if (ntfs and std.mem.indexOf(u8, log, "- Two words.txt\r\n") == null) return error.InvalidDirectory;
    if (!ntfs and (std.mem.indexOf(u8, log, "\r\nNested import\r\n") == null or
        std.mem.indexOf(u8, log, "\r\n/media/NESTED\r\n") == null or
        std.mem.indexOf(u8, log, "Z63.TXT") == null)) return error.InvalidDirectory;
}

const msix_steps = [_]Step{
    .{ .expect = prompt, .send = "lspci -v\n" },
    .{ .expect = prompt, .send = "irqstat\n" },
    .{ .expect = prompt, .send = "ping -I eth0\n" },
    .{ .expect = prompt, .send = "ping -I eth1\n" },
    .{ .expect = prompt, .send = "ping -I eth2\n" },
    .{ .expect = prompt, .send = "ping -I eth3\n" },
    .{ .expect = prompt, .send = "irqstat\n" },
    .{ .expect = prompt, .send = "cat /proc/interrupts\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};

const offline_steps = routing_steps ++ [_]Step{
    .{ .expect = prompt, .send = "netinfo -a\n" },
    .{ .expect = prompt, .send = "netinfo -a -r\n" },
    .{ .expect = prompt, .send = "netinfo -r 192.0.2.1\n" },
    .{ .expect = prompt, .send = "netinfo -r 224.0.0.1\n" },
    .{ .expect = prompt, .send = "busybox ip addr show dev lo\n" },
    .{ .expect = prompt, .send = "irqstat\n" },
    .{ .expect = prompt, .send = "/usr/bin/busybox ip -6 route show table all\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};

const link_steps = [_]Step{
    .{ .expect = prompt, .send = "musl-test --links-inventory\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-inventory\n" },
    .{ .expect = prompt, .send = "musl-test --links-binding\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-binding\n" },
    .{ .expect = prompt, .send = "musl-test --links-routing\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-routing\n" },
    .{ .expect = prompt, .send = "musl-test --links-isolation\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-isolation\n" },
    .{ .expect = prompt, .send = "musl-test --links-parallel\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-parallel\n" },
    .{ .expect = prompt, .send = "musl-test --links-records\n" },
    .{ .expect = prompt, .send = "dynamic-test --links-records\n" },
} ++ routing_steps ++ [_]Step{
    .{ .expect = prompt, .send = "netinfo -a\n" },
    .{ .expect = prompt, .send = "ping -I eth0\n" },
    .{ .expect = prompt, .send = "ping -I eth1\n" },
    .{ .expect = prompt, .send = "ping -6 -I eth1 fec1::2\n" },
    .{ .expect = prompt, .send = "udp -I eth1 --info 10.42.0.2 53535 secondary-datagram\n" },
    .{ .expect = prompt, .send = "busybox ifconfig eth1\n" },
    .{ .expect = prompt, .send = "busybox route -n\n" },
    .{ .expect = prompt, .send = "busybox route -A inet6 -n\n" },
    .{ .expect = prompt, .send = "busybox arp -an\n" },
    .{ .expect = prompt, .send = "netinfo -r -i eth1 192.0.2.1\n" },
    .{ .expect = prompt, .send = "netinfo -r fe80::2%eth1\n" },
    .{ .expect = prompt, .send = "netinfo -r 10.42.255.255\n" },
    .{ .expect = prompt, .send = "netinfo -r ff02::1%eth1\n" },
    .{ .expect = prompt, .send = "busybox ip link show dev eth1\n" },
    .{ .expect = prompt, .send = "busybox ip addr show dev eth1\n" },
    .{ .expect = prompt, .send = "/usr/bin/busybox ip route show dev eth1\n" },
    .{ .expect = prompt, .send = "busybox ip -6 route get fec1::2\n" },
    .{ .expect = prompt, .send = "busybox ip neigh\n" },
    .{ .expect = prompt, .send = "lspci -v\n" },
    .{ .expect = prompt, .send = "irqstat -n 2 -d 10ms\n" },
    .{ .expect = prompt, .send = "cat /proc/interrupts\n" },
    .{ .expect = prompt, .send = "netstat -6t\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};

const group_steps = [_]Step{
    .{ .expect = prompt, .send = "musl-test --group-link\n" },
    .{ .expect = prompt, .send = "dynamic-test --group-link\n" },
    .{ .expect = prompt, .send = "netstat -g\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
};

const fat_setup = [_]Step{
    .{ .expect = prompt, .send = "mkdir /data/mail\n" },
    .{ .expect = prompt, .send = "mkdir /data/archive\n" },
    .{ .expect = prompt, .send = "echo kept-first > /data/mail/report-with-long-name.txt\n" },
    .{ .expect = prompt, .send = "echo kept-second >> /data/mail/report-with-long-name.txt\n" },
    .{ .expect = prompt, .send = "mv /data/mail /data/archive/saved\n" },
    .{ .expect = prompt, .send = "cat /data/ARCHIVE/Saved/Report-With-Long-Name.TXT\n" },
    .{ .expect = "kept-first\r\nkept-second\r\n" },
    .{ .expect = prompt, .send = "echo old > /data/temp\n" },
    .{ .expect = prompt, .send = "echo replaced > /data/new\n" },
    .{ .expect = prompt, .send = "mv /data/new /data/temp\n" },
    .{ .expect = prompt, .send = "cat /data/temp\n" },
    .{ .expect = "replaced\r\n" },
    .{ .expect = prompt, .send = "echo 'job auto never /bin/busybox sleep 90' > /tmp/config\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/config\n" },
    .{ .expect = "loaded 1 services" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

const fat_restore = [_]Step{
    .{ .expect = prompt, .send = "/usr/gnu/busybox cat /data/archive/saved/report-with-long-name.txt\n" },
    .{ .expect = "kept-first\r\nkept-second\r\n" },
    .{ .expect = prompt, .send = "svc status job\n" },
    .{ .expect = "starts=1 last=null auto never" },
    .{ .expect = prompt, .send = "cat /data/temp\n" },
    .{ .expect = "replaced\r\n" },
    .{ .expect = prompt, .send = "rm /data/temp\n" },
    .{ .expect = prompt, .send = "mv /data/archive/saved /data/current\n" },
    .{ .expect = prompt, .send = "rmdir /data/archive\n" },
    .{ .expect = prompt, .send = "cat /data/current/report-with-long-name.txt\n" },
    .{ .expect = "kept-first\r\nkept-second\r\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

const ext_setup = [_]Step{
    .{ .expect = prompt, .send = "mkdir /data/tree\n" },
    .{ .expect = prompt, .send = "echo ext-first > /data/tree/text\n" },
    .{ .expect = prompt, .send = "ln /data/tree/text /data/alias\n" },
    .{ .expect = prompt, .send = "ln -s tree/text /data/soft\n" },
    .{ .expect = prompt, .send = "readlink /data/soft\n" },
    .{ .expect = "tree/text" },
    .{ .expect = prompt, .send = "chmod 640 /data/soft\n" },
    .{ .expect = prompt, .send = "ls -ld /data/alias\n" },
    .{ .expect = "- 0640" },
    .{ .expect = prompt, .send = "ln /data/soft /data/alias\n" },
    .{ .expect = "destination exists" },
    .{ .expect = prompt, .send = "chmod 888 /data/alias\n" },
    .{ .expect = "usage: chmod" },
    .{ .expect = prompt, .send = "mkdir /tmp/links\n" },
    .{ .expect = prompt, .send = "ln -s missing /tmp/links/ref\n" },
    .{ .expect = prompt, .send = "ln -sfT unresolved /tmp/links/ref\n" },
    .{ .expect = prompt, .send = "ln -s . /tmp/links/loop\n" },
    .{ .expect = prompt, .send = "cp -r /tmp/links /data/saved\n" },
    .{ .expect = prompt, .send = "ls -l /data/saved/ref\n" },
    .{ .expect = "/data/saved/ref -> unresolved" },
    .{ .expect = prompt, .send = "ln -L /data/soft /data/saved\n" },
    .{ .expect = prompt, .send = "chmod u=rw,g=u-w,o= /data/saved/soft\n" },
    .{ .expect = prompt, .send = "ls -ld /data/saved/soft\n" },
    .{ .expect = "- 0640" },
    .{ .expect = prompt, .send = "rm /data/saved/soft\n" },
    .{ .expect = prompt, .send = "cp /bin/echo /data/run\n" },
    .{ .expect = prompt, .send = "chmod 600 /data/run\n" },
    .{ .expect = prompt, .send = "/data/run denied\n" },
    .{ .expect = "permission denied: /data/run" },
    .{ .expect = prompt, .send = "chmod u=x,go= /data/run\n" },
    .{ .expect = prompt, .send = "echo 'job auto never /bin/busybox sleep 90' > /tmp/config\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/config\n" },
    .{ .expect = "loaded 1 services" },
    .{ .expect = prompt, .send = "musl-test --ext-setup\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

const ext_restore = [_]Step{
    .{ .expect = prompt, .send = "cat /data/recovered\n" },
    .{ .expect = "durable after replay" },
    .{ .expect = prompt, .send = "/usr/gnu/busybox cat /data/soft\n" },
    .{ .expect = "ext-first" },
    .{ .expect = prompt, .send = "svc status job\n" },
    .{ .expect = "starts=1 last=null auto never" },
    .{ .expect = prompt, .send = "dynamic-test --ext-restore\n" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

// Exercise the normal PID 1, which the self-test image replaces with utest.
// Only the configuration and the log on /data can survive the second boot.
const service_boot = [_]Step{
    .{ .expect = "Welcome to Cater!" },
    .{ .expect = prompt, .send = "cat /etc/os-release\n" },
    .{ .expect = "\r\nID=cater\r\n" },
};

// The bundled GNU loader requires AT_RANDOM. The absence configuration
// still exercises both service boots and the shipped musl shell.
const service_gnu = [_]Step{
    .{ .expect = prompt, .send = "getconf GNU_LIBC_VERSION\n" },
    .{ .expect = "\r\nglibc 2.41\r\n" },
};
const service_no_entropy = [_]Step{
    .{ .expect = prompt, .send = "/usr/bin/busybox sh -c 'test ! -e /dev/random && test ! -e /dev/urandom && echo absent'\n" },
    .{ .expect = "\r\nabsent\r\n" },
};

const service_setup = [_]Step{
    .{ .expect = prompt, .send = "/usr/bin/busybox sh -c 'for f in /bin/utest /bin/*-test /lib/libplugin.so /lib/libcounter.so; do test ! -e \"$f\" || exit 1; done; echo clean'\n" },
    .{ .expect = "\r\nclean\r\n" },
    .{ .expect = prompt, .send = "svc status\n" },
    .{ .expect = "no services configured" },
    .{ .expect = prompt, .send = "echo 'web auto never requires=logs,gate /bin/busybox sleep 90' > /tmp/config\n" },
    .{ .expect = prompt, .send = "echo 'logs auto on-failure notify /bin/syslogd -O /data/messages' >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo \"gate manual never notify /bin/sh -c '/bin/svc ready gate && exec /bin/busybox sleep 90'\" >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo 'late manual never notify /bin/busybox sleep 90' >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo \"retry auto on-failure /bin/sh -c 'if test -e /tmp/started; then exec /bin/busybox sleep 90; fi; echo x > /tmp/started; exit 2'\" >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo 'job manual always /bin/busybox sleep 90' >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo \"guard manual never /bin/sh -c 'echo poweroff > /tmp/request; exec /bin/sh < /tmp/request'\" >> /tmp/config\n" },
    .{ .expect = prompt, .send = "echo \"stubborn manual never /bin/sh -c 'trap : TERM; while true; do /bin/busybox sleep 90; done'\" >> /tmp/config\n" },
    .{ .expect = prompt, .send = "svc check /tmp/config\n" },
    .{ .expect = "valid configuration: 8 services" },
    .{ .expect = prompt, .send = "svc apply /tmp/config\n" },
    .{ .expect = "loaded 8 services" },
    .{ .expect = prompt, .send = "svc wait logs\n" },
    .{ .expect = "logs running pid=" },
    .{ .expect = prompt, .send = "logger -t startup first-boot\n" },
    .{ .expect = prompt, .send = "svc status web\n" },
    .{ .expect = "web blocked pid=0 starts=0" },
    .{ .expect = "waiting-for=gate" },
    .{ .expect = prompt, .send = "svc wait gate\n" },
    .{ .expect = "svc: ServiceStopped" },
    .{ .expect = prompt, .send = "svc enable gate\n" },
    .{ .expect = "gate starting pid=" },
    .{ .expect = prompt, .send = "svc wait web\n" },
    .{ .expect = "web running pid=" },
    .{ .expect = "starts=1 last=null" },
    .{ .expect = prompt, .send = "svc disable gate\n" },
    .{ .expect = "gate stopping pid=" },
    .{ .expect = prompt, .send = "svc start late\n" },
    .{ .expect = "late starting pid=" },
    .{ .expect = prompt, .send = "svc ready late\n" },
    .{ .expect = "svc: WrongSession" },
    .{ .expect = prompt, .send = "svc wait late\n" },
    .{ .expect = "svc: ServiceFailed" },
    .{ .expect = prompt, .send = "svc status late\n" },
    .{ .expect = "late failed pid=0 starts=1 last=124" },
    .{ .expect = prompt, .send = "svc status web\n" },
    .{ .expect = "web blocked pid=0 starts=1 last=143" },
    .{ .expect = prompt, .send = "svc enable gate\n" },
    .{ .expect = "gate starting pid=" },
    .{ .expect = prompt, .send = "svc wait web\n" },
    .{ .expect = "web running pid=" },
    .{ .expect = "starts=2 last=143" },
    .{ .expect = prompt, .send = "svc status retry\n" },
    .{ .expect = "retry running pid=" },
    .{ .expect = "starts=2 last=2 auto on-failure" },
    .{ .expect = prompt, .send = "svc start job\n" },
    .{ .expect = "job running pid=" },
    .{ .expect = prompt, .send = "svc restart job\n" },
    .{ .expect = "job stopping pid=" },
    .{ .expect = prompt, .send = "busybox sleep 0.3\n" },
    .{ .expect = prompt, .send = "svc status job\n" },
    .{ .expect = "job running pid=" },
    .{ .expect = "starts=2 last=143 manual always" },
    .{ .expect = prompt, .send = "svc stop job\n" },
    .{ .expect = "job stopping pid=" },
    .{ .expect = prompt, .send = "svc start guard\n" },
    .{ .expect = "guard running pid=" },
    .{ .expect = prompt, .send = "svc start stubborn\n" },
    .{ .expect = "stubborn running pid=" },
    .{ .expect = prompt, .send = "busybox sleep 0.25\n" },
    .{ .expect = prompt, .send = "svc stop stubborn\n" },
    .{ .expect = "stubborn stopping pid=" },
    .{ .expect = prompt, .send = "busybox sleep 1.25\n" },
    .{ .expect = prompt, .send = "svc status stubborn\n" },
    .{ .expect = "stubborn stopped pid=0 starts=1 last=137" },
    .{ .expect = prompt, .send = "cat /tmp/guard.log\n" },
    .{ .expect = "Powering off Cater..." },
    .{ .expect = prompt, .send = "svc status guard\n" },
    .{ .expect = "guard stopped pid=0 starts=1 last=0" },
    .{ .expect = prompt, .send = "svc status missing\n" },
    .{ .expect = "svc: UnknownService" },
    .{ .expect = prompt, .send = "echo 'bad auto never relative' > /tmp/bad\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/bad\n" },
    .{ .expect = "svc: line 1: AbsolutePathRequired" },
    .{ .expect = prompt, .send = "echo 'one auto never requires=two /bin/sh' > /tmp/cycle\n" },
    .{ .expect = prompt, .send = "echo 'two auto never requires=one /bin/sh' >> /tmp/cycle\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/cycle\n" },
    .{ .expect = "svc: line 2: DependencyCycle" },
    .{ .expect = prompt, .send = "svc reload\n" },
    .{ .expect = "loaded 8 services" },
    .{ .expect = prompt, .send = "exit\n" },
    .{ .expect = "init: /bin/sh exited" },
    .{ .expect = prompt, .send = "svc status job\n" },
    .{ .expect = "job stopped pid=0 starts=2 last=143" },
    .{ .expect = prompt, .send = "svc status retry\n" },
    .{ .expect = "starts=2 last=2 auto on-failure" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

const service_restore = [_]Step{
    .{ .expect = prompt, .send = "svc wait web\n" },
    .{ .expect = "web running pid=" },
    .{ .expect = "starts=1 last=null auto never" },
    .{ .expect = prompt, .send = "svc status gate\n" },
    .{ .expect = "starts=1 last=null auto never notify" },
    .{ .expect = prompt, .send = "svc status logs\n" },
    .{ .expect = "logs running pid=" },
    .{ .expect = "starts=1 last=null auto on-failure" },
    .{ .expect = prompt, .send = "svc status job\n" },
    .{ .expect = "job stopped pid=0 starts=0" },
    .{ .expect = prompt, .send = "busybox sleep 0.25\n" },
    .{ .expect = prompt, .send = "logger -t startup second-boot\n" },
    .{ .expect = prompt, .send = "busybox sleep 1\n" },
    .{ .expect = prompt, .send = "cat /data/messages\n" },
    .{ .expect = "first-boot" },
    .{ .expect = "second-boot" },
    .{ .expect = prompt, .send = "svc restart logs\n" },
    .{ .expect = "logs stopping pid=" },
    .{ .expect = prompt, .send = "svc wait web\n" },
    .{ .expect = "web running pid=" },
    .{ .expect = "starts=2 last=143 auto never" },
    .{ .expect = prompt, .send = "svc status retry\n" },
    .{ .expect = "starts=2 last=2 auto on-failure" },
    .{ .expect = prompt, .send = "echo 'invalid' > /data/services.conf\n" },
    .{ .expect = prompt, .send = "svc reload\n" },
    .{ .expect = "svc: line 1: InvalidService" },
    .{ .expect = prompt, .send = "svc disable logs\n" },
    .{ .expect = "svc: ConfigurationChanged" },
    .{ .expect = prompt, .send = "svc status logs\n" },
    .{ .expect = "logs running pid=" },
    .{ .expect = prompt, .send = "echo 'dead auto always notify /no-program' > /tmp/badexec\n" },
    .{ .expect = prompt, .send = "echo 'client auto always requires=dead /bin/busybox sleep 90' >> /tmp/badexec\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/badexec\n" },
    .{ .expect = "loaded 2 services" },
    .{ .expect = prompt, .send = "busybox sleep 5\n" },
    .{ .expect = prompt, .send = "svc status dead\n" },
    .{ .expect = "dead failed pid=0 starts=5 last=127" },
    .{ .expect = prompt, .send = "svc status client\n" },
    .{ .expect = "client blocked pid=0 starts=0 last=null" },
    .{ .expect = "waiting-for=dead" },
    .{ .expect = prompt, .send = "echo '# empty' > /tmp/empty\n" },
    .{ .expect = prompt, .send = "svc apply /tmp/empty\n" },
    .{ .expect = "loaded 0 services" },
    .{ .expect = prompt, .send = "svc status\n" },
    .{ .expect = "no services configured" },
    .{ .expect = prompt, .send = "poweroff\n" },
    .{ .expect = "Powering off Cater..." },
};

fn exchangeRead(comptime target: []const u8, comptime source: []const u8) [4]Step {
    const path = "/data/" ++ source;
    return .{
        .{ .expect = prompt, .send = "cat " ++ path ++ ".txt\n" },
        .{ .expect = "\r\nfrom-" ++ source ++ "\r\n" },
        .{ .expect = prompt, .send = path ++ ".elf ran-" ++ source ++ "\n" },
        .{ .expect = if (std.mem.eql(u8, source, target))
            "\r\nran-" ++ source ++ "\r\n"
        else
            "sh: cannot execute " ++ path ++ ".elf (invalid format or wrong architecture)" },
    };
}

/// Only an opaque run ID can select the shared scratch disk.
pub const Exchange = struct {
    phase: enum { save, check },
    id: []const u8,

    /// Avoid absolute paths, drive option separators and directory traversal.
    pub fn parse(phase: []const u8, id: []const u8) !Exchange {
        if (id.len != 32) return error.InvalidExchange;
        for (id) |byte| if (!std.ascii.isHex(byte)) return error.InvalidExchange;
        return .{
            .phase = std.meta.stringToEnum(@FieldType(Exchange, "phase"), phase) orelse return error.InvalidExchange,
            .id = id,
        };
    }

    /// Writers also execute their on-disk copy before releasing the image.
    pub fn script(self: Exchange, comptime target: []const u8) Script {
        const path = "/data/" ++ target;
        const end = [_]Step{ .{ .expect = prompt, .send = "poweroff\n" }, .{ .expect = "Powering off Cater..." } };
        const save = comptime [_]Step{
            .{ .expect = prompt, .send = "echo from-" ++ target ++ " > " ++ path ++ ".txt\n" },
            .{ .expect = prompt, .send = "cp /bin/echo " ++ path ++ ".elf\n" },
        } ++ exchangeRead(target, target) ++ end;
        const check = comptime exchangeRead(target, "riscv64") ++ exchangeRead(target, "aarch64") ++ exchangeRead(target, "x86_64") ++ end;
        return .{ .plan = if (self.phase == .save) &save else &check };
    }
};

/// Each run owns one cursor into its accumulated boot transcript.
pub const Script = struct {
    plan: []const Step = &steps,
    index: usize = 0,
    cursor: usize = 0,
    // Keep a second cursor for command echoes. Some subsequent checks
    // include the complete command spelling, so they still need cursor.
    pending: []const u8 = "",
    echo_at: usize = 0,

    /// Check the FAT family through the normal shell and service manager.
    pub fn fatTest(restored: bool) Script {
        return .{ .plan = if (restored) &fat_restore else &fat_setup };
    }

    /// Verify the ext data disk on normal boots, including clean shutdown.
    pub fn extTest(restored: bool) Script {
        return .{ .plan = if (restored) &ext_restore else &ext_setup };
    }

    /// Read an independently formatted image and copy a nonresident file.
    pub fn mediaTest(ntfs: bool) Script {
        return .{ .plan = if (ntfs) &ntfs_steps else &iso_steps };
    }

    /// Check the live PID 1 and a persistent configuration across two normal boots.
    pub fn servicesTest(restored: bool, rng: bool) Script {
        if (restored) return .{ .plan = &service_restore };
        const normal = comptime service_boot ++ service_gnu ++ service_setup;
        const no_entropy = comptime service_boot ++ service_no_entropy ++ service_setup;
        return .{ .plan = if (rng) &normal else &no_entropy };
    }

    /// Verify routing and interface enumeration with no Ethernet device.
    pub fn offlineTest() Script {
        return .{ .plan = &offline_steps };
    }

    /// Compare two shared pins with two devices using independent messages.
    pub fn msixTest() Script {
        return .{ .plan = &msix_steps };
    }

    /// Check independent address domains and simultaneous socket traffic.
    pub fn linksTest() Script {
        return .{ .plan = &link_steps };
    }

    /// Drive both musl clients on an interactive image with a private link.
    pub fn groupTest() Script {
        return .{ .plan = &group_steps };
    }

    /// Check an advertised prefix, two next hops and the discovery counters.
    pub fn ipv6Test() Script {
        return .{ .plan = &ipv6_steps };
    }

    fn sendOne(self: *Script, len: usize) []const u8 {
        self.echo_at = len;
        const byte = self.pending[0..1];
        // A newline or terminal control ends the input. The next step
        // checks its effect, which need not be a literal character echo.
        if (self.pending.len == 1) self.pending = "";
        return byte;
    }

    /// Advance through consecutive output markers until input is needed.
    /// Retain only the possible partial match for the next read.
    pub fn next(self: *Script, output: []const u8) ?[]const u8 {
        if (self.pending.len != 0) {
            if (output.len <= self.echo_at or output[self.echo_at] != self.pending[0]) return null;
            self.pending = self.pending[1..];
            return self.sendOne(output.len);
        }
        while (self.index < self.plan.len) {
            const step = self.plan[self.index];
            const found = std.mem.indexOf(u8, output[self.cursor..], step.expect) orelse {
                self.cursor = @max(self.cursor, output.len -| (step.expect.len - 1));
                return null;
            };
            self.cursor += found + step.expect.len;
            self.index += 1;
            if (step.send.len > 1 and std.mem.eql(u8, step.expect, prompt)) {
                self.pending = step.send;
                return self.sendOne(output.len);
            }
            if (step.send.len != 0) return step.send;
        }
        return null;
    }

    /// Report the first missing prompt if a test boot stalls or exits.
    pub fn missing(self: *const Script) ?[]const u8 {
        if (self.pending.len != 0) return self.pending[0..1];
        return if (self.index < self.plan.len) self.plan[self.index].expect else null;
    }
};

test "service checks select the startup probe for the configured entropy source" {
    const t = std.testing;
    for ([_]bool{ true, false }) |rng| {
        const setup = Script.servicesTest(false, rng).plan;
        const probe = setup[service_boot.len];
        try t.expectEqual(rng, std.mem.indexOf(u8, probe.send, "getconf") != null);
        try t.expectEqual(!rng, std.mem.indexOf(u8, probe.send, "/dev/urandom") != null);
        try t.expectEqualDeep(service_setup[0..], setup[setup.len - service_setup.len ..]);
        try t.expectEqualDeep(service_restore[0..], Script.servicesTest(true, rng).plan);
    }
}

test "serial dialogue preserves prefixes and never sends a command twice" {
    const t = std.testing;
    var script: Script = .{};
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    try output.appendSlice(t.allocator, "old " ++ prompt ++ "[TTY] worker ready\n");
    try t.expect(script.next(output.items) == null);
    for (steps) |step| {
        for (step.expect, 0..) |byte, i| {
            try output.append(t.allocator, byte);
            const input = script.next(output.items);
            if (i + 1 == step.expect.len and step.send.len != 0) {
                if (std.mem.eql(u8, step.expect, prompt) and step.send.len > 1) {
                    try t.expectEqualStrings(step.send[0..1], input.?);
                    for (step.send[0 .. step.send.len - 1], 1..) |echo, j| {
                        try t.expect(script.next(output.items) == null);
                        try output.append(t.allocator, echo);
                        try t.expectEqualStrings(step.send[j..][0..1], script.next(output.items).?);
                    }
                } else try t.expectEqualStrings(step.send, input.?);
            } else try t.expect(input == null);
            try t.expect(script.next(output.items) == null);
        }
    }
    try t.expect(script.missing() == null);
}

test "serial dialogue consumes coalesced reports only in order" {
    const t = std.testing;
    var script: Script = .{};
    const transcript = "stale [TTY] eof ready [TTY] line ready\r\na";
    try t.expectEqualStrings(steps[0].send, script.next(transcript).?);
    try t.expectEqualStrings(steps[1].send, script.next(transcript).?);
    try t.expectEqualStrings(steps[2].expect, script.missing().?);
}

test "a stale, missing or wrong echo cannot release a pending command byte" {
    var script: Script = .{};
    while (!std.mem.eql(u8, steps[script.index].expect, prompt)) script.index += 1;
    const transcript = "echo discard" ++ prompt;
    try std.testing.expectEqualStrings("e", script.next(transcript).?);
    try std.testing.expect(script.next(transcript) == null);
    try std.testing.expectEqualStrings("e", script.missing().?);
    try std.testing.expect(script.next(transcript ++ "x") == null);
    try std.testing.expect(script.next(transcript ++ "xe") == null);
}

test "exchange commands distinguish foreign programs from missing files" {
    const t = std.testing;
    const id = "0123456789abcdef0123456789abcdef";
    try t.expectError(error.InvalidExchange, Exchange.parse("save", "cater-fat32.img"));
    try t.expectError(error.InvalidExchange, Exchange.parse("save", "../" ++ id[3..]));
    try t.expectError(error.InvalidExchange, Exchange.parse("erase", id));
    const plan = (try Exchange.parse("check", id)).script("aarch64").plan;
    try t.expectEqualStrings("\r\nran-aarch64\r\n", plan[7].expect);
    for ([_]usize{ 3, 11 }) |i| try t.expect(std.mem.endsWith(u8, plan[i].expect, "wrong architecture)"));
    try t.expectEqualStrings("poweroff\n", plan[12].send);
}
