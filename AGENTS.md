# Horos engineering

Read [docs/tiger-style.md](docs/tiger-style.md) before changing Zig code. It owns
the TigerStyle adaptation, its mechanical ratchet
(`zig run tools/tiger_style.zig -- audit --head HEAD` and
`zig test tools/tiger_style.zig`), and the review obligations that the auditor
cannot establish.

Preserve checked authoring, ownership, canonical formats, recursive program
semantics, and the independent qualification described in
[.github/CI.md](.github/CI.md). New policy does not authorize narrowing supported
inputs or weakening verification. Use `camelCase` for functions, `snake_case` for
files, variables, and constants, and big-endian qualifiers last (`*_max`, `*_ms`,
`*_bytes`). Avoid redundant *what* comments; write concise *why* comments for
non-obvious invariants, compiler or capture laws, and `tiger: event-loop` bounds,
and record change rationale in commit messages so it remains durable in
`git blame` rather than living only in ephemeral pull request descriptions.
