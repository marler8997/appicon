pub const Entry = struct {
    Name: []const u8,
    Exec: []const u8,
    // NOTE: Icon set by Config.id
    Comment: ?[]const u8 = null,
    GenericName: ?[]const u8 = null,
    Categories: ?[]const u8 = null,
    // NOTE: StartupWMClass  set by Config.startup_wm_class
    Keywords: ?[]const u8 = null,
    Terminal: ?bool = null,
    MimeType: ?[]const u8 = null,
    NoDisplay: ?bool = null,
    StartupNotify: ?bool = null,
};

pub fn makeDesktopFile(comptime config: appicon.Config) [:0]const u8 {
    const e = config.desktop_entry;
    return "[Desktop Entry]\n" ++
        "Type=Application\n" ++
        "Name=" ++ e.Name ++ "\n" ++
        "Exec=" ++ e.Exec ++ "\n" ++
        "Icon=" ++ config.id ++ "\n" ++
        "StartupWMClass=" ++ config.startup_wm_class ++ "\n" ++
        (if (e.Comment) |v| "Comment=" ++ v ++ "\n" else "") ++
        (if (e.GenericName) |v| "GenericName=" ++ v ++ "\n" else "") ++
        (if (e.Categories) |v| "Categories=" ++ v ++ "\n" else "") ++
        (if (e.Keywords) |v| "Keywords=" ++ v ++ "\n" else "") ++
        (if (e.Terminal) |v| "Terminal=" ++ (if (v) "true" else "false") ++ "\n" else "") ++
        (if (e.MimeType) |v| "MimeType=" ++ v ++ "\n" else "") ++
        (if (e.NoDisplay) |v| "NoDisplay=" ++ (if (v) "true" else "false") ++ "\n" else "") ++
        (if (e.StartupNotify) |v| "StartupNotify=" ++ (if (v) "true" else "false") ++ "\n" else "");
}

pub fn install(
    io: std.Io,
    environ: std.process.Environ,
    comptime config: appicon.Config,
    icons: []const appicon.Icon,
) !void {
    var data_home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const data_home = environ.getPosix("XDG_DATA_HOME") orelse blk: {
        const home = environ.getPosix("HOME") orelse {
            std.log.warn("can't install desktop files, no $HOME or $XDG_DATA_HOME environment variable", .{});
            return;
        };
        break :blk std.fmt.bufPrint(&data_home_buf, "{s}/.local/share", .{home}) catch
            return error.HomePathTooLong;
    };

    var icons_changed = false;
    for (icons) |entry| {
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/icons/hicolor/{}x{}/apps/{s}.png", .{ data_home, entry.size, entry.size, config.id }) catch
            return error.DataHomePathTooLong;
        if (try installFile(io, path, .{ .png = png.Iterator.init(entry.size, entry.idat_zlib) }))
            icons_changed = true;
    }

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const desktop_path = std.fmt.bufPrint(
        &path_buf,
        "{s}/applications/{s}.desktop",
        .{ data_home, config.id },
    ) catch return error.DataHomePathTooLong;

    const desktop_file_content = makeDesktopFile(config);
    const desktop_changed = try installFile(io, desktop_path, .{ .slice = desktop_file_content });

    if (icons_changed) {
        var icon_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const icon_dir = std.fmt.bufPrint(&icon_dir_buf, "{s}/icons/hicolor", .{data_home}) catch
            return error.DataHomePathTooLong;
        runCacheUpdate(io, "gtk-update-icon-cache", icon_dir);
    }
    if (desktop_changed) {
        var apps_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const apps_dir = std.fmt.bufPrint(&apps_dir_buf, "{s}/applications", .{data_home}) catch
            return error.DataHomePathTooLong;
        runCacheUpdate(io, "update-desktop-database", apps_dir);
    }
}

fn installFile(io: std.Io, path: []const u8, content: ContentIterator) !bool {
    const changed: FileChanged = switch (try fileStatus(io, path, content)) {
        .up_to_date => {
            std.log.info("{s}: already installed", .{path});
            return false;
        },
        .not_found => .not_found,
        .outdated => .outdated,
    };

    // Write a temporary file and rename it so an interrupted install never leaves a
    // partial file. The fixed name means the next install overwrites any leftover.
    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp", .{path}) catch
        return error.DataHomePathTooLong;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, std.fs.path.dirname(path) orelse ".");
    const file = try cwd.createFile(io, tmp_path, .{});
    errdefer cwd.deleteFile(io, tmp_path) catch {};
    {
        defer file.close(io);
        var iter = content;
        while (iter.next()) |chunk| {
            try file.writeStreamingAll(io, chunk);
        }
    }
    try cwd.rename(tmp_path, cwd, path, io);
    std.log.info("{s}: {s}", .{
        path,
        switch (changed) {
            .not_found => "newly installed",
            .outdated => "updated",
        },
    });
    return true;
}

const FileChanged = enum { not_found, outdated };
const FileStatus = enum { not_found, outdated, up_to_date };

fn fileStatus(io: std.Io, path: []const u8, content: ContentIterator) !FileStatus {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => return err,
    };
    defer file.close(io);

    var iter = content;
    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    const reader = &file_reader.interface;

    while (iter.next()) |expected_chunk| {
        var chunk_pos: usize = 0;
        while (chunk_pos < expected_chunk.len) {
            const actual = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return .outdated,
                error.ReadFailed => return file_reader.err.?,
            };
            const avail = @min(actual.len, expected_chunk.len - chunk_pos);
            if (!std.mem.eql(u8, actual[0..avail], expected_chunk[chunk_pos..][0..avail]))
                return .outdated;
            reader.toss(avail);
            chunk_pos += avail;
        }
    }

    // Check file has no extra bytes
    _ = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return .up_to_date,
        error.ReadFailed => return file_reader.err.?,
    };
    return .outdated;
}

const ContentIterator = union(enum) {
    slice: ?[]const u8,
    png: png.Iterator,

    fn next(self: *ContentIterator) ?[]const u8 {
        switch (self.*) {
            .slice => |*s| {
                const data = s.* orelse return null;
                s.* = null;
                return data;
            },
            .png => |*p| return p.next(),
        }
    }
};

fn runCacheUpdate(io: std.Io, cmd: []const u8, dir: []const u8) void {
    var child = std.process.spawn(io, .{ .argv = &.{ cmd, dir } }) catch |err| {
        std.log.warn("failed to run {s}: {}", .{ cmd, err });
        return;
    };
    const term = child.wait(io) catch |err| {
        std.log.warn("failed to wait for {s}: {}", .{ cmd, err });
        return;
    };
    if (term.success()) {
        std.log.info("{s}: success", .{cmd});
    } else {
        std.log.warn("{s}: {f}", .{ cmd, term });
    }
}

const std = @import("std");
const appicon = @import("appicon.zig");
const png = @import("png.zig");
