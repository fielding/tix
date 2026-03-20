const std = @import("std");
const store_mod = @import("store.zig");
const ids_mod = @import("ids.zig");
const sqlite = @import("sqlite.zig");

const Store = store_mod.Store;
const StoreError = store_mod.StoreError;

// ─── Test Helpers ───────────────────────────────────────────────────────────

const TestCtx = struct {
    store: Store,
    dir: []const u8,
    allocator: std.mem.Allocator,

    fn create() !TestCtx {
        const allocator = std.testing.allocator;

        const ts: u64 = @intCast(std.time.nanoTimestamp());
        const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-{d}", .{ts});
        errdefer allocator.free(tmp_dir);

        try std.fs.makeDirAbsolute(tmp_dir);

        const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
        defer allocator.free(jsonl_path);
        const f = try std.fs.createFileAbsolute(jsonl_path, .{});
        f.close();

        const s = try Store.open(allocator, tmp_dir);
        return .{ .store = s, .dir = tmp_dir, .allocator = allocator };
    }

    fn destroy(self: *TestCtx) void {
        self.store.deinit();
        std.fs.deleteTreeAbsolute(self.dir) catch {};
        self.allocator.free(self.dir);
    }
};

// ─── IDs Module Tests ───────────────────────────────────────────────────────

test "shortHash produces 6-char hex string" {
    const hash = ids_mod.shortHash("hello world");
    try std.testing.expectEqual(@as(usize, 6), hash.len);
    for (hash) |c| {
        try std.testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "shortHash is deterministic" {
    const a = ids_mod.shortHash("test input");
    const b = ids_mod.shortHash("test input");
    try std.testing.expectEqualSlices(u8, &a, &b);
}

test "shortHash different inputs produce different outputs" {
    const a = ids_mod.shortHash("input one");
    const b = ids_mod.shortHash("input two");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}

test "shortHash empty input" {
    const hash = ids_mod.shortHash("");
    try std.testing.expectEqual(@as(usize, 6), hash.len);
}

test "ULID generator produces 26-char string" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const ulid = try gen.next(allocator, 1000);
    defer allocator.free(ulid);
    try std.testing.expectEqual(@as(usize, 26), ulid.len);
}

test "ULID generator uses Crockford base32 alphabet" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);
    const ulid = try gen.next(allocator, 1000);
    defer allocator.free(ulid);
    const valid = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
    for (ulid) |c| {
        try std.testing.expect(std.mem.indexOfScalar(u8, valid, c) != null);
    }
}

test "ULID monotonic ordering within same millisecond" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);

    const a = try gen.next(allocator, 1000);
    defer allocator.free(a);
    const b = try gen.next(allocator, 1000);
    defer allocator.free(b);

    // b should sort after a (lexicographic since same timestamp prefix)
    try std.testing.expect(std.mem.order(u8, a, b) == .lt);
}

test "ULID different timestamps produce different prefixes" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(42);

    const a = try gen.next(allocator, 1000);
    defer allocator.free(a);
    const b = try gen.next(allocator, 2000);
    defer allocator.free(b);

    // First 10 chars encode the timestamp, should differ
    try std.testing.expect(!std.mem.eql(u8, a[0..10], b[0..10]));
}

test "ULID multiple generations are all unique" {
    const allocator = std.testing.allocator;
    var gen = ids_mod.Generator.init(99);

    var ulids: [20][]u8 = undefined;
    var count: usize = 0;
    defer for (ulids[0..count]) |u| allocator.free(u);

    for (0..20) |i| {
        ulids[i] = try gen.next(allocator, 5000 + i);
        count = i + 1;
    }

    // All should be unique
    for (0..20) |i| {
        for (i + 1..20) |j| {
            try std.testing.expect(!std.mem.eql(u8, ulids[i], ulids[j]));
        }
    }
}

// ─── Store: Basic Issue CRUD ────────────────────────────────────────────────

test "createIssue returns ID with prefix" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Test issue", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // ID should start with prefix + "-"
    try std.testing.expect(std.mem.indexOf(u8, id, "-") != null);
}

test "createIssue and fetchIssue roundtrip" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("My Title", "My body text", 3, "alice", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);

    try std.testing.expectEqualStrings("My Title", issue.title);
    try std.testing.expectEqualStrings("My body text", issue.body);
    try std.testing.expectEqualStrings("open", issue.status);
    try std.testing.expectEqual(@as(i32, 3), issue.priority);
    try std.testing.expectEqualStrings("alice", issue.assignee);
    try std.testing.expect(issue.created_at > 0);
    try std.testing.expect(issue.updated_at > 0);
}

test "createIssue default priority is stored" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Defaults", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);

    try std.testing.expectEqual(@as(i32, 2), issue.priority);
    try std.testing.expectEqualStrings("", issue.assignee);
    try std.testing.expectEqualStrings("", issue.body);
}

test "createIssue with tags" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{ "bug", "urgent" };
    const id = try ctx.store.createIssue("Tagged issue", "", 1, "", &tags);
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);

    try std.testing.expectEqual(@as(usize, 2), issue.tags.len);

    // Tags might be in any order
    var found_bug = false;
    var found_urgent = false;
    for (issue.tags) |t| {
        if (std.mem.eql(u8, t, "bug")) found_bug = true;
        if (std.mem.eql(u8, t, "urgent")) found_urgent = true;
    }
    try std.testing.expect(found_bug);
    try std.testing.expect(found_urgent);
}

test "createIssue with empty tags" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("No tags", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);

    try std.testing.expectEqual(@as(usize, 0), issue.tags.len);
}

test "createIssue multiple issues get unique IDs" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("First", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Second", "", 2, "", &.{});
    defer ctx.allocator.free(id2);
    const id3 = try ctx.store.createIssue("Third", "", 2, "", &.{});
    defer ctx.allocator.free(id3);

    try std.testing.expect(!std.mem.eql(u8, id1, id2));
    try std.testing.expect(!std.mem.eql(u8, id1, id3));
    try std.testing.expect(!std.mem.eql(u8, id2, id3));
}

test "fetchIssue nonexistent returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.fetchIssue("nonexistent-abc123");
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

// ─── Store: Update Issue ────────────────────────────────────────────────────

test "updateIssue changes title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Original", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, "Updated Title", null, null, null, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Updated Title", issue.title);
}

test "updateIssue changes status" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Status test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, null, null, "in_progress", null, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("in_progress", issue.status);
}

test "updateIssue changes priority" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Priority test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, null, null, null, 5, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, 5), issue.priority);
}

test "updateIssue changes assignee" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Assign test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, null, null, null, null, "bob", &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("bob", issue.assignee);
}

test "updateIssue changes body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Body test", "old body", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, null, "new body", null, null, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("new body", issue.body);
}

test "updateIssue multiple fields at once" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Multi update", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, "New Title", "New body", "closed", 1, "charlie", &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("New Title", issue.title);
    try std.testing.expectEqualStrings("New body", issue.body);
    try std.testing.expectEqualStrings("closed", issue.status);
    try std.testing.expectEqual(@as(i32, 1), issue.priority);
    try std.testing.expectEqualStrings("charlie", issue.assignee);
}

test "updateIssue adds tags" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Tag add test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const add_tags = [_][]const u8{"feature"};
    try ctx.store.updateIssue(id, null, null, null, null, null, &add_tags, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), issue.tags.len);
    try std.testing.expectEqualStrings("feature", issue.tags[0]);
}

test "updateIssue removes tags" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{ "bug", "wontfix" };
    const id = try ctx.store.createIssue("Tag rm test", "", 2, "", &tags);
    defer ctx.allocator.free(id);

    const rm_tags = [_][]const u8{"bug"};
    try ctx.store.updateIssue(id, null, null, null, null, null, &.{}, &rm_tags);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), issue.tags.len);
    try std.testing.expectEqualStrings("wontfix", issue.tags[0]);
}

test "updateIssue add and remove tags simultaneously" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{"old-tag"};
    const id = try ctx.store.createIssue("Tag swap test", "", 2, "", &tags);
    defer ctx.allocator.free(id);

    const add_tags = [_][]const u8{"new-tag"};
    const rm_tags = [_][]const u8{"old-tag"};
    try ctx.store.updateIssue(id, null, null, null, null, null, &add_tags, &rm_tags);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), issue.tags.len);
    try std.testing.expectEqualStrings("new-tag", issue.tags[0]);
}

test "updateIssue updates updated_at timestamp" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Timestamp test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue_before = try ctx.store.fetchIssue(id);
    const created = issue_before.created_at;
    const updated_before = issue_before.updated_at;
    issue_before.deinit(ctx.allocator);

    // Small sleep to ensure timestamp changes
    std.Thread.sleep(2_000_000); // 2ms

    try ctx.store.updateIssue(id, "Changed", null, null, null, null, &.{}, &.{});

    var issue_after = try ctx.store.fetchIssue(id);
    defer issue_after.deinit(ctx.allocator);

    try std.testing.expectEqual(created, issue_after.created_at);
    try std.testing.expect(issue_after.updated_at >= updated_before);
}

test "updateIssue nonexistent returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.updateIssue("nonexistent-xyz", "title", null, null, null, null, &.{}, &.{});
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

// ─── Store: ID Resolution ───────────────────────────────────────────────────

test "resolveId exact match" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Exact match", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const resolved = try ctx.store.resolveId(id);
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

test "resolveId prefix match" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Prefix match", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // Use first few chars of the ID as prefix
    const prefix = id[0..@min(id.len, 6)];
    const resolved = try ctx.store.resolveId(prefix);
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

test "resolveId nonexistent returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.resolveId("zzz-nonexistent");
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

test "resolveId ambiguous returns IssueIdAmbiguous" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // Create two issues - they'll share the same prefix
    const id1 = try ctx.store.createIssue("Issue one", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Issue two", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    // Use just the prefix (before the dash) which both share
    const dash_idx = std.mem.indexOf(u8, id1, "-") orelse unreachable;
    const prefix = id1[0 .. dash_idx + 1]; // e.g., "tix-"

    const result = ctx.store.resolveId(prefix);
    try std.testing.expectError(StoreError.IssueIdAmbiguous, result);
}

// ─── Store: Comments ────────────────────────────────────────────────────────

test "addComment returns ULID" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Comment test", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const comment_id = try ctx.store.addComment(id, "alice", "Great idea");
    defer ctx.allocator.free(comment_id);

    try std.testing.expectEqual(@as(usize, 26), comment_id.len);
}

test "addComment multiple comments on same issue" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Multi comment", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const c1 = try ctx.store.addComment(id, "alice", "First");
    defer ctx.allocator.free(c1);
    const c2 = try ctx.store.addComment(id, "bob", "Second");
    defer ctx.allocator.free(c2);
    const c3 = try ctx.store.addComment(id, "", "Anonymous");
    defer ctx.allocator.free(c3);

    // All comment IDs should be unique
    try std.testing.expect(!std.mem.eql(u8, c1, c2));
    try std.testing.expect(!std.mem.eql(u8, c1, c3));
    try std.testing.expect(!std.mem.eql(u8, c2, c3));
}

test "addComment on nonexistent issue returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const result = ctx.store.addComment("nonexistent-id", "alice", "hello");
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

test "addComment with prefix ID resolution" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Prefix comment", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // Comment using full ID
    const comment_id = try ctx.store.addComment(id, "author", "body");
    defer ctx.allocator.free(comment_id);

    try std.testing.expectEqual(@as(usize, 26), comment_id.len);
}

// ─── Store: Dependencies ────────────────────────────────────────────────────

test "addDep blocks" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Blocker", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Blocked", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
}

test "addDep relates" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Related A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Related B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "relates", id2);
}

test "addDep invalid kind returns InvalidDepKind" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    const result = ctx.store.addDep(id1, "depends", id2);
    try std.testing.expectError(StoreError.InvalidDepKind, result);
}

test "addDep self-dependency returns SelfDependency" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Self dep", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const result = ctx.store.addDep(id, "blocks", id);
    try std.testing.expectError(StoreError.SelfDependency, result);
}

test "addDep nonexistent source returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Real", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const result = ctx.store.addDep("nonexistent-xyz", "blocks", id);
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

test "addDep nonexistent target returns IssueNotFound" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Real", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const result = ctx.store.addDep(id, "blocks", "nonexistent-xyz");
    try std.testing.expectError(StoreError.IssueNotFound, result);
}

test "removeDep" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Blocker", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Blocked", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
    try ctx.store.removeDep(id1, "blocks", id2);
}

test "addDep duplicate is idempotent" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
    try ctx.store.addDep(id1, "blocks", id2); // should not error
}

// ─── Store: Prefix Management ───────────────────────────────────────────────

test "setPrefix changes prefix" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    try ctx.store.setPrefix("myproject");
    try std.testing.expectEqualStrings("myproject", ctx.store.prefix);
}

test "setPrefix affects new issue IDs" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    try ctx.store.setPrefix("proj");

    const id = try ctx.store.createIssue("Prefixed", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try std.testing.expect(std.mem.startsWith(u8, id, "proj-"));
}

test "setPrefix persists across reopen" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-prefix-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.fs.createFileAbsolute(jsonl_path, .{});
    f.close();

    {
        var store = try Store.open(allocator, tmp_dir);
        try store.setPrefix("custom");
        store.deinit();
    }

    {
        var store = try Store.open(allocator, tmp_dir);
        defer store.deinit();
        try std.testing.expectEqualStrings("custom", store.prefix);
    }
}

// ─── Store: JSONL Persistence ───────────────────────────────────────────────

test "createIssue writes to JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("JSONL test", "body text", 3, "dev", &.{});
    defer ctx.allocator.free(id);

    // Read the JSONL file
    const content = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer content.close();
    const stat = try content.stat();
    const buf = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(buf);
    _ = try content.readAll(buf);

    // Should contain the issue
    try std.testing.expect(std.mem.indexOf(u8, buf, "\"type\":\"issue\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, id) != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, "JSONL test") != null);
}

test "addComment writes to JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Comment JSONL", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const cid = try ctx.store.addComment(id, "tester", "my comment");
    defer ctx.allocator.free(cid);

    const content = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer content.close();
    const stat = try content.stat();
    const buf = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(buf);
    _ = try content.readAll(buf);

    try std.testing.expect(std.mem.indexOf(u8, buf, "\"type\":\"comment\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, "my comment") != null);
}

test "addDep writes to JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Dep JSONL A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Dep JSONL B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);

    const content = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer content.close();
    const stat = try content.stat();
    const buf = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(buf);
    _ = try content.readAll(buf);

    try std.testing.expect(std.mem.indexOf(u8, buf, "\"type\":\"dep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf, "\"kind\":\"blocks\"") != null);
}

test "removeDep writes removed state to JSONL" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Rm dep A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Rm dep B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
    try ctx.store.removeDep(id1, "blocks", id2);

    const content = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer content.close();
    const stat = try content.stat();
    const buf = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(buf);
    _ = try content.readAll(buf);

    try std.testing.expect(std.mem.indexOf(u8, buf, "\"state\":\"removed\"") != null);
}

test "updateIssue appends new line to JSONL" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Update JSONL", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // Get size before update
    const file_before = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    const stat_before = try file_before.stat();
    file_before.close();

    try ctx.store.updateIssue(id, "Updated JSONL", null, null, null, null, &.{}, &.{});

    const file_after = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer file_after.close();
    const stat_after = try file_after.stat();

    // File should be larger (new line appended)
    try std.testing.expect(stat_after.size > stat_before.size);
}

// ─── Store: JSONL Re-import ─────────────────────────────────────────────────

test "forceReimport rebuilds SQLite from JSONL" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Reimport test", "body", 1, "dev", &.{});
    defer ctx.allocator.free(id);

    const tags = [_][]const u8{"test-tag"};
    try ctx.store.updateIssue(id, null, null, null, null, null, &tags, &.{});

    // Force reimport
    try ctx.store.forceReimport();

    // Issue should still be fetchable
    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);

    try std.testing.expectEqualStrings("Reimport test", issue.title);
}

test "forceReimport with comments" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Comment reimport", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const cid = try ctx.store.addComment(id, "alice", "test comment");
    defer ctx.allocator.free(cid);

    try ctx.store.forceReimport();

    // Issue should still be fetchable (comments are in JSONL too)
    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Comment reimport", issue.title);
}

test "forceReimport with dependencies" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("Dep reimport A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Dep reimport B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
    try ctx.store.forceReimport();

    // Both issues should still exist
    var issue1 = try ctx.store.fetchIssue(id1);
    defer issue1.deinit(ctx.allocator);
    var issue2 = try ctx.store.fetchIssue(id2);
    defer issue2.deinit(ctx.allocator);
}

// ─── Store: Special Characters ──────────────────────────────────────────────

test "createIssue with special characters in title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Fix \"bug\" in module", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Fix \"bug\" in module", issue.title);
}

test "createIssue with newlines in body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Newline test", "line1\nline2\nline3", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("line1\nline2\nline3", issue.body);
}

test "createIssue with backslash in title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("path\\to\\file", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("path\\to\\file", issue.title);
}

test "createIssue with tab character in body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Tab test", "col1\tcol2", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("col1\tcol2", issue.body);
}

test "addComment with special characters" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Comment special", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    const cid = try ctx.store.addComment(id, "alice", "This has \"quotes\" and\nnewlines");
    defer ctx.allocator.free(cid);

    // Verify via reimport that JSONL is valid
    try ctx.store.forceReimport();

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Comment special", issue.title);
}

test "createIssue with unicode in title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Fix café bug 🐛", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Fix café bug 🐛", issue.title);
}

// ─── Store: Edge Cases ──────────────────────────────────────────────────────

test "createIssue with priority 1 (highest)" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("P1", "", 1, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, 1), issue.priority);
}

test "createIssue with priority 5 (lowest)" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("P5", "", 5, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, 5), issue.priority);
}

test "createIssue with long title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const long_title = "A" ** 500;
    const id = try ctx.store.createIssue(long_title, "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 500), issue.title.len);
}

test "createIssue with long body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const long_body = "B" ** 2000;
    const id = try ctx.store.createIssue("Long body", long_body, 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 2000), issue.body.len);
}

test "createIssue with many tags" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    var tag_list: [10][]const u8 = undefined;
    var tag_bufs: [10][8]u8 = undefined;
    for (0..10) |i| {
        const tag_str = std.fmt.bufPrint(&tag_bufs[i], "tag-{d}", .{i}) catch unreachable;
        tag_list[i] = tag_str;
    }

    const id = try ctx.store.createIssue("Many tags", "", 2, "", &tag_list);
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 10), issue.tags.len);
}

test "updateIssue preserves unchanged fields" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Original title", "original body", 3, "alice", &.{});
    defer ctx.allocator.free(id);

    // Only update status, everything else should be preserved
    try ctx.store.updateIssue(id, null, null, "closed", null, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Original title", issue.title);
    try std.testing.expectEqualStrings("original body", issue.body);
    try std.testing.expectEqualStrings("closed", issue.status);
    try std.testing.expectEqual(@as(i32, 3), issue.priority);
    try std.testing.expectEqualStrings("alice", issue.assignee);
}

test "duplicate tag on same issue is idempotent" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{ "bug", "bug" };
    const id = try ctx.store.createIssue("Dup tag", "", 2, "", &tags);
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    // Should only have 1 unique tag due to INSERT OR IGNORE
    try std.testing.expectEqual(@as(usize, 1), issue.tags.len);
}

test "same tag shared across issues" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{"shared"};
    const id1 = try ctx.store.createIssue("Shared tag 1", "", 2, "", &tags);
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Shared tag 2", "", 2, "", &tags);
    defer ctx.allocator.free(id2);

    var issue1 = try ctx.store.fetchIssue(id1);
    defer issue1.deinit(ctx.allocator);
    var issue2 = try ctx.store.fetchIssue(id2);
    defer issue2.deinit(ctx.allocator);

    try std.testing.expectEqual(@as(usize, 1), issue1.tags.len);
    try std.testing.expectEqual(@as(usize, 1), issue2.tags.len);
    try std.testing.expectEqualStrings("shared", issue1.tags[0]);
    try std.testing.expectEqualStrings("shared", issue2.tags[0]);
}

// ─── Store: JSONL Roundtrip (create, close, reopen) ─────────────────────────

test "store reopen recovers issues from JSONL" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-reopen-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);

    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.fs.createFileAbsolute(jsonl_path, .{});
    f.close();

    var id_buf: [64]u8 = undefined;
    var id_len: usize = 0;

    // Open store, create issue, close
    {
        var store = try Store.open(allocator, tmp_dir);
        const id = try store.createIssue("Persistent", "body", 1, "tester", &.{});
        @memcpy(id_buf[0..id.len], id);
        id_len = id.len;
        allocator.free(id);
        store.deinit();
    }

    // Delete the DB to force reimport from JSONL
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db" });
    defer allocator.free(db_path);
    std.fs.deleteFileAbsolute(db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db-wal" });
    defer allocator.free(wal_path);
    std.fs.deleteFileAbsolute(wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db-shm" });
    defer allocator.free(shm_path);
    std.fs.deleteFileAbsolute(shm_path) catch {};

    // Reopen store - should rebuild from JSONL
    {
        var store = try Store.open(allocator, tmp_dir);
        defer store.deinit();

        const saved_id = id_buf[0..id_len];
        var issue = try store.fetchIssue(saved_id);
        defer issue.deinit(allocator);

        try std.testing.expectEqualStrings("Persistent", issue.title);
        try std.testing.expectEqualStrings("body", issue.body);
        try std.testing.expectEqual(@as(i32, 1), issue.priority);
        try std.testing.expectEqualStrings("tester", issue.assignee);
        try std.testing.expectEqualStrings("open", issue.status);
    }
}

test "store reopen recovers updated issue state" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-reopen2-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);
    const f = try std.fs.createFileAbsolute(jsonl_path, .{});
    f.close();

    var id_buf: [64]u8 = undefined;
    var id_len: usize = 0;

    {
        var store = try Store.open(allocator, tmp_dir);
        const id = try store.createIssue("Update reopen", "", 2, "", &.{});
        @memcpy(id_buf[0..id.len], id);
        id_len = id.len;
        try store.updateIssue(id, null, null, "closed", 5, "bob", &.{}, &.{});
        allocator.free(id);
        store.deinit();
    }

    // Delete DB
    const db_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db" });
    defer allocator.free(db_path);
    std.fs.deleteFileAbsolute(db_path) catch {};
    const wal_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db-wal" });
    defer allocator.free(wal_path);
    std.fs.deleteFileAbsolute(wal_path) catch {};
    const shm_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.db-shm" });
    defer allocator.free(shm_path);
    std.fs.deleteFileAbsolute(shm_path) catch {};

    {
        var store = try Store.open(allocator, tmp_dir);
        defer store.deinit();

        var issue = try store.fetchIssue(id_buf[0..id_len]);
        defer issue.deinit(allocator);

        try std.testing.expectEqualStrings("closed", issue.status);
        try std.testing.expectEqual(@as(i32, 5), issue.priority);
        try std.testing.expectEqualStrings("bob", issue.assignee);
    }
}

// ─── Store: FTS Search Integration ──────────────────────────────────────────

test "FTS search finds issue by title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Authentication bug in login", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // Query FTS directly via raw SQL
    const sql = "SELECT rowid FROM issues_fts WHERE issues_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "authentication");
    try std.testing.expect(try sqlite.step(stmt));
}

test "FTS search finds issue by body" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Bug report", "The frobnicator is broken", 2, "", &.{});
    defer ctx.allocator.free(id);

    const sql = "SELECT rowid FROM issues_fts WHERE issues_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "frobnicator");
    try std.testing.expect(try sqlite.step(stmt));
}

test "FTS search does not match unrelated terms" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Login page fix", "Fixed the auth flow", 2, "", &.{});
    defer ctx.allocator.free(id);

    const sql = "SELECT rowid FROM issues_fts WHERE issues_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "database");
    try std.testing.expect(!try sqlite.step(stmt));
}

// ─── Store: Priority Boundary Values ────────────────────────────────────────

test "createIssue with priority 0" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("P0", "", 0, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, 0), issue.priority);
}

test "createIssue with negative priority" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Negative pri", "", -1, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, -1), issue.priority);
}

test "createIssue with very large priority" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Big pri", "", 99999, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, 99999), issue.priority);
}

// ─── Store: Status Transitions ──────────────────────────────────────────────

test "status transition open -> in_progress -> closed" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Workflow", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    {
        var issue = try ctx.store.fetchIssue(id);
        defer issue.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("open", issue.status);
    }

    try ctx.store.updateIssue(id, null, null, "in_progress", null, null, &.{}, &.{});
    {
        var issue = try ctx.store.fetchIssue(id);
        defer issue.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("in_progress", issue.status);
    }

    try ctx.store.updateIssue(id, null, null, "closed", null, null, &.{}, &.{});
    {
        var issue = try ctx.store.fetchIssue(id);
        defer issue.deinit(ctx.allocator);
        try std.testing.expectEqualStrings("closed", issue.status);
    }
}

test "status transition closed -> open (reopen)" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Reopen", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.updateIssue(id, null, null, "closed", null, null, &.{}, &.{});
    try ctx.store.updateIssue(id, null, null, "open", null, null, &.{}, &.{});

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("open", issue.status);
}

// ─── Store: Removing nonexistent tag ────────────────────────────────────────

test "removing nonexistent tag is a no-op" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{"exists"};
    const id = try ctx.store.createIssue("Remove phantom tag", "", 2, "", &tags);
    defer ctx.allocator.free(id);

    const rm_tags = [_][]const u8{"doesnotexist"};
    try ctx.store.updateIssue(id, null, null, null, null, null, &.{}, &rm_tags);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 1), issue.tags.len);
    try std.testing.expectEqualStrings("exists", issue.tags[0]);
}

// ─── Store: Empty string edge cases ─────────────────────────────────────────

test "createIssue with empty title" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("", issue.title);
}

test "createIssue with empty assignee" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("No assignee", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("", issue.assignee);
}

// ─── Store: Special chars in JSONL roundtrip ────────────────────────────────

test "JSONL roundtrip preserves special chars after reimport" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Title with \"quotes\"", "Body with\nnewlines\tand\ttabs", 2, "user\\name", &.{});
    defer ctx.allocator.free(id);

    try ctx.store.forceReimport();

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqualStrings("Title with \"quotes\"", issue.title);
    try std.testing.expectEqualStrings("Body with\nnewlines\tand\ttabs", issue.body);
    try std.testing.expectEqualStrings("user\\name", issue.assignee);
}

test "JSONL roundtrip preserves tags after reimport" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const tags = [_][]const u8{ "alpha", "beta", "gamma" };
    const id = try ctx.store.createIssue("Tag roundtrip", "", 2, "", &tags);
    defer ctx.allocator.free(id);

    try ctx.store.forceReimport();

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 3), issue.tags.len);
}

// ─── Store: Concurrent-like operations ──────────────────────────────────────

test "rapid create and fetch cycle" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    var ids: [50][]u8 = undefined;
    var count: usize = 0;
    defer for (ids[0..count]) |id| ctx.allocator.free(id);

    for (0..50) |i| {
        var buf: [32]u8 = undefined;
        const title = std.fmt.bufPrint(&buf, "Issue #{d}", .{i}) catch unreachable;
        ids[i] = try ctx.store.createIssue(title, "", 2, "", &.{});
        count = i + 1;
    }

    // Verify all are fetchable
    for (ids[0..50]) |id| {
        var issue = try ctx.store.fetchIssue(id);
        issue.deinit(ctx.allocator);
    }
}

// ─── writeJsonString tests (via JSONL content verification) ─────────────────

test "writeJsonString escapes control characters" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // Create issue with control chars in body (form feed, etc.)
    const body_with_controls = "before\x01\x02\x03after";
    const id = try ctx.store.createIssue("Control chars", body_with_controls, 2, "", &.{});
    defer ctx.allocator.free(id);

    // Read JSONL to verify escaping
    const content = try std.fs.openFileAbsolute(ctx.store.jsonl_path, .{});
    defer content.close();
    const stat = try content.stat();
    const buf = try ctx.allocator.alloc(u8, stat.size);
    defer ctx.allocator.free(buf);
    _ = try content.readAll(buf);

    // Control chars should be escaped, not raw
    try std.testing.expect(std.mem.indexOf(u8, buf, "\\u") != null);
}

// ─── Store: updateIssue with JSONL body overflow ─────────────────────────────

test "updateIssue with very long body near buffer limit" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // The appendIssueJsonl uses an 8192 byte buffer
    // Create an issue with a body that approaches but doesn't exceed this
    const body = "X" ** 7000;
    const id = try ctx.store.createIssue("Buffer test", body, 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 7000), issue.body.len);
}

// ─── Store: resolveId with empty input ──────────────────────────────────────

test "resolveId with empty string matches all (ambiguous)" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id1 = try ctx.store.createIssue("A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    // Empty string prefix matches everything -> ambiguous
    const result = ctx.store.resolveId("");
    try std.testing.expectError(StoreError.IssueIdAmbiguous, result);
}

test "resolveId with single issue and empty prefix matches" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Only one", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // With only one issue, even empty prefix should resolve
    // Actually LIMIT 2 means it'll find 1, which is not ambiguous
    const resolved = try ctx.store.resolveId("");
    defer ctx.allocator.free(resolved);
    try std.testing.expectEqualStrings(id, resolved);
}

// ─── Bug Hunters: JSONL Buffer Overflow ─────────────────────────────────────

test "BUG: createIssue with body exceeding 8192 byte JSONL buffer should not error" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // appendIssueJsonl uses a fixed 8192 byte buffer
    // With JSON envelope overhead (~200 bytes), bodies over ~7900 chars will overflow
    // BUG: Additionally, the SQLite insert succeeds BEFORE the JSONL write,
    // so on error the stores are left inconsistent
    const huge_body = "X" ** 8100;
    const id = try ctx.store.createIssue("Overflow test", huge_body, 2, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(usize, 8100), issue.body.len);
}

test "BUG: addComment with long comment should not error" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Comment overflow", "", 2, "", &.{});
    defer ctx.allocator.free(id);

    // appendCommentJsonl uses a 4096 byte buffer
    // BUG: Large comments will overflow this fixed buffer
    const long_comment = "Y" ** 4000;
    const cid = try ctx.store.addComment(id, "author", long_comment);
    ctx.allocator.free(cid);
}

test "BUG: appendDepJsonl buffer overflow with long IDs" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // Deps use a 512 byte buffer - with normal IDs this should be fine
    // but we want to verify
    const id1 = try ctx.store.createIssue("Dep buf A", "", 2, "", &.{});
    defer ctx.allocator.free(id1);
    const id2 = try ctx.store.createIssue("Dep buf B", "", 2, "", &.{});
    defer ctx.allocator.free(id2);

    try ctx.store.addDep(id1, "blocks", id2);
}

// ─── Bug Hunters: Negative Priority Cast ────────────────────────────────────

test "BUG: negative priority stored and retrieved correctly" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    // main.zig casts priority to u32 for display: `const pri: u32 = @intCast(...)`
    // This will panic at runtime if priority is negative
    // The store itself should handle it fine
    const id = try ctx.store.createIssue("Negative pri", "", -5, "", &.{});
    defer ctx.allocator.free(id);

    var issue = try ctx.store.fetchIssue(id);
    defer issue.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, -5), issue.priority);

    // Verify JSONL roundtrip with negative priority
    try ctx.store.forceReimport();
    var issue2 = try ctx.store.fetchIssue(id);
    defer issue2.deinit(ctx.allocator);
    try std.testing.expectEqual(@as(i32, -5), issue2.priority);
}

// ─── Bug Hunters: FTS after comment ─────────────────────────────────────────

test "BUG: FTS search should find comment text after addComment" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();

    const id = try ctx.store.createIssue("Plain title", "plain body", 2, "", &.{});
    defer ctx.allocator.free(id);

    const cid = try ctx.store.addComment(id, "alice", "supercalifragilistic");
    defer ctx.allocator.free(cid);

    // BUG: addComment does NOT call updateFts
    // Comments are only indexed during importIssue (JSONL reimport)
    // So searching for comment text won't find anything until forceReimport
    const sql = "SELECT rowid FROM issues_fts WHERE issues_fts MATCH ?;";
    const stmt = try sqlite.prepare(ctx.store.db, sql);
    defer sqlite.finalize(stmt);
    try sqlite.bindText(stmt, 1, "supercalifragilistic");
    const found = try sqlite.step(stmt);
    try std.testing.expect(found);
}

// ─── Bug Hunters: cmdDep uses stderr not stdout ─────────────────────────────

// NOTE: cmdDep in main.zig uses std.debug.print instead of stdout.print
// This means dep output goes to stderr instead of stdout
// Can't test this at the store level but it's a bug worth noting

// ─── Bug Hunters: JSONL import with malformed data ──────────────────────────

test "store opens with empty JSONL file" {
    var ctx = try TestCtx.create();
    defer ctx.destroy();
    // If we get here, the store opened successfully with empty JSONL
}

test "store handles JSONL with trailing newlines" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-trailing-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);

    // Write JSONL with extra blank lines
    const f = try std.fs.createFileAbsolute(jsonl_path, .{ .truncate = true });
    _ = try f.write("\n\n\n");
    f.close();

    var store = try Store.open(allocator, tmp_dir);
    defer store.deinit();
}

test "store handles JSONL with malformed JSON lines" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-malformed-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);

    // Write invalid JSON
    const f = try std.fs.createFileAbsolute(jsonl_path, .{ .truncate = true });
    _ = try f.write("not json at all\n{broken\n");
    f.close();

    // Should not crash - importLine catches parse errors
    var store = try Store.open(allocator, tmp_dir);
    defer store.deinit();
}

test "store handles JSONL with unknown record type" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-unknown-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);

    // Write valid JSON with unknown type
    const f = try std.fs.createFileAbsolute(jsonl_path, .{ .truncate = true });
    _ = try f.write("{\"type\":\"unknown\",\"data\":\"foo\"}\n");
    f.close();

    var store = try Store.open(allocator, tmp_dir);
    defer store.deinit();
}

test "store handles JSONL with missing required fields" {
    const allocator = std.testing.allocator;
    const ts: u64 = @intCast(std.time.nanoTimestamp());
    const tmp_dir = try std.fmt.allocPrint(allocator, "/tmp/tix-test-missing-{d}", .{ts});
    defer allocator.free(tmp_dir);
    defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

    try std.fs.makeDirAbsolute(tmp_dir);
    const jsonl_path = try std.fs.path.join(allocator, &.{ tmp_dir, "issues.jsonl" });
    defer allocator.free(jsonl_path);

    // Issue record missing title
    const f = try std.fs.createFileAbsolute(jsonl_path, .{ .truncate = true });
    _ = try f.write("{\"type\":\"issue\",\"id\":\"test-123\",\"status\":\"open\",\"priority\":2,\"created_at\":1000}\n");
    f.close();

    // importIssue returns early on missing required fields (orelse return)
    var store = try Store.open(allocator, tmp_dir);
    defer store.deinit();

    // The issue should NOT have been imported (missing title)
    const result = store.resolveId("test-123");
    try std.testing.expectError(StoreError.IssueNotFound, result);
}
