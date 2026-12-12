//! Network plumbing: deadline-bound stream reads, hostname resolution that
//! returns the addresses to be policy-checked, TCP connect, a TLS probe and a
//! DNS UDP/TCP transport. Everything honours a wall-clock deadline.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Client = @import("tls_client.zig");
const dns = @import("dns.zig");

pub fn deadlineIn(io: Io, ms: u32) Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromMilliseconds(ms), .clock = .awake });
}

pub fn nowNs(io: Io) i96 {
    return Io.Clock.awake.now(io).toNanoseconds();
}

/// Elapsed nanoseconds -> tenths of a millisecond for printing.
pub fn tenthsMs(ns: i96) i64 {
    return @intCast(@divTrunc(ns, 100_000));
}

// ---------------------------------------------------------------- reader

/// Reads from a connected socket with a hard deadline (error.Timeout).
pub const TimedReader = struct {
    io: Io,
    handle: net.Socket.Handle,
    deadline: Io.Clock.Timestamp,
    interface: Io.Reader,
    err: ?anyerror = null,

    pub fn init(stream: net.Stream, io: Io, buffer: []u8, deadline: Io.Clock.Timestamp) TimedReader {
        return .{
            .io = io,
            .handle = stream.socket.handle,
            .deadline = deadline,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn recv(self: *TimedReader, dest: []u8) Io.Reader.Error!usize {
        var msg: [1]net.IncomingMessage = .{.init};
        const res = self.io.operateTimeout(.{ .net_receive = .{
            .socket_handle = self.handle,
            .message_buffer = &msg,
            .data_buffer = dest,
            .flags = .{},
        } }, .{ .deadline = self.deadline }) catch |e| {
            self.err = e;
            return error.ReadFailed;
        };
        const maybe_err, const count = res.net_receive;
        if (maybe_err) |e| {
            self.err = e;
            return error.ReadFailed;
        }
        if (count == 0 or msg[0].data.len == 0) return error.EndOfStream;
        return msg[0].data.len;
    }

    fn streamImpl(io_r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = try self.recv(dest);
        w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const self: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        for (data) |d| if (d.len > 0) return self.recv(d);
        if (io_r.seek == io_r.end) {
            io_r.seek = 0;
            io_r.end = 0;
        }
        const dest = io_r.buffer[io_r.end..];
        if (dest.len == 0) return error.ReadFailed;
        const n = try self.recv(dest);
        io_r.end += n;
        return 0;
    }
};

// --------------------------------------------------------------- resolve

pub const ResolveError = error{ UnknownHost, NoAddress, Canceled, OutOfMemory, LookupFailed };

/// Resolves `host` (IP literal or name) to addresses carrying `port`. At most
/// 16 addresses are returned. The caller MUST run the policy on the result.
pub fn resolve(a: Allocator, io: Io, host: []const u8, port: u16) ResolveError![]net.IpAddress {
    var out: std.ArrayList(net.IpAddress) = .empty;
    errdefer out.deinit(a);
    if (net.IpAddress.parse(host, port)) |ip| {
        try out.append(a, ip);
        return out.toOwnedSlice(a);
    } else |_| {}
    const hn = net.HostName.init(host) catch return error.UnknownHost;
    var qbuf: [32]net.HostName.LookupResult = undefined;
    var q: Io.Queue(net.HostName.LookupResult) = .init(&qbuf);
    var fut = io.async(net.HostName.lookup, .{ hn, io, &q, net.HostName.LookupOptions{ .port = port } });
    defer _ = fut.cancel(io) catch {};
    while (q.getOne(io)) |r| switch (r) {
        .address => |ad| if (out.items.len < 16) try out.append(a, ad),
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {
            fut.await(io) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                error.UnknownHostName => return error.UnknownHost,
                else => if (out.items.len == 0) return error.LookupFailed,
            };
        },
    }
    if (out.items.len == 0) return error.NoAddress;
    return out.toOwnedSlice(a);
}

const ConnectResult = net.IpAddress.ConnectError!net.Stream;
const ConnSel = Io.Select(union(enum) { conn: ConnectResult, timer: Io.Cancelable!void });

fn doConnect(io: Io, addr: net.IpAddress) ConnectResult {
    return addr.connect(io, .{ .mode = .stream });
}

fn doSleep(io: Io, ms: u32) Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

/// TCP connect with a hard timeout. Zig 0.16's posix backend panics on
/// `ConnectOptions.timeout`, so race the connect against a timer instead.
pub fn connectTimed(io: Io, addr: net.IpAddress, timeout_ms: u32) !net.Stream {
    var buf: [2]ConnSel.Union = undefined;
    var sel = ConnSel.init(io, &buf);
    sel.concurrent(.conn, doConnect, .{ io, addr }) catch return addr.connect(io, .{ .mode = .stream });
    sel.concurrent(.timer, doSleep, .{ io, timeout_ms }) catch {
        drainSelect(&sel, io);
        return error.Timeout;
    };
    const first = sel.await() catch |e| {
        drainSelect(&sel, io);
        return e;
    };
    switch (first) {
        .conn => |r| {
            sel.cancelDiscard();
            return r;
        },
        .timer => {
            drainSelect(&sel, io);
            return error.Timeout;
        },
    }
}

/// Cancels outstanding tasks and closes any stream a late connect produced.
fn drainSelect(sel: *ConnSel, io: Io) void {
    while (sel.cancel()) |late| switch (late) {
        .conn => |r| if (r) |st| st.close(io) else |_| {},
        .timer => {},
    };
}

pub fn connectAny(io: Io, addrs: []const net.IpAddress, timeout_ms: u32) !struct { stream: net.Stream, addr: net.IpAddress } {
    var last: anyerror = error.NoAddress;
    for (addrs, 0..) |ad, i| {
        if (i >= 8) break;
        const s = connectTimed(io, ad, timeout_ms) catch |e| {
            if (e == error.Canceled) return e;
            last = e;
            continue;
        };
        return .{ .stream = s, .addr = ad };
    }
    return last;
}

// ------------------------------------------------------------ connection

pub const Conn = struct {
    gpa: Allocator,
    io: Io,
    stream: net.Stream,
    timed: TimedReader,
    sw: net.Stream.Writer,
    bufs: []u8,
    tls: ?Client = null,
    sink: Client.CertSink,
    alert: std.crypto.tls.Alert = undefined,

    const B = Client.min_buffer_len;

    pub fn create(gpa: Allocator, io: Io, stream: net.Stream, deadline: Io.Clock.Timestamp) !*Conn {
        const self = try gpa.create(Conn);
        errdefer gpa.destroy(self);
        const bufs = try gpa.alloc(u8, B * 4);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .stream = stream,
            .timed = TimedReader.init(stream, io, bufs[0..B], deadline),
            .sw = net.Stream.Writer.init(stream, io, bufs[B .. 2 * B]),
            .bufs = bufs,
            .sink = .{ .gpa = gpa },
        };
        return self;
    }

    pub fn destroy(self: *Conn) void {
        self.stream.close(self.io);
        self.sink.deinit();
        self.gpa.free(self.bufs);
        self.gpa.destroy(self);
    }

    /// TLS handshake without verification (the caller inspects the captured
    /// chain). `sni` null (IP literal) sends no server_name.
    pub fn startTls(self: *Conn, sni: ?[]const u8) !void {
        var entropy: [Client.Options.entropy_len]u8 = undefined;
        self.io.randomSecure(&entropy) catch self.io.random(&entropy);
        self.tls = Client.init(&self.timed.interface, &self.sw.interface, .{
            .host = if (sni) |h| .{ .sni_only = h } else .no_verification,
            .ca = .no_verification,
            .write_buffer = self.bufs[2 * B .. 3 * B],
            .read_buffer = self.bufs[3 * B .. 4 * B],
            .entropy = &entropy,
            .realtime_now = Io.Timestamp.now(self.io, .real),
            .allow_truncation_attacks = true,
            .cert_sink = &self.sink,
            .alert = &self.alert,
        }) catch |e| {
            if (e == error.ReadFailed or e == error.EndOfStream) {
                if (self.timed.err) |te| return te;
            }
            return e;
        };
    }

    pub fn reader(self: *Conn) *Io.Reader {
        return if (self.tls) |*t| &t.reader else &self.timed.interface;
    }

    pub fn writer(self: *Conn) *Io.Writer {
        return if (self.tls) |*t| &t.writer else &self.sw.interface;
    }

    pub fn flush(self: *Conn) !void {
        if (self.tls) |*t| try t.writer.flush();
        try self.sw.interface.flush();
    }

    pub fn setDeadline(self: *Conn, d: Io.Clock.Timestamp) void {
        self.timed.deadline = d;
    }
};

pub fn tlsVersionName(v: std.crypto.tls.ProtocolVersion) []const u8 {
    return switch (v) {
        .tls_1_3 => "TLS 1.3",
        .tls_1_2 => "TLS 1.2",
        else => "unknown",
    };
}

// ------------------------------------------------------------ DNS transport

pub const DnsOutcome = struct {
    response: dns.Response,
    transport: []const u8, // "udp" or "tcp"
    rtt_ns: i96,
};

pub const DnsError = error{ Timeout, TruncatedNoTcp, BadResponse, NetworkError, Canceled, OutOfMemory };

const UDP_TIMEOUT_MS: u32 = 2000;
const UDP_ATTEMPTS = 2;

/// One query to one server: UDP (2 tries), TCP on truncation. `a` should be an arena.
pub fn dnsQuery(a: Allocator, io: Io, server: net.IpAddress, name: []const u8, qtype: dns.Type) DnsError!DnsOutcome {
    var idb: [2]u8 = undefined;
    io.random(&idb);
    const id = std.mem.readInt(u16, &idb, .big);
    var qbuf: [600]u8 = undefined;
    const query = dns.encodeQuery(&qbuf, id, name, qtype) catch return error.BadResponse;
    const start = nowNs(io);

    var udp_result: ?dns.Response = null;
    var attempt: usize = 0;
    while (attempt < UDP_ATTEMPTS and udp_result == null) : (attempt += 1) {
        udp_result = udpOnce(a, io, server, query, id, name, qtype) catch |e| switch (e) {
            error.Timeout => continue,
            else => |x| return x,
        };
    }
    const resp = udp_result orelse return error.Timeout;
    if (!resp.truncated) return .{ .response = resp, .transport = "udp", .rtt_ns = nowNs(io) - start };
    const tcp = tcpOnce(a, io, server, query, id, name, qtype) catch |e| return e;
    return .{ .response = tcp, .transport = "tcp", .rtt_ns = nowNs(io) - start };
}

fn udpOnce(a: Allocator, io: Io, server: net.IpAddress, query: []const u8, id: u16, name: []const u8, qtype: dns.Type) DnsError!dns.Response {
    const local: net.IpAddress = switch (server) {
        .ip4 => .{ .ip4 = net.Ip4Address.unspecified(0) },
        .ip6 => .{ .ip6 = net.Ip6Address.unspecified(0) },
    };
    const sock = local.bind(io, .{ .mode = .dgram }) catch return error.NetworkError;
    defer sock.close(io);
    sock.send(io, &server, query) catch return error.NetworkError;
    const deadline = deadlineIn(io, UDP_TIMEOUT_MS);
    var buf: [dns.EDNS_UDP_SIZE + 512]u8 = undefined;
    while (true) {
        const msg = sock.receiveTimeout(io, &buf, .{ .deadline = deadline }) catch |e| switch (e) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
            else => return error.NetworkError,
        };
        // Only the queried server (address and port) may answer.
        if (!msg.from.eql(&server)) continue;
        if (msg.flags.trunc and msg.data.len < 12) continue;
        return dns.parseResponse(a, msg.data, id, name, qtype) catch |e| switch (e) {
            // Off-path garbage or a different transaction: keep listening.
            error.IdMismatch, error.QuestionMismatch, error.NotAResponse, error.Truncated => {
                if (e == error.Truncated and msg.flags.trunc) return error.BadResponse;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadResponse,
        };
    }
}

fn tcpOnce(a: Allocator, io: Io, server: net.IpAddress, query: []const u8, id: u16, name: []const u8, qtype: dns.Type) DnsError!dns.Response {
    const deadline = deadlineIn(io, 4000);
    const s = connectTimed(io, server, 4000) catch |e| switch (e) {
        error.Timeout => return error.Timeout,
        error.Canceled => return error.Canceled,
        else => return error.NetworkError,
    };
    defer s.close(io);
    var wbuf: [700]u8 = undefined;
    var sw = net.Stream.Writer.init(s, io, &wbuf);
    var lenb: [2]u8 = undefined;
    std.mem.writeInt(u16, &lenb, @intCast(query.len), .big);
    sw.interface.writeAll(&lenb) catch return error.NetworkError;
    sw.interface.writeAll(query) catch return error.NetworkError;
    sw.interface.flush() catch return error.NetworkError;
    var rbuf: [4096]u8 = undefined;
    var tr = TimedReader.init(s, io, &rbuf, deadline);
    const r = &tr.interface;
    const l = r.takeInt(u16, .big) catch return if (tr.err != null) error.Timeout else error.BadResponse;
    if (l < 12) return error.BadResponse;
    const body = a.alloc(u8, l) catch return error.OutOfMemory;
    r.readSliceAll(body) catch return if (tr.err != null) error.Timeout else error.BadResponse;
    return dns.parseResponse(a, body, id, name, qtype) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadResponse,
    };
}
