//! kvmpet: a virtual pet that lives in a virtual machine and feeds on
//! network packets. A single static binary without libc: it runs both as
//! PID 1 in a bare KVM machine (just a kernel and this file) and as a regular service.
//!
//!   GET /     look at the pet
//!   GET /pet  pet it

const std = @import("std");
const linux = std.os.linux;
const init = @import("init.zig");

const default_port = 8080; // overridden by the PET_PORT variable
const tick_ms = 10 * 1000; // one step of life: each tick costs the pet one point of food and one of mood
const thought_every = 12; // ticks between thoughts spoken aloud
const hungry_below = 20;

const names = [_][]const u8{
    "Bagel", "Pixel",  "Byte",   "Rivet",  "Donut",
    "Sock",  "Muffin", "Buffer", "Widget", "Pickle",
};

const thoughts = [_][]const u8{
    "I wonder if there is life outside the hypervisor.",
    "Counted interrupts to fall asleep. Lost count at the timer.",
    "Dreamt I was a container. Woke up in a cold sweat.",
    "They say real hardware exists somewhere. Fairy tales, probably.",
    "SYN packets are the crunchiest.",
    "ARP requests are like sunflower seeds: tiny, but I can't stop.",
    "Lost packets go to heaven. Or to /dev/null.",
    "Haven't crashed once today. Proud of myself.",
    "Human, what is 'prod'? Am I allowed there?",
    "Who watches the watchdog timer?",
};

var prng: std.Random.DefaultPrng = undefined;
var is_init = false;

const Text = struct {
    buf: [2048]u8 = undefined,
    len: usize = 0,

    fn print(self: *Text, comptime fmt: []const u8, args: anytype) void {
        const written = std.mem.print(self.buf[self.len..], fmt, args) catch return;
        self.len += written.len;
    }

    fn slice(self: *const Text) []const u8 {
        return self.buf[0..self.len];
    }
};

/// A line to the console: the serial port in a bare VM, the journal under systemd.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    var line: Text = .{};
    line.print(fmt ++ "\n", args);
    _ = linux.write(1, line.slice().ptr, line.len);
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    log(fmt, args);
    // PID 1 must not exit: the kernel would panic. Power the machine off instead.
    if (is_init) _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    linux.exit(1);
}

fn ok(rc: usize) bool {
    return linux.errno(rc) == .SUCCESS;
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

/// A random string from the list, but not the one picked last time.
fn pick(list: []const []const u8, previous: []const u8) []const u8 {
    while (true) {
        const item = list[prng.random().uintLessThan(usize, list.len)];
        if (item.ptr != previous.ptr) return item;
    }
}

/// Packets received on all network interfaces since boot.
fn rxPackets() u64 {
    const fd = linux.open("/proc/net/dev", .{ .CLOEXEC = true }, 0);
    if (!ok(fd)) return 0;
    defer _ = linux.close(@intCast(fd));
    var buf: [4096]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (!ok(n)) return 0;

    // Interface line: "  eth0: <bytes> <packets> …"
    var total: u64 = 0;
    var lines = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (lines.next()) |line| {
        _, const counters = std.mem.cutScalar(u8, line, ':') orelse continue;
        var columns = std.mem.tokenizeScalar(u8, counters, ' ');
        _ = columns.next();
        total += std.fmt.parseInt(u64, columns.next() orelse continue, 10) catch 0;
    }
    return total;
}

fn ageText(buf: *[24]u8, ms: i64) []const u8 {
    const sec = @divTrunc(ms, 1000);
    const result = if (sec < 120)
        std.mem.print(buf, "{d} s", .{sec})
    else if (sec < 2 * 3600)
        std.mem.print(buf, "{d} min", .{@divTrunc(sec, 60)})
    else
        std.mem.print(buf, "{d} h", .{@divTrunc(sec, 3600)});
    return result catch "";
}

fn bar(value: u8) [10]u8 {
    var cells: [10]u8 = undefined;
    for (&cells, 0..) |*cell, i| cell.* = if (i < (value + 5) / 10) '#' else '-';
    return cells;
}

const Pet = struct {
    name: []const u8,
    generation: u32,
    born_ms: i64,
    thought: []const u8,
    rx_seen: u64,
    food: u8 = 60,
    mood: u8 = 60,
    eaten: u64 = 0,
    visits: u32 = 0,
    ticks: u32 = 0,
    late_name: []const u8,
    late_age_ms: i64,

    /// `late` is the predecessor that just died; the first pet has none.
    fn born(late: ?*const Pet) Pet {
        const now = nowMs();
        return .{
            .name = pick(&names, if (late) |pet| pet.name else ""),
            .generation = if (late) |pet| pet.generation + 1 else 1,
            .born_ms = now,
            .thought = pick(&thoughts, ""),
            .rx_seen = rxPackets(),
            .late_name = if (late) |pet| pet.name else "",
            .late_age_ms = if (late) |pet| now - pet.born_ms else 0,
        };
    }

    /// Every network packet that reaches the machine is one point of food.
    fn eat(self: *Pet) void {
        const rx = rxPackets();
        const fresh = rx -| self.rx_seen;
        self.rx_seen = rx;
        self.eaten += fresh;
        self.food = @intCast(@min(100, self.food + fresh));
    }

    fn tick(self: *Pet) void {
        self.eat();
        const was_hungry = self.food < hungry_below;
        self.food -|= 1;
        self.mood -|= 1;
        self.ticks += 1;

        if (self.food == 0) {
            var age_buf: [24]u8 = undefined;
            log("{s} died of network silence at the age of {s}.", .{ self.name, ageText(&age_buf, nowMs() - self.born_ms) });
            // Through a temporary: born reads the dead pet's fields while building the new one.
            const next = born(self);
            self.* = next;
            log("{s} was born. Generation {d}.", .{ self.name, self.generation });
            return;
        }
        if (!was_hungry and self.food < hungry_below) {
            log("{s} is hungry. Send packets: curl, ping, anything.", .{self.name});
        }
        if (self.ticks % thought_every == 0) {
            self.thought = pick(&thoughts, self.thought);
            log("{s} thinks: \"{s}\"", .{ self.name, self.thought });
        }
    }

    fn page(self: *const Pet, out: *Text) void {
        const face, const state = if (self.food < hungry_below)
            .{ ">.<", "hungry, waiting for packets" }
        else if (self.mood < 30)
            .{ ";.;", "sad, nobody has petted it for a while" }
        else if (self.mood >= 70)
            .{ "^.^", "happy" }
        else
            .{ "o.o", "calm" };

        var age_buf: [24]u8 = undefined;
        const food_bar = bar(self.food);
        const mood_bar = bar(self.mood);
        out.print(
            \\
            \\   /\_/\     {s}
            \\  ( {s} )    generation {d}, age {s}
            \\   > ^ <     {s}
            \\
            \\  food  [{s}] {d: >3}
            \\  mood  [{s}] {d: >3}
            \\
            \\  Packets eaten: {d}. Visits: {d}.
            \\  Thinks: "{s}"
            \\
        , .{
            self.name,       face,
            self.generation, ageText(&age_buf, nowMs() - self.born_ms),
            state,           &food_bar,
            self.food,       &mood_bar,
            self.mood,       self.eaten,
            self.visits,     self.thought,
        });
        if (self.late_name.len > 0) {
            out.print("  Predecessor: {s}, lived {s}.\n", .{ self.late_name, ageText(&age_buf, self.late_age_ms) });
        }
        out.print(
            \\
            \\  Food is any network packet, this request included.
            \\  To pet: /pet
            \\
        , .{});
    }
};

fn send(conn: linux.fd_t, data: []const u8) void {
    var sent: usize = 0;
    while (sent < data.len) {
        // NOSIGNAL: if the guest is already gone we get an error, not a SIGPIPE that kills the service.
        const n = linux.sendto(conn, data[sent..].ptr, data.len - sent, linux.MSG.NOSIGNAL, null, 0);
        if (!ok(n)) return;
        sent += n;
    }
}

fn serve(conn: linux.fd_t, ip: [4]u8, pet: *Pet) void {
    // A silent guest must not pause the pet's life for more than two seconds.
    const timeout: linux.timeval = .{ .sec = 2, .usec = 0 };
    _ = linux.setsockopt(conn, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval));

    var request: [4096]u8 = undefined;
    const n = linux.read(conn, &request, request.len);
    if (!ok(n)) return;
    var words = std.mem.tokenizeAny(u8, request[0..n], " \r\n");
    _ = words.next(); // method
    const path = words.next() orelse return;

    pet.eat();
    var status: []const u8 = "200 OK";
    var body: Text = .{};
    if (std.mem.eql(u8, path, "/")) {
        pet.visits += 1;
        log("A visit from {d}.{d}.{d}.{d}.", .{ ip[0], ip[1], ip[2], ip[3] });
        pet.page(&body);
    } else if (std.mem.eql(u8, path, "/pet")) {
        pet.visits += 1;
        pet.mood = @min(100, pet.mood + 15);
        log("{d}.{d}.{d}.{d} petted {s}. Mood {d}.", .{ ip[0], ip[1], ip[2], ip[3], pet.name, pet.mood });
        pet.page(&body);
        body.print("\n  {s} is pleased: it got petted. Purr.\n", .{pet.name});
    } else {
        status = "404 Not Found";
        body.print("{s} sniffed this address and found nothing. Try / or /pet.\n", .{pet.name});
    }

    var head: Text = .{};
    head.print("HTTP/1.1 {s}\r\nContent-Type: text/plain; charset=utf-8\r\n" ++
        "Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len });
    send(conn, head.slice());
    send(conn, body.slice());
}

fn listenOn(port: u16) !linux.fd_t {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (!ok(rc)) return error.Socket;
    const fd: linux.fd_t = @intCast(rc);
    const on: u32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&on), @sizeOf(u32));
    const addr: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    if (!ok(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)))) return error.Bind;
    if (!ok(linux.listen(fd, 16))) return error.Listen;
    return fd;
}

pub fn main(minimal: std.process.Init.Minimal) void {
    is_init = linux.getpid() == 1;
    if (is_init) init.setup(minimal.environ);

    var seed: u64 = 0;
    _ = linux.getrandom(std.mem.asBytes(&seed), @sizeOf(u64), 0);
    prng = .init(seed);

    const port = if (minimal.environ.getPosix("PET_PORT")) |text|
        std.fmt.parseInt(u16, text, 10) catch fatal("PET_PORT={s} is not a port number.", .{text})
    else
        default_port;
    const listener = listenOn(port) catch |err| fatal("Cannot listen on port {d}: {t}.", .{ port, err });

    var pet = Pet.born(null);
    log("{s} was born and listens on port {d}. Feed it packets.", .{ pet.name, port });

    var next_tick = nowMs() + tick_ms;
    while (true) {
        var fds = [1]linux.pollfd{.{ .fd = listener, .events = linux.POLL.IN }};
        const ready = linux.poll(&fds, 1, @intCast(@max(0, next_tick - nowMs())));
        if (nowMs() >= next_tick) {
            pet.tick();
            next_tick = nowMs() + tick_ms;
        }
        if (!ok(ready) or ready == 0) continue;

        var peer: linux.sockaddr.in = undefined;
        var peer_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        const conn = linux.accept4(listener, @ptrCast(&peer), &peer_len, linux.SOCK.CLOEXEC);
        if (!ok(conn)) continue;
        serve(@intCast(conn), @bitCast(peer.addr), &pet);
        _ = linux.close(@intCast(conn));
    }
}
