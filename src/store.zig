const std = @import("std");
const sqlite = @import("sqlite.zig");
const ids = @import("ids.zig");

fn writeJsonStringList(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    try buf.print(allocator, "\\u{x:0>4}", .{c});
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
    try buf.append(allocator, '"');
}

pub const StoreError = error{
    StoreNotFound,
    IssueNotFound,
    IssueIdAmbiguous,
    InvalidDepKind,
    SelfDependency,
    DatabaseBusy,
} || sqlite.Error;

pub const Issue = struct {
    id: []const u8,
    title: []const u8,
    body: []const u8,
    status: []const u8,
    priority: i32,
    assignee: []const u8,
    created_at: i64,
    updated_at: i64,
    tags: []const []const u8,

    pub fn deinit(self: *Issue, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        allocator.free(self.body);
        allocator.free(self.status);
        allocator.free(self.assignee);
        for (self.tags) |tag| allocator.free(tag);
        allocator.free(self.tags);
    }
};

pub const Comment = struct {
    id: []const u8,
    issue_id: []const u8,
    author: []const u8,
    body: []const u8,
    created_at: i64,

    pub fn deinit(self: *Comment, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.issue_id);
        allocator.free(self.author);
        allocator.free(self.body);
    }
};

pub const Dep = struct {
    src_id: []const u8,
    dst_id: []const u8,
    kind: []const u8,
    state: []const u8,

    pub fn deinit(self: *Dep, allocator: std.mem.Allocator) void {
        allocator.free(self.src_id);
        allocator.free(self.dst_id);
        allocator.free(self.kind);
        allocator.free(self.state);
    }
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sqlite.c.sqlite3,
    store_dir: []const u8,
    jsonl_path: []const u8,
    ulid: ids.Generator,
    prefix: []const u8,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, store_dir: []const u8) !Store {
        const db_path = try std.fs.path.join(allocator, &.{ store_dir, "issues.db" });
        defer allocator.free(db_path);
        const jsonl_path = try std.fs.path.join(allocator, &.{ store_dir, "issues.jsonl" });
        errdefer allocator.free(jsonl_path);

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);

        const db = try sqlite.open(db_path_z);
        errdefer sqlite.close(db);

        var store = Store{
            .allocator = allocator,
            .io = io,
            .db = db,
            .store_dir = try allocator.dupe(u8, store_dir),
            .jsonl_path = jsonl_path,
            .ulid = ids.Generator.init(seedFromTime(io)),
            .prefix = &.{},
        };
        errdefer allocator.free(store.store_dir);

        try store.setPragmas();
        try store.ensureSchema();
        try store.loadPrefix();
        try store.importIfNeeded();
        return store;
    }

    pub fn deinit(self: *Store) void {
        sqlite.close(self.db);
        self.allocator.free(self.store_dir);
        self.allocator.free(self.jsonl_path);
        if (self.prefix.len > 0) self.allocator.free(self.prefix);
    }

    fn setPragmas(self: *Store) !void {
        try sqlite.exec(self.db, "PRAGMA journal_mode=WAL;");
        try sqlite.exec(self.db, "PRAGMA synchronous=NORMAL;");
        try sqlite.exec(self.db, "PRAGMA busy_timeout=30000;");
        try sqlite.exec(self.db, "PRAGMA foreign_keys=ON;");
    }

    fn ensureSchema(self: *Store) !void {
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS issues (
            \\  id TEXT PRIMARY KEY,
            \\  title TEXT NOT NULL,
            \\  body TEXT NOT NULL,
            \\  status TEXT NOT NULL,
            \\  priority INTEGER NOT NULL,
            \\  assignee TEXT NOT NULL DEFAULT '',
            \\  created_at INTEGER NOT NULL,
            \\  updated_at INTEGER NOT NULL
            \\);
        );
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS tags (
            \\  id INTEGER PRIMARY KEY,
            \\  name TEXT NOT NULL UNIQUE
            \\);
        );
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS issue_tags (
            \\  issue_id TEXT NOT NULL,
            \\  tag_id INTEGER NOT NULL,
            \\  UNIQUE(issue_id, tag_id)
            \\);
        );
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS comments (
            \\  id TEXT PRIMARY KEY,
            \\  issue_id TEXT NOT NULL,
            \\  author TEXT NOT NULL DEFAULT '',
            \\  body TEXT NOT NULL,
            \\  created_at INTEGER NOT NULL
            \\);
        );
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS deps (
            \\  src_id TEXT NOT NULL,
            \\  dst_id TEXT NOT NULL,
            \\  kind TEXT NOT NULL,
            \\  state TEXT NOT NULL DEFAULT 'active',
            \\  PRIMARY KEY(src_id, dst_id, kind)
            \\);
        );
        try sqlite.exec(self.db,
            \\CREATE TABLE IF NOT EXISTS meta (
            \\  key TEXT PRIMARY KEY,
            \\  value TEXT NOT NULL
            \\);
        );
        sqlite.exec(self.db, "CREATE VIRTUAL TABLE IF NOT EXISTS issues_fts USING fts5(title, body, comments);") catch {};
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_issues_status ON issues(status);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_issues_assignee ON issues(assignee);");
        try sqlite.exec(self.db, "CREATE INDEX IF NOT EXISTS idx_deps_dst ON deps(dst_id);");
    }

    fn loadPrefix(self: *Store) !void {
        const stmt = try sqlite.prepare(self.db, "SELECT value FROM meta WHERE key = 'prefix';");
        defer sqlite.finalize(stmt);
        if (try sqlite.step(stmt)) {
            self.prefix = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0));
        } else {
            const base = std.fs.path.basename(std.fs.path.dirname(self.store_dir) orelse "do");
            self.prefix = try self.allocator.dupe(u8, if (base.len > 0) base else "do");
            try self.setMeta("prefix", self.prefix);
        }
    }

    pub fn setPrefix(self: *Store, prefix: []const u8) !void {
        try self.setMeta("prefix", prefix);
        if (self.prefix.len > 0) self.allocator.free(self.prefix);
        self.prefix = try self.allocator.dupe(u8, prefix);
    }

    fn setMeta(self: *Store, key: []const u8, value: []const u8) !void {
        const stmt = try sqlite.prepare(self.db, "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?);");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        try sqlite.bindText(stmt, 2, value);
        _ = try sqlite.step(stmt);
    }

    fn getMeta(self: *Store, key: []const u8) !?[]const u8 {
        const stmt = try sqlite.prepare(self.db, "SELECT value FROM meta WHERE key = ?;");
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, key);
        if (try sqlite.step(stmt)) {
            return try self.allocator.dupe(u8, sqlite.columnText(stmt, 0));
        }
        return null;
    }

    fn getMetaInt(self: *Store, key: []const u8) !?i64 {
        if (try self.getMeta(key)) |val| {
            defer self.allocator.free(val);
            return std.fmt.parseInt(i64, val, 10) catch null;
        }
        return null;
    }

    fn setMetaInt(self: *Store, key: []const u8, value: i64) !void {
        var buf: [32]u8 = undefined;
        const str = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        try self.setMeta(key, str);
    }

    fn importIfNeeded(self: *Store) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);
        const len = try file.length(self.io);
        const size: i64 = @intCast(len);

        const stored_offset = (try self.getMetaInt("jsonl_offset")) orelse 0;
        if (size == stored_offset) return;
        if (size < stored_offset) {
            try self.fullReimport();
            return;
        }
        try self.importFromOffset(stored_offset);
    }

    fn fullReimport(self: *Store) !void {
        try sqlite.exec(self.db, "DELETE FROM issues;");
        try sqlite.exec(self.db, "DELETE FROM comments;");
        try sqlite.exec(self.db, "DELETE FROM deps;");
        try sqlite.exec(self.db, "DELETE FROM issue_tags;");
        try sqlite.exec(self.db, "DELETE FROM issues_fts;");
        try self.importFromOffset(0);
    }

    pub fn forceReimport(self: *Store) !void {
        try self.fullReimport();
    }

    fn importFromOffset(self: *Store, offset: i64) !void {
        const file = std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{}) catch return;
        defer file.close(self.io);

        const size = try file.length(self.io);
        if (size <= @as(u64, @intCast(offset))) return;

        const read_size = size - @as(u64, @intCast(offset));
        const content = try self.allocator.alloc(u8, read_size);
        defer self.allocator.free(content);

        const bytes_read = try file.readPositionalAll(self.io, content, @intCast(offset));
        const actual_content = content[0..bytes_read];

        var lines = std.mem.splitScalar(u8, actual_content, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            self.importLine(line) catch continue;
        }

        try self.setMetaInt("jsonl_offset", @intCast(size));
    }

    fn importLine(self: *Store, line: []const u8) !void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();

        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const type_val = obj.get("type") orelse return;
        if (type_val != .string) return;
        const record_type = type_val.string;

        if (std.mem.eql(u8, record_type, "issue")) {
            try self.importIssue(obj);
        } else if (std.mem.eql(u8, record_type, "comment")) {
            try self.importComment(obj);
        } else if (std.mem.eql(u8, record_type, "dep")) {
            try self.importDep(obj);
        }
    }

    fn importIssue(self: *Store, obj: std.json.ObjectMap) !void {
        const id = (obj.get("id") orelse return).string;
        const title = (obj.get("title") orelse return).string;
        const body = if (obj.get("body")) |v| (if (v == .string) v.string else "") else "";
        const status = (obj.get("status") orelse return).string;
        const priority_val = obj.get("priority") orelse return;
        const priority: i32 = if (priority_val == .integer) @intCast(priority_val.integer) else 2;
        const assignee = if (obj.get("assignee")) |v| (if (v == .string) v.string else "") else "";
        const created_val = obj.get("created_at") orelse return;
        const created: i64 = if (created_val == .integer) created_val.integer else 0;
        const updated_val = obj.get("updated_at") orelse obj.get("created_at") orelse return;
        const updated: i64 = if (updated_val == .integer) updated_val.integer else created;

        const stmt = try sqlite.prepare(self.db,
            \\INSERT OR REPLACE INTO issues(id, title, body, status, priority, assignee, created_at, updated_at)
            \\VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, title);
        try sqlite.bindText(stmt, 3, body);
        try sqlite.bindText(stmt, 4, status);
        try sqlite.bindInt(stmt, 5, priority);
        try sqlite.bindText(stmt, 6, assignee);
        try sqlite.bindInt64(stmt, 7, created);
        try sqlite.bindInt64(stmt, 8, updated);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, title, body, id);

        if (obj.get("tags")) |tags_val| {
            if (tags_val == .array) {
                const del_stmt = try sqlite.prepare(self.db, "DELETE FROM issue_tags WHERE issue_id = ?;");
                defer sqlite.finalize(del_stmt);
                try sqlite.bindText(del_stmt, 1, id);
                _ = try sqlite.step(del_stmt);

                for (tags_val.array.items) |tag_val| {
                    if (tag_val == .string) {
                        try self.addTag(id, tag_val.string);
                    }
                }
            }
        }
    }

    fn importComment(self: *Store, obj: std.json.ObjectMap) !void {
        const id = (obj.get("id") orelse return).string;
        const issue_id = (obj.get("issue_id") orelse return).string;
        const author = if (obj.get("author")) |v| (if (v == .string) v.string else "") else "";
        const body = (obj.get("body") orelse return).string;
        const created_val = obj.get("created_at") orelse return;
        const created: i64 = if (created_val == .integer) created_val.integer else 0;

        const stmt = try sqlite.prepare(self.db,
            \\INSERT OR REPLACE INTO comments(id, issue_id, author, body, created_at)
            \\VALUES (?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, issue_id);
        try sqlite.bindText(stmt, 3, author);
        try sqlite.bindText(stmt, 4, body);
        try sqlite.bindInt64(stmt, 5, created);
        _ = try sqlite.step(stmt);
    }

    fn importDep(self: *Store, obj: std.json.ObjectMap) !void {
        const src_id = (obj.get("src_id") orelse return).string;
        const dst_id = (obj.get("dst_id") orelse return).string;
        const kind = (obj.get("kind") orelse return).string;
        const state = if (obj.get("state")) |v| (if (v == .string) v.string else "active") else "active";

        if (std.mem.eql(u8, state, "removed")) {
            const del_stmt = try sqlite.prepare(self.db, "DELETE FROM deps WHERE src_id = ? AND dst_id = ? AND kind = ?;");
            defer sqlite.finalize(del_stmt);
            try sqlite.bindText(del_stmt, 1, src_id);
            try sqlite.bindText(del_stmt, 2, dst_id);
            try sqlite.bindText(del_stmt, 3, kind);
            _ = try sqlite.step(del_stmt);
        } else {
            const stmt = try sqlite.prepare(self.db,
                \\INSERT OR REPLACE INTO deps(src_id, dst_id, kind, state)
                \\VALUES (?, ?, ?, ?);
            );
            defer sqlite.finalize(stmt);
            try sqlite.bindText(stmt, 1, src_id);
            try sqlite.bindText(stmt, 2, dst_id);
            try sqlite.bindText(stmt, 3, kind);
            try sqlite.bindText(stmt, 4, state);
            _ = try sqlite.step(stmt);
        }
    }

    fn updateFts(self: *Store, rowid: i64, title: []const u8, body: []const u8, issue_id: []const u8) !void {
        var comments_buf: std.ArrayList(u8) = .empty;
        defer comments_buf.deinit(self.allocator);

        const cmt_stmt = try sqlite.prepare(self.db, "SELECT body FROM comments WHERE issue_id = ?;");
        defer sqlite.finalize(cmt_stmt);
        try sqlite.bindText(cmt_stmt, 1, issue_id);
        while (try sqlite.step(cmt_stmt)) {
            if (comments_buf.items.len > 0) try comments_buf.append(self.allocator, ' ');
            try comments_buf.appendSlice(self.allocator, sqlite.columnText(cmt_stmt, 0));
        }

        const del = try sqlite.prepare(self.db, "DELETE FROM issues_fts WHERE rowid = ?;");
        defer sqlite.finalize(del);
        try sqlite.bindInt64(del, 1, rowid);
        _ = try sqlite.step(del);

        const ins = try sqlite.prepare(self.db, "INSERT INTO issues_fts(rowid, title, body, comments) VALUES (?, ?, ?, ?);");
        defer sqlite.finalize(ins);
        try sqlite.bindInt64(ins, 1, rowid);
        try sqlite.bindText(ins, 2, title);
        try sqlite.bindText(ins, 3, body);
        try sqlite.bindText(ins, 4, comments_buf.items);
        _ = try sqlite.step(ins);
    }

    fn addTag(self: *Store, issue_id: []const u8, tag: []const u8) !void {
        const ins_tag = try sqlite.prepare(self.db, "INSERT OR IGNORE INTO tags(name) VALUES (?);");
        defer sqlite.finalize(ins_tag);
        try sqlite.bindText(ins_tag, 1, tag);
        _ = try sqlite.step(ins_tag);

        const link = try sqlite.prepare(self.db,
            \\INSERT OR IGNORE INTO issue_tags(issue_id, tag_id)
            \\SELECT ?, id FROM tags WHERE name = ?;
        );
        defer sqlite.finalize(link);
        try sqlite.bindText(link, 1, issue_id);
        try sqlite.bindText(link, 2, tag);
        _ = try sqlite.step(link);
    }

    pub fn createIssue(self: *Store, title: []const u8, body: []const u8, priority: i32, assignee: []const u8, tag_list: []const []const u8) ![]u8 {
        const now_ms: i64 = std.Io.Clock.now(.real, self.io).toMilliseconds();

        var hash_input: std.ArrayList(u8) = .empty;
        defer hash_input.deinit(self.allocator);
        try hash_input.appendSlice(self.allocator, title);
        var ts_buf: [20]u8 = undefined;
        const ts_str = std.fmt.bufPrint(&ts_buf, "{d}", .{now_ms}) catch unreachable;
        try hash_input.appendSlice(self.allocator, ts_str);

        const hash = ids.shortHash(hash_input.items);
        const id = try std.fmt.allocPrint(self.allocator, "{s}-{s}", .{ self.prefix, hash });
        errdefer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db,
            \\INSERT INTO issues(id, title, body, status, priority, assignee, created_at, updated_at)
            \\VALUES (?, ?, ?, 'open', ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);
        try sqlite.bindText(stmt, 2, title);
        try sqlite.bindText(stmt, 3, body);
        try sqlite.bindInt(stmt, 4, priority);
        try sqlite.bindText(stmt, 5, assignee);
        try sqlite.bindInt64(stmt, 6, now_ms);
        try sqlite.bindInt64(stmt, 7, now_ms);
        _ = try sqlite.step(stmt);

        const rowid = sqlite.lastInsertRowId(self.db);
        try self.updateFts(rowid, title, body, id);

        for (tag_list) |tag| {
            try self.addTag(id, tag);
        }

        try self.appendIssueJsonl(id, title, body, "open", priority, assignee, tag_list, now_ms, now_ms);

        return id;
    }

    fn openOrCreateJsonl(self: *Store) !std.Io.File {
        return std.Io.Dir.openFileAbsolute(self.io, self.jsonl_path, .{ .mode = .read_write }) catch |err| {
            if (err == error.FileNotFound) {
                return std.Io.Dir.createFileAbsolute(self.io, self.jsonl_path, .{ .read = true, .truncate = false });
            }
            return err;
        };
    }

    fn appendIssueJsonl(self: *Store, id: []const u8, title: []const u8, body: []const u8, status: []const u8, priority: i32, assignee: []const u8, tag_list: []const []const u8, created: i64, updated: i64) !void {
        const file = try self.openOrCreateJsonl();
        defer file.close(self.io);
        const offset = try file.length(self.io);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);

        try buf.appendSlice(self.allocator, "{\"type\":\"issue\",\"id\":\"");
        try buf.appendSlice(self.allocator, id);
        try buf.appendSlice(self.allocator, "\",\"title\":");
        try writeJsonStringList(&buf, self.allocator, title);
        try buf.appendSlice(self.allocator, ",\"body\":");
        try writeJsonStringList(&buf, self.allocator, body);
        try buf.print(self.allocator, ",\"status\":\"{s}\",\"priority\":{d},\"assignee\":", .{ status, priority });
        try writeJsonStringList(&buf, self.allocator, assignee);
        try buf.print(self.allocator, ",\"created_at\":{d},\"updated_at\":{d},\"tags\":[", .{ created, updated });
        for (tag_list, 0..) |tag, i| {
            if (i > 0) try buf.append(self.allocator, ',');
            try writeJsonStringList(&buf, self.allocator, tag);
        }
        try buf.appendSlice(self.allocator, "]}\n");

        try file.writePositionalAll(self.io, buf.items, offset);
    }

    pub fn updateIssue(self: *Store, id: []const u8, title: ?[]const u8, body: ?[]const u8, status: ?[]const u8, priority: ?i32, assignee: ?[]const u8, add_tags: []const []const u8, rm_tags: []const []const u8) !void {
        var issue = try self.fetchIssue(id);
        defer issue.deinit(self.allocator);

        const now_ms: i64 = std.Io.Clock.now(.real, self.io).toMilliseconds();
        const new_title = title orelse issue.title;
        const new_body = body orelse issue.body;
        const new_status = status orelse issue.status;
        const new_priority = priority orelse issue.priority;
        const new_assignee = assignee orelse issue.assignee;

        const stmt = try sqlite.prepare(self.db,
            \\UPDATE issues SET title = ?, body = ?, status = ?, priority = ?, assignee = ?, updated_at = ?
            \\WHERE id = ?;
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, new_title);
        try sqlite.bindText(stmt, 2, new_body);
        try sqlite.bindText(stmt, 3, new_status);
        try sqlite.bindInt(stmt, 4, new_priority);
        try sqlite.bindText(stmt, 5, new_assignee);
        try sqlite.bindInt64(stmt, 6, now_ms);
        try sqlite.bindText(stmt, 7, id);
        _ = try sqlite.step(stmt);

        for (add_tags) |tag| {
            try self.addTag(id, tag);
        }
        for (rm_tags) |tag| {
            const del = try sqlite.prepare(self.db,
                \\DELETE FROM issue_tags WHERE issue_id = ? AND tag_id = (SELECT id FROM tags WHERE name = ?);
            );
            defer sqlite.finalize(del);
            try sqlite.bindText(del, 1, id);
            try sqlite.bindText(del, 2, tag);
            _ = try sqlite.step(del);
        }

        var current_tags: std.ArrayList([]const u8) = .empty;
        defer {
            for (current_tags.items) |t| self.allocator.free(t);
            current_tags.deinit(self.allocator);
        }
        const tag_stmt = try sqlite.prepare(self.db,
            \\SELECT t.name FROM tags t JOIN issue_tags it ON it.tag_id = t.id WHERE it.issue_id = ?;
        );
        defer sqlite.finalize(tag_stmt);
        try sqlite.bindText(tag_stmt, 1, id);
        while (try sqlite.step(tag_stmt)) {
            try current_tags.append(self.allocator, try self.allocator.dupe(u8, sqlite.columnText(tag_stmt, 0)));
        }

        const rowid_stmt = try sqlite.prepare(self.db, "SELECT rowid FROM issues WHERE id = ?;");
        defer sqlite.finalize(rowid_stmt);
        try sqlite.bindText(rowid_stmt, 1, id);
        if (try sqlite.step(rowid_stmt)) {
            const rowid = sqlite.columnInt64(rowid_stmt, 0);
            try self.updateFts(rowid, new_title, new_body, id);
        }

        try self.appendIssueJsonl(id, new_title, new_body, new_status, new_priority, new_assignee, current_tags.items, issue.created_at, now_ms);
    }

    pub fn fetchIssue(self: *Store, id_input: []const u8) !Issue {
        const id = try self.resolveId(id_input);
        defer self.allocator.free(id);

        const stmt = try sqlite.prepare(self.db,
            \\SELECT id, title, body, status, priority, assignee, created_at, updated_at FROM issues WHERE id = ?;
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, id);

        if (!try sqlite.step(stmt)) return StoreError.IssueNotFound;

        var tags: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (tags.items) |t| self.allocator.free(t);
            tags.deinit(self.allocator);
        }
        const tag_stmt = try sqlite.prepare(self.db,
            \\SELECT t.name FROM tags t JOIN issue_tags it ON it.tag_id = t.id WHERE it.issue_id = ?;
        );
        defer sqlite.finalize(tag_stmt);
        try sqlite.bindText(tag_stmt, 1, id);
        while (try sqlite.step(tag_stmt)) {
            try tags.append(self.allocator, try self.allocator.dupe(u8, sqlite.columnText(tag_stmt, 0)));
        }

        return Issue{
            .id = try self.allocator.dupe(u8, sqlite.columnText(stmt, 0)),
            .title = try self.allocator.dupe(u8, sqlite.columnText(stmt, 1)),
            .body = try self.allocator.dupe(u8, sqlite.columnText(stmt, 2)),
            .status = try self.allocator.dupe(u8, sqlite.columnText(stmt, 3)),
            .priority = sqlite.columnInt(stmt, 4),
            .assignee = try self.allocator.dupe(u8, sqlite.columnText(stmt, 5)),
            .created_at = sqlite.columnInt64(stmt, 6),
            .updated_at = sqlite.columnInt64(stmt, 7),
            .tags = try tags.toOwnedSlice(self.allocator),
        };
    }

    pub fn resolveId(self: *Store, input: []const u8) ![]u8 {
        const exact = try sqlite.prepare(self.db, "SELECT id FROM issues WHERE id = ?;");
        defer sqlite.finalize(exact);
        try sqlite.bindText(exact, 1, input);
        if (try sqlite.step(exact)) {
            return try self.allocator.dupe(u8, sqlite.columnText(exact, 0));
        }

        const prefix_pattern = try std.fmt.allocPrint(self.allocator, "{s}%", .{input});
        defer self.allocator.free(prefix_pattern);

        const prefix_stmt = try sqlite.prepare(self.db, "SELECT id FROM issues WHERE id LIKE ? LIMIT 2;");
        defer sqlite.finalize(prefix_stmt);
        try sqlite.bindText(prefix_stmt, 1, prefix_pattern);

        var matches: std.ArrayList([]u8) = .empty;
        defer {
            for (matches.items) |m| self.allocator.free(m);
            matches.deinit(self.allocator);
        }

        while (try sqlite.step(prefix_stmt)) {
            try matches.append(self.allocator, try self.allocator.dupe(u8, sqlite.columnText(prefix_stmt, 0)));
        }

        if (matches.items.len == 0) return StoreError.IssueNotFound;
        if (matches.items.len > 1) return StoreError.IssueIdAmbiguous;

        const result = matches.items[0];
        matches.items.len = 0;
        return result;
    }

    pub fn addComment(self: *Store, issue_id: []const u8, author: []const u8, body: []const u8) ![]u8 {
        const resolved_id = try self.resolveId(issue_id);
        defer self.allocator.free(resolved_id);

        const now_ms: i64 = std.Io.Clock.now(.real, self.io).toMilliseconds();
        const comment_id = try self.ulid.nextNow(self.io, self.allocator);
        errdefer self.allocator.free(comment_id);

        const stmt = try sqlite.prepare(self.db,
            \\INSERT INTO comments(id, issue_id, author, body, created_at) VALUES (?, ?, ?, ?, ?);
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, comment_id);
        try sqlite.bindText(stmt, 2, resolved_id);
        try sqlite.bindText(stmt, 3, author);
        try sqlite.bindText(stmt, 4, body);
        try sqlite.bindInt64(stmt, 5, now_ms);
        _ = try sqlite.step(stmt);

        // Update FTS index to include this comment's text
        const rowid_stmt = try sqlite.prepare(self.db, "SELECT rowid, title, body FROM issues WHERE id = ?;");
        defer sqlite.finalize(rowid_stmt);
        try sqlite.bindText(rowid_stmt, 1, resolved_id);
        if (try sqlite.step(rowid_stmt)) {
            const rowid = sqlite.columnInt64(rowid_stmt, 0);
            const issue_title = sqlite.columnText(rowid_stmt, 1);
            const issue_body = sqlite.columnText(rowid_stmt, 2);
            try self.updateFts(rowid, issue_title, issue_body, resolved_id);
        }

        try self.appendCommentJsonl(comment_id, resolved_id, author, body, now_ms);

        return comment_id;
    }

    fn appendCommentJsonl(self: *Store, id: []const u8, issue_id: []const u8, author: []const u8, body: []const u8, created: i64) !void {
        const file = try self.openOrCreateJsonl();
        defer file.close(self.io);
        const offset = try file.length(self.io);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);

        try buf.appendSlice(self.allocator, "{\"type\":\"comment\",\"id\":\"");
        try buf.appendSlice(self.allocator, id);
        try buf.appendSlice(self.allocator, "\",\"issue_id\":\"");
        try buf.appendSlice(self.allocator, issue_id);
        try buf.appendSlice(self.allocator, "\",\"author\":");
        try writeJsonStringList(&buf, self.allocator, author);
        try buf.appendSlice(self.allocator, ",\"body\":");
        try writeJsonStringList(&buf, self.allocator, body);
        try buf.print(self.allocator, ",\"created_at\":{d}}}\n", .{created});

        try file.writePositionalAll(self.io, buf.items, offset);
    }

    pub fn addDep(self: *Store, src_id: []const u8, kind: []const u8, dst_id: []const u8) !void {
        if (!std.mem.eql(u8, kind, "blocks") and !std.mem.eql(u8, kind, "relates")) {
            return StoreError.InvalidDepKind;
        }

        const resolved_src = try self.resolveId(src_id);
        defer self.allocator.free(resolved_src);
        const resolved_dst = try self.resolveId(dst_id);
        defer self.allocator.free(resolved_dst);

        if (std.mem.eql(u8, resolved_src, resolved_dst)) return StoreError.SelfDependency;

        const stmt = try sqlite.prepare(self.db,
            \\INSERT OR REPLACE INTO deps(src_id, dst_id, kind, state) VALUES (?, ?, ?, 'active');
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, resolved_src);
        try sqlite.bindText(stmt, 2, resolved_dst);
        try sqlite.bindText(stmt, 3, kind);
        _ = try sqlite.step(stmt);

        try self.appendDepJsonl(resolved_src, resolved_dst, kind, "active");
    }

    pub fn removeDep(self: *Store, src_id: []const u8, kind: []const u8, dst_id: []const u8) !void {
        const resolved_src = try self.resolveId(src_id);
        defer self.allocator.free(resolved_src);
        const resolved_dst = try self.resolveId(dst_id);
        defer self.allocator.free(resolved_dst);

        const stmt = try sqlite.prepare(self.db,
            \\DELETE FROM deps WHERE src_id = ? AND dst_id = ? AND kind = ?;
        );
        defer sqlite.finalize(stmt);
        try sqlite.bindText(stmt, 1, resolved_src);
        try sqlite.bindText(stmt, 2, resolved_dst);
        try sqlite.bindText(stmt, 3, kind);
        _ = try sqlite.step(stmt);

        try self.appendDepJsonl(resolved_src, resolved_dst, kind, "removed");
    }

    fn appendDepJsonl(self: *Store, src_id: []const u8, dst_id: []const u8, kind: []const u8, state: []const u8) !void {
        const file = try self.openOrCreateJsonl();
        defer file.close(self.io);
        const offset = try file.length(self.io);

        var buf: [512]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.print("{{\"type\":\"dep\",\"src_id\":\"{s}\",\"dst_id\":\"{s}\",\"kind\":\"{s}\",\"state\":\"{s}\"}}\n", .{ src_id, dst_id, kind, state });

        try file.writePositionalAll(self.io, w.buffered(), offset);
    }
};

fn seedFromTime(io: std.Io) u64 {
    const ts = std.Io.Clock.now(.real, io);
    const ms: i64 = ts.toMilliseconds();
    const ns: i96 = ts.toNanoseconds();
    return @as(u64, @bitCast(ms)) ^ @as(u64, @intCast(@as(u32, @truncate(@as(u96, @bitCast(ns))))));
}
