const std = @import("std");
const tix = @import("tix");

const Store = tix.Store;

fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const arena_alloc = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena_alloc);

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    if (args.len < 2) {
        printUsage();
        return;
    }

    const cmd = args[1];
    const cmd_args = args[2..];

    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h") or std.mem.eql(u8, cmd, "help")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-V")) {
        try stdout.writeAll("tix 0.1.0\n");
        return;
    }

    if (std.mem.eql(u8, cmd, "init")) {
        cmdInit(allocator, io, stdout, cmd_args) catch |err| dieOnError(err);
        return;
    }

    const store_dir = discoverStore(allocator, io, init.environ_map) catch |err| dieOnError(err);
    defer allocator.free(store_dir);

    var store = Store.open(allocator, io, store_dir) catch |err| dieOnError(err);
    defer store.deinit();

    if (std.mem.eql(u8, cmd, "add") or std.mem.eql(u8, cmd, "new")) {
        cmdAdd(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "ls")) {
        cmdList(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "show")) {
        cmdShow(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "edit")) {
        cmdEdit(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "status")) {
        cmdStatus(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "comment")) {
        cmdComment(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "assign")) {
        cmdAssign(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "dep")) {
        cmdDep(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "ready")) {
        cmdReady(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else if (std.mem.eql(u8, cmd, "search")) {
        cmdSearch(allocator, stdout, &store, cmd_args) catch |err| dieOnError(err);
    } else {
        die("unknown command: {s}\nrun 'tix help' for usage", .{cmd});
    }
}

fn cmdInit(allocator: std.mem.Allocator, io: std.Io, stdout: *std.Io.Writer, args: []const [:0]const u8) !void {
    var json = false;
    var prefix: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--json")) {
            json = true;
        } else if (std.mem.eql(u8, args[i], "--prefix")) {
            i += 1;
            if (i >= args.len) die("--prefix requires a value", .{});
            prefix = args[i];
        } else {
            die("unexpected argument: {s}", .{args[i]});
        }
    }

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const store_dir = try std.fs.path.join(allocator, &.{ cwd, ".tix" });
    defer allocator.free(store_dir);

    std.Io.Dir.createDirAbsolute(io, store_dir, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);
    if (!fileExists(io, jsonl_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, jsonl_path, .{});
        file.close(io);
    }

    const gitignore_path = try std.fs.path.join(allocator, &.{ store_dir, ".gitignore" });
    defer allocator.free(gitignore_path);
    if (!fileExists(io, gitignore_path)) {
        const file = try std.Io.Dir.createFileAbsolute(io, gitignore_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "*.db\n*.db-wal\n*.db-shm\n");
    }

    var store = try Store.open(allocator, io, store_dir);
    defer store.deinit();

    if (prefix) |p| {
        try store.setPrefix(p);
    }

    if (json) {
        try stdout.print("{{\"store\":\"{s}\",\"prefix\":\"{s}\"}}\n", .{ store_dir, store.prefix });
    } else {
        try stdout.print("initialized {s} (prefix: {s})\n", .{ store_dir, store.prefix });
    }
}

fn cmdAdd(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var title: ?[]const u8 = null;
    var body: []const u8 = "";
    var priority: i32 = 2;
    var assignee: []const u8 = "";
    var tags: std.ArrayList([]const u8) = .empty;
    defer tags.deinit(allocator);
    var json = false;
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--body")) {
            i += 1;
            if (i >= args.len) die("-b requires a value", .{});
            body = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--priority")) {
            i += 1;
            if (i >= args.len) die("-p requires a value", .{});
            priority = parsePriority(args[i]);
            i += 1;
        } else if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--assignee")) {
            i += 1;
            if (i >= args.len) die("-a requires a value", .{});
            assignee = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--tag")) {
            i += 1;
            if (i >= args.len) die("-t requires a value", .{});
            try tags.append(allocator, args[i]);
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            if (title != null) die("multiple titles", .{});
            title = arg;
            i += 1;
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--message")) {
            die("unknown flag: {s}\nhint: use -b or --body for the issue body", .{arg});
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--subject") or std.mem.eql(u8, arg, "--title")) {
            die("unknown flag: {s}\nhint: title is a positional arg: tix add \"title\"", .{arg});
        } else {
            die("unknown flag: {s}\nusage: tix add \"title\" [-b body] [-p 1-5] [-a assignee] [-t tag]", .{arg});
        }
    }

    if (title == null) die("title required\nusage: tix add \"title\" [-b body] [-p 1-5] [-a assignee] [-t tag]", .{});

    const id = try store.createIssue(title.?, body, priority, assignee, tags.items);
    defer allocator.free(id);

    if (quiet) {
        try stdout.writeAll(id);
        try stdout.writeByte('\n');
    } else if (json) {
        var issue = try store.fetchIssue(id);
        defer issue.deinit(allocator);
        try printIssueJson(stdout, &issue);
    } else {
        try stdout.print("{s}\n", .{id});
    }
}

fn cmdList(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var status: ?[]const u8 = null;
    var assignee: ?[]const u8 = null;
    var tag: ?[]const u8 = null;
    var json = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--status")) {
            i += 1;
            if (i >= args.len) die("--status requires a value", .{});
            status = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--assignee")) {
            i += 1;
            if (i >= args.len) die("--assignee requires a value", .{});
            assignee = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--tag")) {
            i += 1;
            if (i >= args.len) die("--tag requires a value", .{});
            tag = args[i];
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);

    try sql.appendSlice(allocator, "SELECT i.id, i.status, i.title, i.priority, i.assignee FROM issues i ");
    if (tag != null) {
        try sql.appendSlice(allocator, "JOIN issue_tags it ON it.issue_id = i.id JOIN tags t ON t.id = it.tag_id ");
    }

    var has_where = false;
    if (status != null) {
        try sql.appendSlice(allocator, "WHERE i.status = ? ");
        has_where = true;
    }
    if (assignee != null) {
        try sql.appendSlice(allocator, if (has_where) "AND i.assignee = ? " else "WHERE i.assignee = ? ");
        has_where = true;
    }
    if (tag != null) {
        try sql.appendSlice(allocator, if (has_where) "AND t.name = ? " else "WHERE t.name = ? ");
    }
    try sql.appendSlice(allocator, "ORDER BY i.updated_at DESC;");

    const stmt = try tix.sqlite.prepare(store.db, sql.items);
    defer tix.sqlite.finalize(stmt);

    var bind_idx: c_int = 1;
    if (status) |s| {
        try tix.sqlite.bindText(stmt, bind_idx, s);
        bind_idx += 1;
    }
    if (assignee) |a| {
        try tix.sqlite.bindText(stmt, bind_idx, a);
        bind_idx += 1;
    }
    if (tag) |t| {
        try tix.sqlite.bindText(stmt, bind_idx, t);
    }

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try tix.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"status\":\"{s}\",\"title\":", .{
                tix.sqlite.columnText(stmt, 0),
                tix.sqlite.columnText(stmt, 1),
            });
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 2));
            try stdout.print(",\"priority\":{d},\"assignee\":", .{tix.sqlite.columnInt(stmt, 3)});
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 4));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<16} {s:<11} {s:<3} {s:<12} {s}\n", .{ "ID", "STATUS", "PRI", "ASSIGNEE", "TITLE" });
        while (try tix.sqlite.step(stmt)) {
            const id = tix.sqlite.columnText(stmt, 0);
            const st = tix.sqlite.columnText(stmt, 1);
            const title_val = tix.sqlite.columnText(stmt, 2);
            const pri = tix.sqlite.columnInt(stmt, 3);
            const asn = tix.sqlite.columnText(stmt, 4);

            var title_buf: [30]u8 = undefined;
            const title_display = truncate(title_val, &title_buf, 30);
            var asn_buf: [12]u8 = undefined;
            const asn_display = truncate(asn, &asn_buf, 12);

            var pri_buf: [12]u8 = undefined;
            try stdout.print("{s:<16} {s:<11} {s:<3} {s:<12} {s}\n", .{ shortId(id), st, fmtPriority(&pri_buf, pri), asn_display, title_display });
        }
    }
}

fn cmdShow(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("id required", .{});

    var issue = try store.fetchIssue(id_input.?);
    defer issue.deinit(allocator);

    if (json) {
        try printIssueJsonWithComments(allocator, stdout, store, &issue);
    } else {
        try stdout.print("ID: {s}\n", .{issue.id});
        try stdout.print("Title: {s}\n", .{issue.title});
        try stdout.print("Status: {s}\n", .{issue.status});
        try stdout.print("Priority: {d}\n", .{issue.priority});
        try stdout.print("Assignee: {s}\n", .{if (issue.assignee.len > 0) issue.assignee else "(none)"});
        try stdout.print("Tags: ", .{});
        if (issue.tags.len == 0) {
            try stdout.print("(none)\n", .{});
        } else {
            for (issue.tags, 0..) |t, idx| {
                if (idx > 0) try stdout.writeAll(", ");
                try stdout.writeAll(t);
            }
            try stdout.writeByte('\n');
        }
        if (issue.body.len > 0) {
            try stdout.print("\n{s}\n", .{issue.body});
        }

        const stmt = try tix.sqlite.prepare(store.db, "SELECT id, author, body, created_at FROM comments WHERE issue_id = ? ORDER BY created_at ASC;");
        defer tix.sqlite.finalize(stmt);
        try tix.sqlite.bindText(stmt, 1, issue.id);

        var has_comments = false;
        while (try tix.sqlite.step(stmt)) {
            if (!has_comments) {
                try stdout.writeAll("\n─────────────────────────\nComments:\n");
                has_comments = true;
            }
            const author = tix.sqlite.columnText(stmt, 1);
            const body_text = tix.sqlite.columnText(stmt, 2);
            const author_display = if (author.len > 0) author else "(anonymous)";
            try stdout.print("\n  [{s}]\n  {s}\n", .{ author_display, body_text });
        }
    }
}

fn cmdEdit(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var title: ?[]const u8 = null;
    var body: ?[]const u8 = null;
    var status: ?[]const u8 = null;
    var priority: ?i32 = null;
    var assignee: ?[]const u8 = null;
    var add_tags: std.ArrayList([]const u8) = .empty;
    defer add_tags.deinit(allocator);
    var rm_tags: std.ArrayList([]const u8) = .empty;
    defer rm_tags.deinit(allocator);
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--title")) {
            i += 1;
            if (i >= args.len) die("--title requires a value", .{});
            title = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--body")) {
            i += 1;
            if (i >= args.len) die("--body requires a value", .{});
            body = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--status")) {
            i += 1;
            if (i >= args.len) die("--status requires a value", .{});
            if (!isValidStatus(args[i])) die("invalid status: {s}\nvalid statuses: open, in_progress, closed", .{args[i]});
            status = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--priority")) {
            i += 1;
            if (i >= args.len) die("--priority requires a value", .{});
            priority = parsePriority(args[i]);
            i += 1;
        } else if (std.mem.eql(u8, arg, "--assignee")) {
            i += 1;
            if (i >= args.len) die("--assignee requires a value", .{});
            assignee = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--add-tag")) {
            i += 1;
            if (i >= args.len) die("--add-tag requires a value", .{});
            try add_tags.append(allocator, args[i]);
            i += 1;
        } else if (std.mem.eql(u8, arg, "--rm-tag")) {
            i += 1;
            if (i >= args.len) die("--rm-tag requires a value", .{});
            try rm_tags.append(allocator, args[i]);
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (id_input == null) die("id required", .{});

    try store.updateIssue(id_input.?, title, body, status, priority, assignee, add_tags.items, rm_tags.items);

    if (!quiet) {
        const resolved = try store.resolveId(id_input.?);
        defer allocator.free(resolved);
        try stdout.print("{s}\n", .{resolved});
    }
}

fn cmdStatus(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    if (args.len < 2) die("usage: tix status <id> <open|in_progress|closed>", .{});

    const id_input = args[0];
    const status = args[1];
    if (!isValidStatus(status)) die("invalid status: {s}\nvalid statuses: open, in_progress, closed", .{status});

    try store.updateIssue(id_input, null, null, status, null, null, &.{}, &.{});

    const resolved = try store.resolveId(id_input);
    defer allocator.free(resolved);
    try stdout.print("{s}\n", .{resolved});
}

fn cmdAssign(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    if (args.len < 2) die("usage: tix assign <id> <assignee>", .{});

    const id_input = args[0];
    const assignee = args[1];

    try store.updateIssue(id_input, null, null, null, null, assignee, &.{}, &.{});

    const resolved = try store.resolveId(id_input);
    defer allocator.free(resolved);
    try stdout.print("{s}\n", .{resolved});
}

fn cmdComment(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var id_input: ?[]const u8 = null;
    var body: ?[]const u8 = null;
    var author: []const u8 = "";
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--message")) {
            i += 1;
            if (i >= args.len) die("-m requires a value", .{});
            body = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--author")) {
            i += 1;
            if (i >= args.len) die("--author requires a value", .{});
            author = args[i];
            i += 1;
        } else if (std.mem.eql(u8, arg, "--quiet") or std.mem.eql(u8, arg, "-q")) {
            quiet = true;
            i += 1;
        } else if (arg.len > 0 and arg[0] != '-') {
            id_input = arg;
            i += 1;
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--body")) {
            die("unknown flag: {s}\nhint: use -m or --message for the comment text", .{arg});
        } else {
            die("unknown flag: {s}\nusage: tix comment <id> -m \"text\" [--author a]", .{arg});
        }
    }

    if (id_input == null) die("id required\nusage: tix comment <id> -m \"text\" [--author a]", .{});
    if (body == null) die("-m required\nusage: tix comment <id> -m \"text\" [--author a]", .{});

    const comment_id = try store.addComment(id_input.?, author, body.?);
    defer allocator.free(comment_id);

    if (!quiet) {
        try stdout.print("{s}\n", .{comment_id});
    }
}

fn cmdDep(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    if (args.len < 4) die("usage: tix dep <add|rm> <id> <blocks|relates> <target>", .{});

    const action = args[0];
    const id_input = args[1];
    const kind = args[2];
    const target = args[3];

    if (std.mem.eql(u8, action, "add")) {
        try store.addDep(id_input, kind, target);
    } else if (std.mem.eql(u8, action, "rm")) {
        try store.removeDep(id_input, kind, target);
    } else {
        die("unknown action: {s}", .{action});
    }

    const resolved = try store.resolveId(id_input);
    defer allocator.free(resolved);
    try stdout.print("{s}\n", .{resolved});
}

fn cmdReady(allocator: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var json = false;
    var assignee: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--assignee")) {
            i += 1;
            if (i >= args.len) die("--assignee requires a value", .{});
            assignee = args[i];
            i += 1;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);

    try sql.appendSlice(allocator,
        \\WITH RECURSIVE blockers(src, dst) AS (
        \\  SELECT d.src_id, d.dst_id FROM deps d
        \\  JOIN issues si ON si.id = d.src_id
        \\  WHERE d.kind = 'blocks' AND d.state = 'active' AND si.status IN ('open','in_progress')
        \\  UNION
        \\  SELECT b.src, d.dst_id FROM blockers b
        \\  JOIN deps d ON d.src_id = b.dst AND d.kind = 'blocks' AND d.state = 'active'
        \\  JOIN issues si ON si.id = d.src_id WHERE si.status IN ('open','in_progress')
        \\)
        \\SELECT i.id, i.status, i.title, i.priority, i.assignee FROM issues i
        \\WHERE i.status = 'open'
        \\AND NOT EXISTS (SELECT 1 FROM blockers b JOIN issues bi ON bi.id = b.src WHERE b.dst = i.id AND bi.status IN ('open','in_progress'))
    );

    if (assignee != null) {
        try sql.appendSlice(allocator, " AND i.assignee = ?");
    }
    try sql.appendSlice(allocator, " ORDER BY i.priority, i.updated_at DESC;");

    const stmt = try tix.sqlite.prepare(store.db, sql.items);
    defer tix.sqlite.finalize(stmt);

    if (assignee) |a| {
        try tix.sqlite.bindText(stmt, 1, a);
    }

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try tix.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"status\":\"{s}\",\"title\":", .{
                tix.sqlite.columnText(stmt, 0),
                tix.sqlite.columnText(stmt, 1),
            });
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 2));
            try stdout.print(",\"priority\":{d},\"assignee\":", .{tix.sqlite.columnInt(stmt, 3)});
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 4));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<16} {s:<3} {s:<12} {s}\n", .{ "ID", "PRI", "ASSIGNEE", "TITLE" });
        while (try tix.sqlite.step(stmt)) {
            const id = tix.sqlite.columnText(stmt, 0);
            const title_val = tix.sqlite.columnText(stmt, 2);
            const pri = tix.sqlite.columnInt(stmt, 3);
            const asn = tix.sqlite.columnText(stmt, 4);

            var title_buf: [40]u8 = undefined;
            const title_display = truncate(title_val, &title_buf, 40);
            var asn_buf: [12]u8 = undefined;
            const asn_display = truncate(asn, &asn_buf, 12);

            var pri_buf: [12]u8 = undefined;
            try stdout.print("{s:<16} {s:<3} {s:<12} {s}\n", .{ shortId(id), fmtPriority(&pri_buf, pri), asn_display, title_display });
        }
    }
}

fn cmdSearch(_: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, args: []const [:0]const u8) !void {
    var query: ?[]const u8 = null;
    var json = false;

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (arg.len > 0 and arg[0] != '-') {
            query = arg;
        } else {
            die("unknown flag: {s}", .{arg});
        }
    }

    if (query == null) die("query required", .{});

    const sql =
        \\SELECT i.id, i.status, i.title, i.priority, i.assignee
        \\FROM issues_fts JOIN issues i ON i.rowid = issues_fts.rowid
        \\WHERE issues_fts MATCH ?
        \\ORDER BY bm25(issues_fts), i.updated_at DESC;
    ;

    const stmt = try tix.sqlite.prepare(store.db, sql);
    defer tix.sqlite.finalize(stmt);
    try tix.sqlite.bindText(stmt, 1, query.?);

    if (json) {
        try stdout.writeByte('[');
        var first = true;
        while (try tix.sqlite.step(stmt)) {
            if (!first) try stdout.writeByte(',');
            first = false;
            try stdout.print("{{\"id\":\"{s}\",\"status\":\"{s}\",\"title\":", .{
                tix.sqlite.columnText(stmt, 0),
                tix.sqlite.columnText(stmt, 1),
            });
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 2));
            try stdout.print(",\"priority\":{d},\"assignee\":", .{tix.sqlite.columnInt(stmt, 3)});
            try writeJsonString(stdout, tix.sqlite.columnText(stmt, 4));
            try stdout.writeByte('}');
        }
        try stdout.writeAll("]\n");
    } else {
        try stdout.print("{s:<16} {s:<11} {s:<3} {s}\n", .{ "ID", "STATUS", "PRI", "TITLE" });
        while (try tix.sqlite.step(stmt)) {
            const id = tix.sqlite.columnText(stmt, 0);
            const st = tix.sqlite.columnText(stmt, 1);
            const title_val = tix.sqlite.columnText(stmt, 2);
            const pri = tix.sqlite.columnInt(stmt, 3);

            var title_buf: [40]u8 = undefined;
            const title_display = truncate(title_val, &title_buf, 40);

            var pri_buf: [12]u8 = undefined;
            try stdout.print("{s:<16} {s:<11} {s:<3} {s}\n", .{ shortId(id), st, fmtPriority(&pri_buf, pri), title_display });
        }
    }
}

fn printIssueJson(stdout: *std.Io.Writer, issue: *const tix.Issue) !void {
    try stdout.print("{{\"id\":\"{s}\",\"title\":", .{issue.id});
    try writeJsonString(stdout, issue.title);
    try stdout.writeAll(",\"body\":");
    try writeJsonString(stdout, issue.body);
    try stdout.print(",\"status\":\"{s}\",\"priority\":{d},\"assignee\":", .{ issue.status, issue.priority });
    try writeJsonString(stdout, issue.assignee);
    try stdout.writeAll(",\"tags\":[");
    for (issue.tags, 0..) |t, i| {
        if (i > 0) try stdout.writeByte(',');
        try writeJsonString(stdout, t);
    }
    try stdout.writeAll("]}\n");
}

fn printIssueJsonWithComments(_: std.mem.Allocator, stdout: *std.Io.Writer, store: *Store, issue: *const tix.Issue) !void {
    try stdout.print("{{\"id\":\"{s}\",\"title\":", .{issue.id});
    try writeJsonString(stdout, issue.title);
    try stdout.writeAll(",\"body\":");
    try writeJsonString(stdout, issue.body);
    try stdout.print(",\"status\":\"{s}\",\"priority\":{d},\"assignee\":", .{ issue.status, issue.priority });
    try writeJsonString(stdout, issue.assignee);
    try stdout.writeAll(",\"tags\":[");
    for (issue.tags, 0..) |t, i| {
        if (i > 0) try stdout.writeByte(',');
        try writeJsonString(stdout, t);
    }
    try stdout.writeAll("],\"comments\":[");

    const stmt = try tix.sqlite.prepare(store.db, "SELECT id, author, body, created_at FROM comments WHERE issue_id = ? ORDER BY created_at ASC;");
    defer tix.sqlite.finalize(stmt);
    try tix.sqlite.bindText(stmt, 1, issue.id);

    var first = true;
    while (try tix.sqlite.step(stmt)) {
        if (!first) try stdout.writeByte(',');
        first = false;
        try stdout.print("{{\"id\":\"{s}\",\"author\":", .{tix.sqlite.columnText(stmt, 0)});
        try writeJsonString(stdout, tix.sqlite.columnText(stmt, 1));
        try stdout.writeAll(",\"body\":");
        try writeJsonString(stdout, tix.sqlite.columnText(stmt, 2));
        try stdout.print(",\"created_at\":{d}}}", .{tix.sqlite.columnInt64(stmt, 3)});
    }
    try stdout.writeAll("]}\n");
}

fn discoverStore(allocator: std.mem.Allocator, io: std.Io, environ_map: *std.process.Environ.Map) ![]u8 {
    if (environ_map.get("TIX_STORE")) |env| {
        if (std.fs.path.isAbsolute(env)) {
            return try allocator.dupe(u8, env);
        }
        const cwd = try std.process.currentPathAlloc(io, allocator);
        defer allocator.free(cwd);
        return try std.fs.path.join(allocator, &.{ cwd, env });
    }

    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    var current: []const u8 = cwd;
    while (true) {
        const candidate = try std.fs.path.join(allocator, &.{ current, ".tix" });
        if (dirExists(io, candidate)) return candidate;
        allocator.free(candidate);

        const parent = std.fs.path.dirname(current) orelse break;
        if (std.mem.eql(u8, parent, current)) break;
        current = parent;
    }

    return tix.StoreError.StoreNotFound;
}

fn dirExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

// Zig 0.16 std.fmt forces a '+' sign on signed integers formatted with a
// width, so render the number first and pad it as a string.
fn fmtPriority(buf: []u8, pri: i32) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{pri}) catch "?";
}

fn isValidStatus(s: []const u8) bool {
    return std.mem.eql(u8, s, "open") or std.mem.eql(u8, s, "in_progress") or std.mem.eql(u8, s, "closed");
}

fn parsePriority(arg: []const u8) i32 {
    const p = std.fmt.parseInt(i32, arg, 10) catch die("invalid priority: {s} (use 1-5, 1 = highest)", .{arg});
    if (p < 1 or p > 5) die("invalid priority: {s} (use 1-5, 1 = highest)", .{arg});
    return p;
}

fn shortId(id: []const u8) []const u8 {
    return if (id.len > 16) id[0..16] else id;
}

fn truncate(s: []const u8, buf: []u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var copy_len = max -| 3;
    // back off to a codepoint boundary so we never emit a torn UTF-8 sequence
    while (copy_len > 0 and (s[copy_len] & 0xC0) == 0x80) copy_len -= 1;
    @memcpy(buf[0..copy_len], s[0..copy_len]);
    buf[copy_len] = '.';
    buf[copy_len + 1] = '.';
    buf[copy_len + 2] = '.';
    return buf[0 .. copy_len + 3];
}

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

fn dieOnError(err: anyerror) noreturn {
    const msg: []const u8 = switch (err) {
        tix.StoreError.StoreNotFound => "No .tix store found. Run 'tix init' first.",
        tix.StoreError.IssueNotFound => "Issue not found.",
        tix.StoreError.IssueIdAmbiguous => "Ambiguous ID. Use more characters.",
        tix.StoreError.InvalidDepKind => "Invalid dep kind. Use: blocks, relates.",
        tix.StoreError.SelfDependency => "Issue cannot depend on itself.",
        else => {
            std.debug.print("error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        },
    };
    std.debug.print("{s}\n", .{msg});
    std.process.exit(1);
}

fn printUsage() void {
    std.debug.print(
        \\tix - minimal issue tracker for humans and agents
        \\
        \\Usage: tix <command> [args] [--json]
        \\
        \\Commands:
        \\  init [--prefix p]           Create .tix store
        \\  add "title" [-b body] [-p 1-5] [-a assignee] [-t tag]
        \\                              Create issue (alias: new)
        \\  list [--status s] [--assignee a] [--tag t]
        \\                              List issues (alias: ls)
        \\  show <id>                   Show issue details
        \\  edit <id> [--title t] [--body b] [--status s] [--priority p]
        \\       [--assignee a] [--add-tag t] [--rm-tag t]
        \\                              Update issue
        \\  status <id> <open|in_progress|closed>
        \\                              Change status
        \\  assign <id> <assignee>      Assign issue
        \\  comment <id> -m "text" [--author a]
        \\                              Add comment
        \\  dep <add|rm> <id> <blocks|relates> <target>
        \\                              Manage dependencies
        \\  ready [--assignee a]        List unblocked issues
        \\  search <query>              Full-text search
        \\
        \\Options:
        \\  --json      Output JSON
        \\  --quiet/-q  Output ID only
        \\
        \\Store discovery: TIX_STORE env > walk up for .tix
        \\
    , .{});
}
