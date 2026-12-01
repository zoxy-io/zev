# zev style — adopted from TigerStyle

zev adopts [TigerBeetle's TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md)
through zoxy's adaptation of it (zoxy's `docs/TIGER_STYLE.md`). TigerStyle is
the source of truth; this file records **the rules zev enforces** and the
**library-specific deltas** from zoxy's version. Rules the two projects share
keep zoxy's wording, so the two files stay diffable. When in doubt, read the
original.

> Another word for style is design. Design goals, in priority order:
> **safety, performance, developer experience.** All three matter; simplicity
> serves all three and is "not the first attempt but the hardest revision."

---

## Non-negotiables (CI-enforceable)

- **zev allocates nothing it is not given, and nothing after `init`.** Memory
  comes from the caller in one of two forms: storage the caller embeds in its
  own slots (op cells, timers, owner headers), or an allocator passed to
  `init` and used only there. No public function reachable after `init` takes
  an allocator. The kernel's ring and buffer-ring mappings are created at
  `init`, sized from counts the caller states. Hot-path tests run under a
  failing allocator to prove it.
- **Every budget is closed-form and exported.** In-flight ops per owner type,
  completion-queue entries, buffer counts: each is a comptime function of the
  consumer's types and counts, so the consumer proves its own ring budget with
  a `comptime assert` instead of trusting one. CQ overflow is unreachable by
  construction, and the loop asserts the bound on every submit.
- **Put a limit on everything.** Every loop and every queue has a fixed upper
  bound. The per-tick bounds — completions reaped, next-tick deliveries run,
  timers expired — are named constants, obeyed by every backend because the
  generic layer enforces them. An event loop that cannot terminate must
  *assert* that it cannot.
- **No unbounded `while (true)`** (`zig build lint`). A loop with no syntactic
  bound must state one where a reviewer can see it — an asserted counter at the
  top of the body:

  ```zig
  while (true) : (passes += 1) {
      assert(passes <= completions_per_tick_max);
  ```

  A loop whose bound is structural rather than counted says so at the site with
  `lint:unbounded-ok — <why>`, on the header line or the comment directly above
  it. Both forms turn "this always eventually terminates" from an assumption
  into a claim someone can check.
- **A retry loop retries transient errors only.** Classify before you retry:
  a *terminal* error (a full ring the budget says cannot be full, a closed fd,
  a refused setup flag) must propagate on the first occurrence, because
  retrying it changes nothing but burns the CPU the consumer needs to recover.
  Never `catch continue` over a whole error set — name the retryable members
  (`EINTR` on `io_uring_enter` is the canonical one). zoxy's #222 is the cost
  of getting this wrong: a retry sized for a once-in-2^32 event met a
  persistent condition and spun at 100% CPU forever.
- **No recursion.** All bounded executions stay bounded; no unbounded stack.
- **Assertion density ≥ 2 per function** on average. Assert all arguments,
  return values, pre/postconditions, and invariants — positive space (what you
  expect) **and** negative space (what you don't). Split `assert(a and b)` into
  `assert(a); assert(b);`. Use `if (a) assert(b);` for implications. Assert
  relationships between comptime constants. **Every public entry point asserts
  the caller's side of the contract** — the op cell is not armed, the owner is
  not drained, the buffer is non-empty — because that is the cheapest place to
  catch misuse of a library.
- **All errors handled.** No `catch unreachable` on a reachable error; no
  swallowed errors. (92% of catastrophic failures come from mishandled non-fatal
  errors — OSDI'14.) **Public error sets are narrow and written out**: no
  `anyerror` and no inferred `!T` in a public signature. The raw errno travels
  beside the error, so mapping it never loses the cause.
- **Explicitly-sized integers** (`u32`, `u63`, …). Avoid `usize` except for real
  machine-word/index quantities.
- **Functions ≤ 70 lines of code.** Hard limit, lint-enforced. Comment and blank
  lines do not count: dense explanation is how this code buys correctness, and
  a limit measured in physical lines would tax exactly that.
- **4-space indentation.** `zig fmt` clean; trailing comma on wrapped signatures.
- **Braces on every `if`** unless it fits on one line (defense against
  `goto fail;`-class bugs).

## Control flow

- Simple, explicit control flow only. Centralize it: **push `if`s up and `for`s
  down** — branch in the parent, keep leaf functions straight-line and pure.
- Split compound conditions into nested `if/else`; split `else if` chains into
  `else { if { } }` trees. Consider whether each `if` needs an `else` (negative
  space).
- State invariants **positively**: `if (index < length) { holds } else { … }`.
  Negations are error-prone.
- **Callbacks run to completion and never nest.** zev never invokes a callback
  from inside the call that armed or cancelled its op, from inside another
  callback, or while completions are being reaped. Deliveries are queued and
  run from the tick. This holds on every backend because the generic layer
  owns it, not because each backend is careful.
- **Exactly one terminal delivery per armed op** — cancelled ops, ops on a
  closing owner and ops that completed late included. A cancel's own
  completion is the library's, never the caller's.
- Prefer simpler return types: `void > bool > u64 > ?u64 > !u64`.
- **No option that sizes memory or a budget has a default.** The caller states
  every count in `Options`; a library default would be a budget nobody wrote
  down.

## Comptime

- **Generics are spelled `comptime T: type` with written-out signatures.** No
  `anytype` in the public API: a signature is documentation the compiler
  checks.
- **Every reflection helper fails with its own `@compileError`**, naming the
  type and field it cannot handle, never with a type error three
  instantiations downstream.
- **Prefer a non-generic core behind a thin typed shim.** Monomorphization is a
  binary-size budget: Bun attributes megabytes of its binary to excess comptime
  in its Zig code. Keep the number of instantiations per consumer type small
  and known.
- **Every type a consumer embeds per slot has a size guard**: op cell, timer,
  owner header. A test asserts its `@sizeOf`; changing that number is a
  deliberate edit with its reason in the commit, because consumers multiply it
  by their slot counts.
- **Backend-only state is `void` on other backends,** chosen at comptime, not
  an optional field paid for everywhere.
- **Write reflection against the pinned Zig.** The reflection builtins and
  `@typeInfo` changed shape in 0.16 and 0.17; verify against the pinned std,
  not against code written for an older Zig (TigerBeetle pins 0.16, and its
  reflection does not compile on 0.17).

## Backends

- **io_uring and the simulator define the API; kqueue conforms to it and has no
  vote.** Every operation, result shape, error set and guarantee exists
  because the production ring needs it or the simulator must model it.
  Nothing enters the contract because of kqueue. What kqueue cannot do is
  emulated or reported as a capability (as with a GSO segment count of 1),
  never designed around. A kqueue conformance failure is a kqueue bug. kqueue
  performance is not a goal.
- **Syscalls live only in backend files.** The generic layer and the simulator
  import no OS interface and name no fd.
- **Kernel claims carry their source.** A comment that relies on kernel
  behaviour says whether it is *documented* (a man page) or *observed* (kernel
  source at a named version). Observed-only behaviour gets a test on the
  minimum kernel, or an assertion that turns a broken assumption into a crash
  instead of corruption.
- **Features above the minimum kernel are probed** (`IORING_REGISTER_PROBE`,
  feature bits), never inferred from the kernel version, because distribution
  kernels backport selectively.
- **The simulator is never kinder than the kernel.** Where documented and
  observed behaviour differ, it does the weaker one. Nothing in the generic
  layer or the simulator reads a wall clock, draws unseeded randomness, or
  depends on addresses or hash order: a seed replays exactly.

## Naming

- **Follow the [Zig reference naming conventions](https://ziglang.org/documentation/master/#Names)**
  — case encodes what a name *is*:
  - `TitleCase` for types and for any function that returns a type
    (`Loop`, `Owner`, `Pool(T)`).
  - `camelCase` for every other function (`submit`, `reapCompletions`).
  - `snake_case` for variables, non-type constants, and struct fields
    (`completions_per_tick_max`, `deadline_ns`).
  - A field-less struct used purely as a namespace is `snake_case`.
  - **File names follow the same type/namespace split:** a file whose
    top-level struct has fields is a type → `TitleCase.zig`; a file that is
    just a namespace of declarations → `snake_case.zig`. Directories are
    `snake_case`.
  - Acronyms and initialisms are ordinary words under these rules, even
    two-letter ones: `IoUring`, `Tcp`, `Io`.
- **No abbreviations** (except primitive indices in tight math). `source`/`target`
  over `src`/`dest` so `source_offset`/`target_offset` align.
- **Units/qualifiers last, most-significant word first:** `deadline_ns_max`,
  `completions_per_tick_max`, `owners_max` — so related names column-align.
- Give allocators meaning: `gpa: Allocator` vs `arena: Allocator` signals whether
  `deinit` is needed.
- **Callbacks are the last parameter.** Helper naming shows call history:
  `recvHead()` + `recvHeadCallback()`.
- File order top-down, important first. Struct order:
  **fields, then types (decls), then methods.** When unsure, sort alphabetically.
- Comments are complete sentences (capital, full stop) — say **why** and **how**,
  not just what. Write descriptive commit messages (they outlive PR text).

## Off-by-one & correctness hygiene (DX)

- Treat `index` (0-based), `count` (1-based), `size` (count × unit) as distinct;
  cast explicitly. Show division intent: `@divExact` / `@divFloor` / `divCeil`.
- Pass args > 16 bytes as `*const` to catch accidental stack copies.
- In-place init via out-pointer (`fn init(target: *T) !void`) for pointer
  stability and no intermediate copies.
- Declare variables at the smallest scope, close to use (avoid place-of-check to
  place-of-use gaps). Don't alias/duplicate state.
- Group `alloc` with its `defer` dealloc, separated by blank lines, to spot leaks.

## Performance

- **Back-of-the-envelope first.** Sketch every hot path against the four
  resources (network, disk, memory, CPU) × two characteristics (bandwidth,
  latency). The big wins are won in *design*, before you can profile.
- For a loop library the slow resources are **syscalls and cache misses on the
  completion path**: one `io_uring_enter` per tick, completions reaped in
  batches, op cells small enough that a slot's cells share cache lines, and no
  indirection beyond the one callback call per delivery.
- **Batch** to amortize syscall and memory costs. Let the CPU sprint in straight
  lines — give it big chunks, don't zig-zag on every event.
- Extract hot loops into standalone functions with primitive args (no `self`) so
  the compiler can keep values in registers and humans can see redundant work.
- **Nothing per tick scales with the number of owners or timers.** Arming,
  delivering, setting and resetting a timer are O(1) or O(log n); no tick walks
  every owner, every timer or every buffer. Pushing a deadline later — the
  common case for an idle timeout — is a store.
- **The clock is read at most once per tick, after the wait.** Everything
  delivered in a batch sees that one reading. A tick the caller drives, and
  `run`'s first, may read it once more before a wait a timer bounds, since
  the caller may have paused (DESIGN.md §5).

### Performance is a gate, not an aspiration

- **Structural costs are exact and checked in.** For every operation and
  every cost scenario, the generic layer counts SQEs, CQEs, `io_uring_enter`
  calls, clock reads and embedded bytes, and `zig build costs` compares them
  exactly against a checked-in table. An increase fails. So does a decrease,
  until the table is updated, so every improvement is recorded. These numbers
  are deterministic, so they gate every commit on every host.
- **Wall-clock performance is compared A/B, never against a remembered
  number.** `zig build bench -- --compare <ref>` builds the baseline and the
  candidate, runs them interleaved on the same Linux host, and fails a
  scenario when its median is worse by more than twice the baseline's
  run-to-run spread and every candidate run is slower than every baseline
  run. Only the baseline's spread sets the bar: a candidate's own jitter
  never raises it. Bands from different hosts or kernels are never
  compared.
- **A regression lands only on purpose.** A slice that trades speed for
  safety says so in its commit message, with the A/B numbers, the host and
  the kernel, and updates the cost table in the same commit.
- **A performance claim needs the same evidence.** "Faster" in a commit
  message means an A/B result on a named host and kernel. A microbenchmark
  result is a hypothesis until a workload-level run agrees.
- **kqueue is not measured.** Its numbers would describe macOS, not
  production.

## Project policy

- **Zero technical debt** — solve it in design, right the first time.
- **Zero dependencies beyond the Zig standard library.** No C, no `@cImport`,
  no packages. zoxy grants one C exception, for libcrypto; zev has no use for
  any.
- **Narrow scope.** zev implements the operations its consumer uses. Adding an
  operation or a backend is a design decision, recorded before code.
- Tooling in Zig (`scripts/*.zig`, not `*.sh`) where practical.
- Assertions are always on (dev **and** release); they downgrade correctness bugs
  into liveness bugs. They are a safety net, not a substitute for understanding —
  build the mental model, encode it as assertions, and let the deterministic
  simulator be the last line of defense.
