const std = @import("std");

pub fn build(b: *std.Build) void {
    // The default target is baseline x86_64 without the host's CPU extensions:
    // otherwise the binary could crash in a VM with a different CPU model.
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .linux },
    });
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "kvmpet",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
        }),
    });
    b.installArtifact(exe);
}
