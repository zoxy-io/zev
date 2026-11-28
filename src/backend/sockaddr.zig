//! Socket addresses in their OS form, for the two real backends. A
//! `sockaddr` is a syscall's shape, so it lives under `src/backend/` and
//! nowhere else (docs/TIGER_STYLE.md, Backends). Generic over the OS
//! namespace: `std.os.linux` for io_uring, `std.c` for kqueue — the field
//! names agree, and Darwin's leading length byte has a default.

const std = @import("std");

const types = @import("../types.zig");

const assert = std.debug.assert;

pub const unspecified: types.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };

pub fn Addresses(comptime system: type) type {
    return struct {
        pub const Storage = extern union {
            any: system.sockaddr,
            in: system.sockaddr.in,
            in6: system.sockaddr.in6,
            un: system.sockaddr.un,
        };

        pub const Socklen = system.socklen_t;

        /// The longest path `sockaddr_un` holds with its terminator.
        pub const unix_path_bytes_max: u32 = @typeInfo(@FieldType(system.sockaddr.un, "path")).array.len - 1;

        comptime {
            assert(@sizeOf(Storage) >= @sizeOf(system.sockaddr.in6));
            assert(unix_path_bytes_max >= 103);
        }

        pub fn familyOf(address: *const types.Address) u32 {
            if (address.* == .unix) assert(address.unix.len >= 1);
            return switch (address.*) {
                .ip => |*ip| familyOfIp(ip),
                .unix => system.AF.UNIX,
            };
        }

        pub fn familyOfIp(ip: *const types.IpAddress) u32 {
            return switch (ip.*) {
                .ip4 => system.AF.INET,
                .ip6 => system.AF.INET6,
            };
        }

        pub fn fromIp(ip: *const types.IpAddress, storage: *Storage) Socklen {
            switch (ip.*) {
                .ip4 => |ip4| {
                    storage.* = .{ .in = .{
                        .port = std.mem.nativeToBig(u16, ip4.port),
                        .addr = @bitCast(ip4.bytes),
                    } };
                    return @sizeOf(system.sockaddr.in);
                },
                .ip6 => |ip6| {
                    storage.* = .{ .in6 = .{
                        .port = std.mem.nativeToBig(u16, ip6.port),
                        .flowinfo = std.mem.nativeToBig(u32, ip6.flow),
                        .addr = ip6.bytes,
                        .scope_id = ip6.interface.index,
                    } };
                    return @sizeOf(system.sockaddr.in6);
                },
            }
        }

        pub fn fromAddress(address: *const types.Address, storage: *Storage) error{NameTooLong}!Socklen {
            switch (address.*) {
                .ip => |*ip| return fromIp(ip, storage),
                .unix => |path| {
                    // The empty path is the abstract namespace, whose length
                    // is the caller's to state; zev does not address it.
                    if (path.len == 0) return error.NameTooLong;
                    if (path.len > unix_path_bytes_max) return error.NameTooLong;
                    storage.* = .{ .un = .{ .path = undefined } };
                    @memset(&storage.un.path, 0);
                    @memcpy(storage.un.path[0..path.len], path);
                    return @intCast(@offsetOf(system.sockaddr.un, "path") + path.len + 1);
                },
            }
        }

        /// The IP address a socket call wrote, or `unspecified` for any
        /// other family (a unix socket has no IP peer). An IPv4 client on a
        /// dual-stack listener arrives as `::ffff:a.b.c.d`; it is unwrapped
        /// to IPv4, and the scope id dropped, so one client has one address
        /// whichever family accepted it — what filters and hashing compare.
        pub fn toIp(storage: *const Storage) types.IpAddress {
            if (storage.any.family == system.AF.INET) {
                return .{ .ip4 = .{
                    .bytes = @bitCast(storage.in.addr),
                    .port = std.mem.bigToNative(u16, storage.in.port),
                } };
            }
            if (storage.any.family == system.AF.INET6) {
                return .fromIp6(.{
                    .bytes = storage.in6.addr,
                    .port = std.mem.bigToNative(u16, storage.in6.port),
                    .flow = std.mem.bigToNative(u32, storage.in6.flowinfo),
                    .interface = .none,
                });
            }
            return unspecified;
        }
    };
}
