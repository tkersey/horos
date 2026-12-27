# TigerStyle for Horos

This contract applies to all tracked Zig code, including tests,
examples and build tools. It adapts [TigerBeetle's TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md)
and the [skills-zig implementation](https://github.com/tkersey/skills-zig/blob/60e112f78c5de71958a288cbe4f723ca73116153/docs/engineering/TIGER_STYLE.md).
The priorities are safety, performance and developer experience, in that order.

## Design and ownership

Establish the valid inputs, rejected inputs, owner, permitted transitions and
failure behavior before choosing a representation. Make trusted states require
checked admission, and preserve their invariants through every public operation.
Keep source authoring, compilation, portable data admission and external effects
at their existing boundaries. Horos has no production evaluator.

Pass allocators and I/O capabilities explicitly. Returned owners must remain
valid after their source storage is released. Keep borrows within their actual
storage lifetime; a growable collection's element pointer is not stable storage.
Use checked arithmetic and preserve ownership on allocation failure and partial
construction. Expected malformed input, exhausted resources and I/O failures are
returned errors. Pair `std.debug.assert` invariants across internal boundaries
(such as BPI3/PST3/BMO1 encode and decode, admission, lowering, and coalescing);
Horos qualifies in `-Doptimize=safe`, where `std.debug.assert` is live, while
untrusted inputs and operating errors always return errors instead of asserting.

Use explicitly sized integers for portable IDs, protocol fields and serialized
counts. `usize` remains appropriate for in-memory indexes and allocator APIs.
Preserve canonical bytes and the supported input domain when changing an
internal representation. Do not acquire a global capability
(`std.heap.page_allocator`, `std.heap.smp_allocator`, or
`std.Io.Threaded.global_single_threaded`) in non-test code; the auditor enforces
this mechanically with `--forbid-global-capabilities`.

## Work and allocation

Give native traversals an explicit progress argument over the admitted source
and bound temporary storage by that source or an existing caller-selected
budget. Prefer checked worklists to native call-stack recursion on input graphs.
Recursive authored programs, recursive schemas and mutually retaining handler
declarations remain supported; these are program data, not permission for an
unbounded native traversal.

Allocation after initialization is supported. Its owner, lifetime, growth and
failure behavior must be explicit. Do not add a universal input-size or allocation
cap to satisfy this policy. Preserve existing checked representation limits,
caller budgets and allocator failures. Name units and qualifiers last in
big-endian order (`*_max`, `*_ms`, `*_bytes`, such as `output_bytes_max`,
`revision_bytes_max`, and `timeout_ms_review`), and check dependent limits
together.

An intentional native event loop needs the auditor's same-line
`// tiger: event-loop` directive, a concise inline *why* comment identifying its
external control and per-iteration work, and the same rationale in the commit
message. This is a machine directive, not a general exemption from bounds or
error handling.

## Structure and performance

Use descriptive `camelCase` for functions (matching the Zig standard library),
`snake_case` for files, variables, and constants, and big-endian qualifiers last
(`*_max`, `*_ms`, `*_bytes`). Keep scopes small and keep one owner for each state
transition. Keep functions and test blocks within 70 physical lines and ordinary
Zig lines within 100 columns. Zig multiline-string data is exempt from the column
limit. Factor according to the domain's responsibilities; preserve compile-time
contracts and independent test observations when restructuring.

Generic type factories are compile-time construction. Each nested method is
checked independently; its declaration is excluded from the enclosing factory's
line count. Explicitly `inline` type-driven expansion must terminate during
compilation and introduces no recursive native call frames. Runtime traversal
of recursive values uses caller-owned scratch storage and propagates allocation
errors. Generic record traversal supports finite values of recursively defined
types through allocator-taking operations; finite type expansion retains its
allocation-free operations.

Avoid redundant *what* comments that merely restate syntax. Write concise *why*
comments (complete sentences) on non-obvious invariants, compiler, admission, or
capture laws, wire-format constraints, and `tiger: event-loop` bounds. Record
behavioral change rationale in commit messages so it remains durable in
`git blame`, rather than relying only on ephemeral pull request descriptions.
Mandatory legal notices and required machine directives remain allowed.

For a new data path, state the expected CPU work and memory growth and preserve
the independent evidence needed to assess them. Measure before adding caches;
identify their key, invalidation and retained storage. Build inputs must remain
tracked so a cached build observes changed source. Prefer the existing native
Zig tools and shared checks over additional tooling dependencies.

## Mechanical gate

`tools/tiger_style.zig` is a native Zig runner that acquires and verifies the
pinned `skills-zig` auditor at commit
`60e112f78c5de71958a288cbe4f723ca73116153`, runs the auditor's own `zig test`
suite, and executes `audit-commit` with `--forbid-global-capabilities`.
The auditor is a development dependency; it adds no dependency to the Horos
library, compiler, exported package or data-only consumer.

Run from a clean committed checkout with Zig 0.17.1 and Git available:

```sh
zig run tools/tiger_style.zig -- audit --head HEAD
zig test tools/tiger_style.zig
```

Pass `--offline` to require a verified cached checkout or
`TIGER_STYLE_AUDITOR_DIR` without network access.

CI audits every tracked Zig file via `audit-commit --head "$HEAD_REF"`, which
reads raw Git blobs directly from the clean commit rather than mutable worktree
files. Dirty index or worktree edits, tracked Zig symlinks or other nonregular
source, and binary-classified Zig files fail closed. Whole-file checks reject:

- lines over 100 columns (excluding `\\` multiline string data), tabs, and
  trailing whitespace;
- unresolved `TODO`, `FIXME`, or `HACK` comments;
- discarded errors (`catch {}`, `catch |_| {}`, `catch |err| { _ = err; }`,
  `catch unreachable`, and multiline equivalents), parsed via the Zig AST;
- unmarked `while (true)` loops (including multiline spellings), parsed via the
  Zig AST;
- direct native runtime recursion, including calls through `self` or through a
  typed first parameter matching `@This()` or the enclosing container, parsed
  via the Zig AST (compile-time type factories returning `type` and explicitly
  `inline` type-driven expansions are handled appropriately, with nested runtime
  methods checked independently);
- functions or test blocks longer than 70 physical lines (excluding nested
  function declarations);
- non-test uses of `std.heap.page_allocator`, `std.heap.smp_allocator`, or
  `std.Io.Threaded.global_single_threaded` via `--forbid-global-capabilities`.

Zig's parser establishes AST boundaries and rejects invalid syntax.

Mechanical checks cannot establish the absence of indirect or mutual recursion,
lifetime errors, invalid operating-error handling, or semantic regressions.
Passing them establishes only this subset. Review still applies the complete
contract. The separate `skills-zig` `audit-repository` check is not a Horos
check.

The auditor bounds diff bytes, file bytes, file count, source lines and
diagnostics. Hitting a bound is a failed check, never a successful truncated
audit. Its pin (`auditor_revision` in `tools/tiger_style.zig`) is updated
deliberately with the checker tests and runner integration checked again.
Run `zig test tools/tiger_style.zig` after changing the runner or its pin; it
verifies option parsing, Git environment sanitization, fail-closed offline cache
behavior, and verified pinned checkout export from a local mirror. CI retains no
generated fixtures.

## Verification and review

Keep [.github/CI.md](../.github/CI.md) and the existing qualification roots
authoritative. The source preflight includes the TigerStyle gate. Installation,
native contracts, source-oracle and WASM observations retain their obligations.
The new gate does not replace them.

Commit messages and review descriptions explain the affected invariant and
owner, required-valid behavior, invalid cases, resource growth, failure cleanup
and compatibility impact. Use focused positive, negative and boundary
observations, including allocation failure sweeps where ownership changes. Reuse
the current native test surfaces; do not accumulate large fixtures or repeat
expensive preparation solely to enlarge a test count. Every required check must
finish successfully against the delivered state before the change is called
verified.
