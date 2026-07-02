# tix

A lightweight issue tracker for multi-agent orchestration systems. Built in Zig with dual-layer storage (JSONL + SQLite).

## Features

- **Short IDs**: Human-friendly identifiers (`prefix-hash`, e.g., `tix-a3f2b1`)
- **Dual storage**: JSONL (git-friendly source of truth) + SQLite (fast queries, FTS5 search)
- **Dependencies**: Track issue relationships with `blocks` and `relates`
- **Comments**: Threaded discussions on issues with author tracking
- **Tags**: Flexible labeling for categorization
- **Full-text search**: Find issues by content across title, body, and comments

## Installation

Requires Zig 0.16 (0.15.x fails to link libc on macOS 26).

```bash
cd ~/src/hack/tix
zig build -Doptimize=ReleaseFast
# Binary at ./zig-out/bin/tix
```

## Usage

```bash
# Initialize store
tix init                              # Creates .tix in current directory
tix init --prefix myproject           # Custom ID prefix

# Create issues
tix add "Fix authentication bug" -p 1 -a alice -t bug
tix add "Refactor database layer" -b "Details here" -p 2 -t enhancement

# List issues
tix list                              # All issues (ordered by updated_at)
tix list --status open                # Filter by status
tix list --assignee bob               # Filter by assignee
tix list --tag bug                    # Filter by tag
tix list --json                       # JSON output

# Ready issues (unblocked)
tix ready                             # Open issues with no blockers
tix ready --assignee alice            # Unblocked issues for alice

# Update issues
tix status <id> in_progress           # Start work
tix status <id> closed                # Complete
tix edit <id> --priority 1            # Change priority
tix edit <id> --add-tag urgent        # Add tag
tix edit <id> --rm-tag wontfix        # Remove tag
tix assign <id> bob                   # Assign to someone

# Dependencies
tix dep add <id> blocks <target>      # id blocks target
tix dep add <id> relates <target>     # id relates to target
tix dep rm <id> blocks <target>       # Remove dependency

# Comments
tix comment <id> -m "Found the root cause" --author alice
tix show <id>                         # View issue with comments

# Search
tix search "authentication"           # Full-text search
tix search "bug" --json               # JSON output
```

## Storage

Default: `.tix/` in current directory or parent (walks up). Override with `TIX_STORE` env var (supports relative paths).

```
.tix/
├── issues.jsonl      # Append-only source of truth
├── issues.db         # SQLite with FTS5 index
└── .gitignore        # Excludes .db files
```

## Data Model

```
Issue:
  id: string          # prefix-hash format (e.g., "tix-a3f2b1")
  title: string
  body: string
  status: "open" | "in_progress" | "closed"
  priority: integer   # 1 (highest) to 5 (lowest), default 2
  assignee: string
  tags: string[]
  created_at: integer # milliseconds since epoch
  updated_at: integer

Comment:
  id: string          # ULID format
  issue_id: string
  author: string
  body: string
  created_at: integer

Dependency:
  src_id: string      # Source issue
  dst_id: string      # Target issue
  kind: "blocks" | "relates"
  state: "active" | "removed"
```

## JSON Output

All listing commands support `--json` for machine-readable output:

```bash
tix list --json | jq '.[].id'
tix show <id> --json | jq '.comments'
tix ready --json | jq 'length'
```

## CLI Reference

```
tix - minimal issue tracker for humans and agents

Usage: tix <command> [args] [--json]

Commands:
  init [--prefix p]           Create .tix store
  add "title" [-b body] [-p 1-5] [-a assignee] [-t tag]
                              Create issue (alias: new)
  list [--status s] [--assignee a] [--tag t]
                              List issues (alias: ls)
  show <id>                   Show issue details with comments
  edit <id> [--title t] [--body b] [--status s] [--priority p]
       [--assignee a] [--add-tag t] [--rm-tag t]
                              Update issue
  status <id> <open|in_progress|closed>
                              Change status
  assign <id> <assignee>      Assign issue
  comment <id> -m "text" [--author a]
                              Add comment
  dep <add|rm> <id> <blocks|relates> <target>
                              Manage dependencies
  ready [--assignee a]        List unblocked issues
  search <query>              Full-text search

Options:
  --json      Output JSON
  --quiet/-q  Output ID only

Store discovery: TIX_STORE env > walk up for .tix
```

## Project Status

**Status: Working**

Built with Zig 0.16-dev. All core functionality implemented:
- [x] CRUD operations
- [x] Status workflow (open/in_progress/closed)
- [x] Priority management (1-5)
- [x] Assignees
- [x] Dependencies (blocks/relates)
- [x] Tags
- [x] Comments with author tracking
- [x] FTS5 search
- [x] JSON output mode
- [x] Show comments on issue display
- [x] Relative path support in TIX_STORE
- [x] Helpful error messages with hints

## Architecture

```
src/
├── main.zig      # CLI interface (~850 lines)
├── store.zig     # Storage layer, JSONL + SQLite (~780 lines)
├── sqlite.zig    # SQLite C bindings wrapper
├── ids.zig       # ULID generation + short hash
├── tests.zig     # Test suite (99 tests)
└── root.zig      # Library exports
```

## Testing

```bash
zig build test              # run all tests (store library)
./scripts/cli-smoke.sh      # end-to-end CLI smoke test (build first)
./scripts/coverage.sh       # API-level coverage report
```

## Part of sprawl

`tix` is part of [sprawl](https://github.com/fielding/sprawl), a collection of composable tools for multi-agent orchestration.

| Tool | Description |
|------|-------------|
| [box](https://github.com/fielding/box) | Mailbox messaging for agent-to-agent communication |
| [vent](https://github.com/fielding/vent) | Event logging for observability |
| [hold](https://github.com/fielding/hold) | Block until a condition is met |
| [mon](https://github.com/fielding/mon) | TUI monitor for humans |

## License

MIT
