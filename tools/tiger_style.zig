const std = @import("std");

pub const auditor_url = "https://github.com/tkersey/skills-zig.git";
pub const auditor_revision = "60e112f78c5de71958a288cbe4f723ca73116153";
const default_auditor_flags = [_][]const u8{"--forbid-global-capabilities"};

const revision_bytes_max: usize = 256;
const output_bytes_max: usize = 16 * 1024 * 1024;
const config_bytes_max: usize = 1024 * 1024;

const git_override_vars = [_][]const u8{
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_IMPLICIT_WORK_TREE",
    "GIT_GRAFT_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_PREFIX",
    "GIT_SHALLOW_FILE",
    "GIT_CEILING_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_QUARANTINE_PATH",
    "GIT_ATTR_SOURCE",
};

const Options = struct {
    head: []const u8 = "HEAD",
    offline: bool = false,
};

const AuditorCheckout = struct {
    path: []u8,
    temporary: bool,

    fn deinit(self: *AuditorCheckout, allocator: std.mem.Allocator, io: std.Io) void {
        if (self.temporary) {
            std.Io.Dir.cwd().deleteTree(io, self.path) catch |err| {
                std.debug.print("warning: failed to clean {s}: {s}\n", .{
                    self.path,
                    @errorName(err),
                });
            };
        }
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var stderr_writer = std.Io.File.stderr().writer(init.io, &.{});
    const stderr = &stderr_writer.interface;

    const options = parseOptions(argv) catch |err| {
        try stderr.print(
            "invalid tiger_style arguments: {s}\n" ++
                "Usage: zig run tools/tiger_style.zig -- [audit] [--head REV] [--offline]\n",
            .{@errorName(err)},
        );
        std.process.exit(64);
    };

    var git_env = try sanitizeGitEnv(allocator, init.environ_map);
    defer git_env.deinit();

    const repo_root = try resolveRepoRoot(allocator, init.io, &git_env, stderr);
    defer allocator.free(repo_root);
    const zig_exe = resolveZigExecutable(init.environ_map);

    var auditor = try acquireAuditor(
        allocator,
        init.io,
        init.environ_map,
        &git_env,
        stderr,
        options.offline,
    );
    defer auditor.deinit(allocator, init.io);

    const auditor_main = try std.fs.path.join(
        allocator,
        &.{ auditor.path, "tools", "tiger_style", "main.zig" },
    );
    defer allocator.free(auditor_main);

    try stderr.print(
        "TigerStyle: head={s} auditor={s}\n",
        .{ options.head, auditor_revision },
    );
    try runChildStreaming(allocator, init.io, repo_root, init.environ_map, &.{
        zig_exe, "test", auditor_main,
    });

    var audit_argv: std.ArrayList([]const u8) = .empty;
    defer audit_argv.deinit(allocator);
    try audit_argv.appendSlice(allocator, &.{
        zig_exe, "run", auditor_main, "--", "audit-commit", "--head", options.head,
    });
    try audit_argv.appendSlice(allocator, &default_auditor_flags);
    try runChildStreaming(allocator, init.io, repo_root, init.environ_map, audit_argv.items);
}

fn parseOptions(argv: []const []const u8) !Options {
    var options: Options = .{};
    var saw_head = false;
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "audit") or std.mem.eql(u8, arg, "--all")) {
            continue;
        } else if (std.mem.eql(u8, arg, "--offline")) {
            options.offline = true;
        } else if (std.mem.eql(u8, arg, "--head")) {
            index += 1;
            if (index >= argv.len or saw_head) return error.InvalidHead;
            options.head = argv[index];
            saw_head = true;
        } else if (arg.len > 0 and arg[0] != '-' and !saw_head) {
            options.head = arg;
            saw_head = true;
        } else {
            return error.UnknownArgument;
        }
    }
    if (!revisionValid(options.head)) return error.InvalidHead;
    return options;
}

fn revisionValid(revision: []const u8) bool {
    if (revision.len == 0 or revision.len > revision_bytes_max) return false;
    if (revision[0] == '-') return false;
    for (revision) |byte| {
        if (std.ascii.isControl(byte) or std.ascii.isWhitespace(byte)) return false;
    }
    return true;
}

fn resolveZigExecutable(env: *const std.process.Environ.Map) []const u8 {
    if (env.get("TIGER_STYLE_ZIG_EXE")) |exe| if (exe.len > 0) return exe;
    if (env.get("PROTEAN_ZIG_EXE")) |exe| if (exe.len > 0) return exe;
    return "zig";
}

fn sanitizeGitEnv(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var sanitized = try environment.clone(allocator);
    errdefer sanitized.deinit();
    for (git_override_vars) |key| _ = sanitized.swapRemove(key);
    try sanitized.put("GIT_NO_REPLACE_OBJECTS", "1");
    try sanitized.put("GIT_OPTIONAL_LOCKS", "0");
    return sanitized;
}

fn resolveRepoRoot(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
) ![]u8 {
    const out = try runCapture(
        allocator,
        io,
        null,
        env,
        writer,
        &.{ "git", "rev-parse", "--show-toplevel" },
        4096,
    );
    defer allocator.free(out);
    return allocator.dupe(u8, std.mem.trim(u8, out, " \t\r\n"));
}

fn acquireAuditor(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_env: *const std.process.Environ.Map,
    git_env: *const std.process.Environ.Map,
    writer: anytype,
    offline: bool,
) !AuditorCheckout {
    return acquireAuditorRevision(
        allocator,
        io,
        raw_env,
        git_env,
        writer,
        offline,
        auditor_revision,
    );
}

fn acquireAuditorRevision(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_env: *const std.process.Environ.Map,
    git_env: *const std.process.Environ.Map,
    writer: anytype,
    offline: bool,
    expected_revision: []const u8,
) !AuditorCheckout {
    if (raw_env.get("TIGER_STYLE_AUDITOR_DIR")) |local_source| {
        if (local_source.len > 0) {
            // Resolve relative mirrors against caller CWD before git runs with -C stage_dir.
            const resolved = try std.Io.Dir.cwd().realPathFileAlloc(io, local_source, allocator);
            defer allocator.free(resolved);
            return exportVerifiedCheckout(
                allocator,
                io,
                git_env,
                writer,
                resolved,
                expected_revision,
                null,
            );
        }
    }

    const cache_path = try resolveCachePath(allocator, io, raw_env, expected_revision);
    defer if (cache_path) |p| allocator.free(p);

    if (cache_path) |cached| {
        if (try isVerifiedCleanCheckout(allocator, io, git_env, cached, expected_revision)) {
            return .{ .path = try allocator.dupe(u8, cached), .temporary = false };
        }
    }

    if (offline) {
        try writer.print(
            "TigerStyle offline mode requires cached auditor {s} or TIGER_STYLE_AUDITOR_DIR.\n",
            .{expected_revision},
        );
        return error.OfflineAuditorCacheMissing;
    }

    var fetch_env = try buildFetchEnv(allocator, io, git_env, raw_env);
    defer fetch_env.deinit();
    return exportVerifiedCheckout(
        allocator,
        io,
        &fetch_env,
        writer,
        auditor_url,
        expected_revision,
        cache_path,
    );
}

fn resolveAgainstCwd(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd_path);
    return std.fs.path.resolve(allocator, &.{ cwd_path, path });
}

fn resolveCachePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    expected_revision: []const u8,
) !?[]u8 {
    if (env.get("TIGER_STYLE_CACHE_DIR")) |root| {
        if (root.len > 0) {
            const abs_root = try resolveAgainstCwd(allocator, io, root);
            defer allocator.free(abs_root);
            return try std.fs.path.join(allocator, &.{ abs_root, expected_revision });
        }
    }
    if (env.get("XDG_CACHE_HOME")) |xdg| {
        if (xdg.len > 0) {
            const abs_xdg = try resolveAgainstCwd(allocator, io, xdg);
            defer allocator.free(abs_xdg);
            return try std.fs.path.join(
                allocator,
                &.{ abs_xdg, "tiger-style", "auditor", expected_revision },
            );
        }
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) {
            const abs_home = try resolveAgainstCwd(allocator, io, home);
            defer allocator.free(abs_home);
            return try std.fs.path.join(
                allocator,
                &.{ abs_home, ".cache", "tiger-style", "auditor", expected_revision },
            );
        }
    }
    return null;
}

fn buildFetchEnv(
    allocator: std.mem.Allocator,
    io: std.Io,
    git_env: *const std.process.Environ.Map,
    raw_env: *const std.process.Environ.Map,
) !std.process.Environ.Map {
    var env = try git_env.clone(allocator);
    errdefer env.deinit();
    const config_source = raw_env.get("PROTEAN_QUALIFICATION_GIT_SOURCE") orelse ".";
    const transport_pattern =
        "^(url|http|https|credential|protocol|transfer)\\.|^core\\.(sshcommand|gitproxy|askpass)$";
    const transport_res = try std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "-C",
            config_source,
            "config",
            "--includes",
            "-z",
            "--get-regexp",
            transport_pattern,
        },
        .environ_map = git_env,
        .stdout_limit = .limited(config_bytes_max),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(transport_res.stdout);
    defer allocator.free(transport_res.stderr);

    for ([_][]const u8{ "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_SYSTEM" }) |k| {
        _ = env.swapRemove(k);
    }
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");

    var count: usize = 0;
    if (transport_res.term == .exited and transport_res.term.exited == 0) {
        var entries = std.mem.splitScalar(u8, transport_res.stdout, 0);
        while (entries.next()) |record| {
            if (record.len == 0) continue;
            const newline = std.mem.indexOfScalar(u8, record, '\n');
            const key = if (newline) |nl| record[0..nl] else record;
            const val = if (newline) |nl| record[nl + 1 ..] else "true";
            const key_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_KEY_{d}", .{count});
            defer allocator.free(key_var);
            const val_var = try std.fmt.allocPrint(allocator, "GIT_CONFIG_VALUE_{d}", .{count});
            defer allocator.free(val_var);
            try env.put(key_var, key);
            try env.put(val_var, val);
            count += 1;
        }
    }
    const count_str = try std.fmt.allocPrint(allocator, "{d}", .{count});
    defer allocator.free(count_str);
    try env.put("GIT_CONFIG_COUNT", count_str);
    return env;
}

fn isVerifiedCleanCheckout(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    path: []const u8,
    expected_revision: []const u8,
) !bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch {
        return false;
    };
    if (stat.kind != .directory) return false;

    const head_res = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", path, "rev-parse", "--verify", "HEAD" },
        .environ_map = env,
        .stdout_limit = .limited(revision_bytes_max),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(head_res.stdout);
    defer allocator.free(head_res.stderr);
    if (head_res.term != .exited or head_res.term.exited != 0) return false;
    if (!std.mem.eql(u8, std.mem.trim(u8, head_res.stdout, " \t\r\n"), expected_revision)) {
        return false;
    }

    const status_res = try std.process.run(allocator, io, .{
        .argv = &.{ "git", "-C", path, "status", "--porcelain=v1", "--untracked-files=all" },
        .environ_map = env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer allocator.free(status_res.stdout);
    defer allocator.free(status_res.stderr);
    return status_res.term == .exited and
        status_res.term.exited == 0 and
        status_res.stdout.len == 0;
}

fn exportVerifiedCheckout(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    source_url: []const u8,
    expected_revision: []const u8,
    cache_destination: ?[]const u8,
) !AuditorCheckout {
    const raw_tmp = env.get("TMPDIR") orelse "/tmp";
    const tmp_root = try resolveAgainstCwd(allocator, io, raw_tmp);
    defer allocator.free(tmp_root);
    var random: [8]u8 = undefined;
    io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    var stage_parent: []const u8 = tmp_root;
    var publish_dest: ?[]const u8 = null;
    if (cache_destination) |dest| {
        const candidate = std.fs.path.dirname(dest) orelse tmp_root;
        const ok = blk: {
            std.Io.Dir.cwd().createDirPath(io, candidate) catch |err| switch (err) {
                error.AccessDenied, error.ReadOnlyFileSystem => break :blk false,
                else => return err,
            };
            break :blk true;
        };
        if (ok) {
            stage_parent = candidate;
            publish_dest = dest;
        }
    }
    var stage_dir: ?[]u8 = try std.fmt.allocPrint(
        allocator,
        "{s}/tiger-style-auditor-{s}",
        .{ stage_parent, suffix },
    );
    var stage_on_disk = true;
    defer if (stage_dir) |dir| {
        if (stage_on_disk) {
            std.Io.Dir.cwd().deleteTree(io, dir) catch |err| {
                std.debug.print("warning: cleanup failed: {s}\n", .{@errorName(err)});
            };
        }
        allocator.free(dir);
    };

    try populateAuditorStage(
        allocator,
        io,
        env,
        writer,
        stage_dir.?,
        source_url,
        expected_revision,
    );

    if (publish_dest) |dest| {
        if (publishToCache(io, stage_dir.?, dest)) {
            stage_on_disk = false;
            if (try isVerifiedCleanCheckout(allocator, io, env, dest, expected_revision)) {
                return .{ .path = try allocator.dupe(u8, dest), .temporary = false };
            }
            return error.AuditorCacheCorrupted;
        }
    }
    const owned = stage_dir.?;
    stage_dir = null;
    return .{ .path = owned, .temporary = true };
}

fn populateAuditorStage(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    writer: anytype,
    stage_dir: []const u8,
    source_url: []const u8,
    expected_revision: []const u8,
) !void {
    const init_out = try runCapture(allocator, io, null, env, writer, &.{
        "git", "init", "--quiet", "--object-format=sha1", "--template=", stage_dir,
    }, 4096);
    allocator.free(init_out);

    const fetch_out = try runCapture(allocator, io, null, env, writer, &.{
        "git",
        "-C",
        stage_dir,
        "-c",
        "core.hooksPath=/dev/null",
        "fetch",
        "--quiet",
        "--no-tags",
        "--depth=1",
        source_url,
        expected_revision,
    }, 4096);
    allocator.free(fetch_out);

    const checkout_out = try runCapture(allocator, io, null, env, writer, &.{
        "git",
        "-C",
        stage_dir,
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "advice.detachedHead=false",
        "checkout",
        "--quiet",
        "--detach",
        "FETCH_HEAD",
    }, 4096);
    allocator.free(checkout_out);

    const head_out = try runCapture(allocator, io, null, env, writer, &.{
        "git", "-C", stage_dir, "rev-parse", "--verify", "HEAD",
    }, revision_bytes_max);
    defer allocator.free(head_out);
    if (!std.mem.eql(u8, std.mem.trim(u8, head_out, " \t\r\n"), expected_revision)) {
        try writer.writeAll("TigerStyle auditor revision mismatch.\n");
        return error.AuditorRevisionMismatch;
    }
}

fn publishToCache(io: std.Io, stage_dir: []const u8, destination: []const u8) bool {
    std.Io.Dir.rename(std.Io.Dir.cwd(), stage_dir, std.Io.Dir.cwd(), destination, io) catch |err| {
        if (err == error.PathAlreadyExists or err == error.DirNotEmpty) {
            std.Io.Dir.cwd().deleteTree(io, stage_dir) catch |cleanup_err| {
                std.debug.print("warning: stage cleanup failed: {s}\n", .{@errorName(cleanup_err)});
            };
            return true;
        }
        return false;
    };
    return true;
}

fn runCapture(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_path: ?[]const u8,
    env: *const std.process.Environ.Map,
    writer: anytype,
    argv: []const []const u8,
    stdout_limit: usize,
) ![]u8 {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = if (cwd_path) |p| .{ .path = p } else .inherit,
        .environ_map = env,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    defer allocator.free(result.stdout);
    const message = std.mem.trim(u8, result.stderr, " \t\r\n");
    try writer.print("command failed: {s} stderr={s}\n", .{ argv[0], message });
    return error.CommandFailed;
}

fn runChildStreaming(
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd_path: []const u8,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !void {
    const result = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd_path },
        .environ_map = env,
        .stdout_limit = .limited(output_bytes_max),
        .stderr_limit = .limited(output_bytes_max),
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.stdout.len > 0) try std.Io.File.stdout().writeStreamingAll(io, result.stdout);
    if (result.stderr.len > 0) try std.Io.File.stderr().writeStreamingAll(io, result.stderr);
    if (result.term != .exited or result.term.exited != 0) std.process.exit(2);
}

test "parseOptions accepts audit, head, and offline flags" {
    const defaults = try parseOptions(&.{"tiger_style"});
    try std.testing.expectEqualStrings("HEAD", defaults.head);
    try std.testing.expect(!defaults.offline);

    const explicit = try parseOptions(&.{
        "tiger_style", "audit", "--head", "abc123", "--offline",
    });
    try std.testing.expectEqualStrings("abc123", explicit.head);
    try std.testing.expect(explicit.offline);

    const positional = try parseOptions(&.{ "tiger_style", "--all", "HEAD" });
    try std.testing.expectEqualStrings("HEAD", positional.head);

    try std.testing.expectError(
        error.InvalidHead,
        parseOptions(&.{ "tiger_style", "--head", "--bad" }),
    );
    try std.testing.expectError(
        error.UnknownArgument,
        parseOptions(&.{ "tiger_style", "--unknown" }),
    );
}

test "sanitizeGitEnv strips override variables and disables replace objects" {
    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("GIT_DIR", "/tmp/other");
    try raw.put("GIT_WORK_TREE", "/tmp/work");
    try raw.put("PATH", "/usr/bin");

    var sanitized = try sanitizeGitEnv(std.testing.allocator, &raw);
    defer sanitized.deinit();
    try std.testing.expect(sanitized.get("GIT_DIR") == null);
    try std.testing.expect(sanitized.get("GIT_WORK_TREE") == null);
    try std.testing.expectEqualStrings("1", sanitized.get("GIT_NO_REPLACE_OBJECTS").?);
    try std.testing.expectEqualStrings("0", sanitized.get("GIT_OPTIONAL_LOCKS").?);
    try std.testing.expectEqualStrings("/usr/bin", sanitized.get("PATH").?);
}

test "offline acquisition fails closed when cache is missing and exports local mirrors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    const empty_cache = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "cache" });
    defer std.testing.allocator.free(empty_cache);

    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("TIGER_STYLE_CACHE_DIR", empty_cache);
    var git_env = try sanitizeGitEnv(std.testing.allocator, &raw);
    defer git_env.deinit();

    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expectError(
        error.OfflineAuditorCacheMissing,
        acquireAuditor(std.testing.allocator, std.testing.io, &raw, &git_env, &output.writer, true),
    );
}

fn testRunGit(
    env: *const std.process.Environ.Map,
    out: anytype,
    argv: []const []const u8,
) !void {
    const res = try runCapture(std.testing.allocator, std.testing.io, null, env, out, argv, 4096);
    std.testing.allocator.free(res);
}

fn testSetupMirror(
    tmp: *std.testing.TmpDir,
    tmp_path: []const u8,
    sub_name: []const u8,
    env: *const std.process.Environ.Map,
    out: anytype,
) !struct { mirror: []u8, sha: []u8 } {
    const mirror = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, sub_name });
    errdefer std.testing.allocator.free(mirror);
    try tmp.dir.createDir(std.testing.io, sub_name, .default_dir);
    try testRunGit(env, out, &.{ "git", "-C", mirror, "init", "--quiet" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "config", "user.name", "Test" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "config", "user.email", "t@e.c" });
    const file_rel = try std.fmt.allocPrint(std.testing.allocator, "{s}/a.zig", .{sub_name});
    defer std.testing.allocator.free(file_rel);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = file_rel,
        .data = "pub fn x() void {}\n",
    });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "add", "a.zig" });
    try testRunGit(env, out, &.{ "git", "-C", mirror, "commit", "--quiet", "-m", "init" });
    const sha_raw = try runCapture(
        std.testing.allocator,
        std.testing.io,
        null,
        env,
        out,
        &.{ "git", "-C", mirror, "rev-parse", "HEAD" },
        revision_bytes_max,
    );
    defer std.testing.allocator.free(sha_raw);
    const sha = try std.testing.allocator.dupe(u8, std.mem.trim(u8, sha_raw, " \t\r\n"));
    return .{ .mirror = mirror, .sha = sha };
}

test "exportVerifiedCheckout exports exact pinned commit and rejects corrupt cache" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "mirror", &env, &out.writer);
    defer std.testing.allocator.free(fixture.mirror);
    defer std.testing.allocator.free(fixture.sha);

    const cache_dest = try std.fs.path.join(
        std.testing.allocator,
        &.{ tmp_path, "cached", fixture.sha },
    );
    defer std.testing.allocator.free(cache_dest);
    var checkout = try exportVerifiedCheckout(
        std.testing.allocator,
        std.testing.io,
        &env,
        &out.writer,
        fixture.mirror,
        fixture.sha,
        cache_dest,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(!checkout.temporary);
    try std.testing.expect(try isVerifiedCleanCheckout(
        std.testing.allocator,
        std.testing.io,
        &env,
        checkout.path,
        fixture.sha,
    ));

    // Non-empty corrupt cache directory must fail cleanly without double-free.
    const corrupt_dest = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "corrupt" });
    defer std.testing.allocator.free(corrupt_dest);
    try tmp.dir.createDir(std.testing.io, "corrupt", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "corrupt/stray.txt", .data = "bad" });
    try std.testing.expectError(
        error.AuditorCacheCorrupted,
        exportVerifiedCheckout(
            std.testing.allocator,
            std.testing.io,
            &env,
            &out.writer,
            fixture.mirror,
            fixture.sha,
            corrupt_dest,
        ),
    );
}

test "relative local auditor mirror resolves against caller working directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "rel-mirror", &env, &out.writer);
    defer std.testing.allocator.free(fixture.mirror);
    defer std.testing.allocator.free(fixture.sha);

    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cwd_path);
    const relative = try std.fs.path.relativePosix(
        std.testing.allocator,
        cwd_path,
        cwd_path,
        fixture.mirror,
    );
    defer std.testing.allocator.free(relative);
    try std.testing.expect(!std.fs.path.isAbsolute(relative));
    var raw = std.process.Environ.Map.init(std.testing.allocator);
    defer raw.deinit();
    try raw.put("TIGER_STYLE_AUDITOR_DIR", relative);
    try raw.put("TMPDIR", tmp_path);
    var checkout = try acquireAuditorRevision(
        std.testing.allocator,
        std.testing.io,
        &raw,
        &env,
        &out.writer,
        true,
        fixture.sha,
    );
    defer checkout.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(checkout.temporary);
    try std.testing.expect(std.fs.path.isAbsolute(checkout.path));
}

test "relative TIGER_STYLE_CACHE_DIR normalizes to an absolute checkout path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const fixture = try testSetupMirror(&tmp, tmp_path, "cache-mirror", &env, &out.writer);
    defer std.testing.allocator.free(fixture.mirror);
    defer std.testing.allocator.free(fixture.sha);

    const cwd_path = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(cwd_path);
    const cache_dir = try std.fs.path.join(std.testing.allocator, &.{ tmp_path, "rel-cache" });
    defer std.testing.allocator.free(cache_dir);
    const rel_cache = try std.fs.path.relativePosix(
        std.testing.allocator,
        cwd_path,
        cwd_path,
        cache_dir,
    );
    defer std.testing.allocator.free(rel_cache);
    try std.testing.expect(!std.fs.path.isAbsolute(rel_cache));
    var cache_raw = std.process.Environ.Map.init(std.testing.allocator);
    defer cache_raw.deinit();
    try cache_raw.put("TIGER_STYLE_CACHE_DIR", rel_cache);
    const resolved_cache = (try resolveCachePath(
        std.testing.allocator,
        std.testing.io,
        &cache_raw,
        fixture.sha,
    )).?;
    defer std.testing.allocator.free(resolved_cache);
    try std.testing.expect(std.fs.path.isAbsolute(resolved_cache));
    var cached = try exportVerifiedCheckout(
        std.testing.allocator,
        std.testing.io,
        &env,
        &out.writer,
        fixture.mirror,
        fixture.sha,
        resolved_cache,
    );
    defer cached.deinit(std.testing.allocator, std.testing.io);
    var offline_hit = try acquireAuditorRevision(
        std.testing.allocator,
        std.testing.io,
        &cache_raw,
        &env,
        &out.writer,
        true,
        fixture.sha,
    );
    defer offline_hit.deinit(std.testing.allocator, std.testing.io);
    try std.testing.expect(std.fs.path.isAbsolute(offline_hit.path));
}
