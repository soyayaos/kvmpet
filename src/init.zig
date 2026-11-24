//! PID 1 duties in a bare VM that holds nothing but a kernel and this binary:
//! mount /proc, load the network card driver, bring the network up.

const std = @import("std");
const linux = std.os.linux;
const log = @import("main.zig").log;

// The defaults are the addresses QEMU gives a guest in `-netdev user` mode.
// Override them with the kernel parameters PET_IP=address/prefix and PET_GW=address.
const default_ip = "10.0.2.15/24";
const default_gw = "10.0.2.2";
const iface = "eth0";

const RTF_UP = 0x1;
const RTF_GATEWAY = 0x2;

/// struct rtentry from <linux/route.h>: std does not have it.
const Rtentry = extern struct {
    pad1: usize = 0,
    dst: linux.sockaddr.in = .{ .port = 0, .addr = 0 },
    gateway: linux.sockaddr.in,
    genmask: linux.sockaddr.in = .{ .port = 0, .addr = 0 },
    flags: u16,
    pad2: i16 = 0,
    pad3: usize = 0,
    pad4: ?*anyopaque = null,
    metric: i16 = 0,
    dev: ?[*:0]const u8 = null,
    mtu: usize = 0,
    window: usize = 0,
    irtt: u16 = 0,
};

pub fn setup(environ: std.process.Environ) void {
    // The pet needs /proc: /proc/net/dev tells it how many packets have arrived.
    _ = linux.mkdir("/proc", 0o755);
    _ = linux.mount("proc", "/proc", "proc", 0, 0);

    loadModules();

    const ip = environ.getPosix("PET_IP") orelse default_ip;
    const gw = environ.getPosix("PET_GW") orelse default_gw;
    if (network(ip, gw)) {
        log("Network is up: {s} {s}, gateway {s}.", .{ iface, ip, gw });
    } else |err| {
        log("Network setup failed ({s} {s}, gateway {s}): {t}.", .{ iface, ip, gw, err });
    }
}

/// Modules sit in the image as /modules/00.ko, /modules/01.ko, … in load order.
/// With the driver built into the kernel there are no module files and nothing to load.
fn loadModules() void {
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        var path_buf: [32]u8 = undefined;
        const path = std.mem.printSentinel(&path_buf, "/modules/{d:0>2}.ko", .{i}, 0) catch return;
        const fd = linux.open(path, .{ .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) return;
        const rc = linux.syscall3(.finit_module, fd, @intFromPtr(@as([*:0]const u8, "")), 0);
        _ = linux.close(@intCast(fd));
        switch (linux.errno(rc)) {
            .SUCCESS, .EXIST => {},
            else => |err| log("Module {s} failed to load: {t}.", .{ path, err }),
        }
    }
}

fn network(ip_text: []const u8, gw_text: []const u8) !void {
    const ip_part, const prefix_part = std.mem.cutScalar(u8, ip_text, '/') orelse return error.BadAddress;
    const ip = try parseIp(ip_part);
    const prefix = try std.fmt.parseInt(u8, prefix_part, 10);
    if (prefix > 32) return error.BadAddress;
    const gw = try parseIp(gw_text);
    const mask: u32 = @truncate(@as(u64, 0xffff_ffff) << @intCast(32 - prefix));

    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.Socket;
    const sock: linux.fd_t = @intCast(rc);
    defer _ = linux.close(sock);

    try bringUp(sock, "lo");

    // The driver does not register the card instantly: wait for it for up to five seconds.
    var probe = ifreq(iface);
    var tries: u32 = 0;
    while (linux.errno(linux.ioctl(sock, linux.SIOCGIFFLAGS, @intFromPtr(&probe))) != .SUCCESS) : (tries += 1) {
        if (tries == 50) return error.NoInterface;
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_ms }, null);
    }

    var req = ifreq(iface);
    req.ifru.addr = inAddr(ip);
    try ioctl(sock, linux.SIOCSIFADDR, &req);
    req.ifru.netmask = inAddr(std.mem.nativeToBig(u32, mask));
    try ioctl(sock, linux.SIOCSIFNETMASK, &req);
    try bringUp(sock, iface);

    var route: Rtentry = .{
        .gateway = .{ .port = 0, .addr = gw },
        .flags = RTF_UP | RTF_GATEWAY,
    };
    try ioctl(sock, linux.SIOCADDRT, &route);
}

fn bringUp(sock: linux.fd_t, name: []const u8) !void {
    var req = ifreq(name);
    try ioctl(sock, linux.SIOCGIFFLAGS, &req);
    req.ifru.flags.UP = true;
    req.ifru.flags.RUNNING = true;
    try ioctl(sock, linux.SIOCSIFFLAGS, &req);
}

fn ioctl(fd: linux.fd_t, request: u32, arg: anytype) !void {
    if (linux.errno(linux.ioctl(fd, request, @intFromPtr(arg))) != .SUCCESS) return error.Ioctl;
}

fn ifreq(name: []const u8) linux.ifreq {
    var req = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..name.len], name);
    return req;
}

fn inAddr(addr: u32) linux.sockaddr {
    const in: linux.sockaddr.in = .{ .port = 0, .addr = addr };
    var generic: linux.sockaddr = undefined;
    @memcpy(std.mem.asBytes(&generic), std.mem.asBytes(&in));
    return generic;
}

/// "10.0.2.15" → the address in network byte order.
fn parseIp(text: []const u8) !u32 {
    var bytes: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&bytes) |*b| b.* = try std.fmt.parseInt(u8, parts.next() orelse return error.BadAddress, 10);
    if (parts.next() != null) return error.BadAddress;
    return @bitCast(bytes);
}
