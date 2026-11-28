# zev

Zero-allocation, io_uring-first event loop library in Zig 0.17, built for
zoxy (a single-threaded L4/L7 proxy). Performance is a first-class goal,
second only to safety, and it is guarded like correctness: by gates, not
intent. Three backends: io_uring (production, Linux), a deterministic
simulator, and kqueue (macOS development only). Read before writing code:

- [docs/TIGER_STYLE.md](docs/TIGER_STYLE.md) — enforced coding rules: nothing
  allocated after `init`, closed-form budgets, ≤ 70-line functions, assertion
  density ≥ 2, bounded loops, explicitly-sized integers, comptime containment,
  which backends may shape the API, and the performance gates.
- [reports/Zig event loop design for zoxy.md](reports/Zig%20event%20loop%20design%20for%20zoxy.md)
  — the research and design rationale. It is the basis for `docs/DESIGN.md`,
  which is not written yet. Once it exists, DESIGN.md is the settled design
  and bare § references in code and commits point there. The sources behind
  the report are in `research_notes/`.

## Status

The repository has no build or source yet. The gates below are the first
slices to build, before any feature; until a gate exists, nothing can be said
to pass it. The benchmark harness comes first among them: the libxev fork
zoxy runs today is the baseline every zev number is measured against, and it
has to be recorded before zev changes anything.

## Gates — run before every commit

- `zig build ci` — everything in this list except the format check and the
  wall-clock benchmark, in one step.
- `zig build test` — unit tests, including the size guards on embedded types
  and the failing-allocator tests on hot paths.
- `zig build conformance` — the shared contract suite on every backend the
  host can run: io_uring on Linux, kqueue on macOS, the simulator everywhere.
  A kqueue failure is fixed in the kqueue backend, never by changing the
  contract.
- `zig build sim` — seeded simulator runs. A failure prints its seed;
  `zig build sim -- <seed>` replays the exact schedule. It includes a
  same-seed determinism check that compares event traces.
- `zig build costs` — the structural cost table. For each operation and cost
  scenario: SQEs, CQEs, `io_uring_enter` calls, clock reads and embedded
  bytes, compared exactly against the checked-in table. Any change fails
  until the table is updated in the same commit, so a regression is always
  visible in the diff and an improvement is always recorded.
- `zig build lint` — function length (70 code lines), unbounded loops, and the
  rule that OS interfaces are imported only by backend files.
- `zig build -Dtarget=x86_64-linux` and `zig build -Dtarget=aarch64-macos` —
  both platforms' backends compile from either host.
- `zig fmt --check src build.zig build.zig.zon` (plus `scripts` and `bench`
  once they exist) — the format gate. A PostToolUse hook in
  `.claude/settings.json` formats `.zig` and `.zon` files as they are edited.

### The benchmark degradation guard

- `zig build bench -- --compare <ref>` (Linux with io_uring only) builds
  `<ref>` and the working tree with ReleaseSafe, the configuration zoxy ships,
  and runs them interleaved on the same host. It fails when the candidate's
  median on any scenario is worse than the baseline's by more than the
  threshold: twice the spread an A/A run measured on that host, recorded
  beside the results. Results name the host, kernel and CPU; bands from
  different hosts or kernels are never compared.
- **When it is required:** for every slice that touches a hot path — the
  tick, submission and delivery, timers, cancels, the io_uring backend, or
  any type a consumer embeds per slot — and for every commit that is to
  become a zoxy pin. `<ref>` is the slice's parent commit. macOS cannot run
  it, since kqueue performance is not measured, so these slices need the
  Linux bench host before they commit.
- **Initial scenarios**, each chosen because the research found it is where
  loops differ:
  - timer churn at 4,096 and more live timers, mostly reset and rarely fired;
  - echo ping-pong at 1, 100 and 10,000 connections, the range in which
    io_uring goes from losing to winning on batching;
  - a cancel storm at 10,000 connections, the load that wedged zio's
    submission queue;
  - an accept burst;
  - provided-buffer head receives with most connections idle.

  The libxev fork runs the same scenarios as a reference point.
- **A regression lands only on purpose**: the commit says why, carries the
  A/B numbers with host and kernel, and updates the cost table.
- zoxy's own benchmark (zrk against an nginx origin) stays the end-to-end
  check at every pin move. A microbenchmark win is a hypothesis until it
  agrees.

## Policies

- **Toolchain.** Zig 0.17.1, the version zoxy pins. Keep zev's
  `minimum_zig_version` equal to zoxy's, and move the two together.
- **Dependencies.** None beyond Zig's standard library: no C, no `@cImport`,
  no packages.
- **API authority.** io_uring and the simulator define the contract; kqueue
  implements it and has no vote (docs/TIGER_STYLE.md, Backends). Correctness
  and performance claims are made for Linux with io_uring and, for
  correctness, the simulator only. The minimum kernel is 6.1; anything newer
  is probed at startup, never assumed.
- **Boundaries** (lint-enforced): syscalls and OS imports live only in backend
  files; the generic layer and the simulator import no OS interface.
- **Zero allocation after `init`.** Memory comes from the caller, either
  embedded in its slots or through an allocator passed to `init` and used only
  there. Every budget zev imposes is a comptime function the consumer can
  assert against.
- **Kernel features are adopted on evidence.** A feature beyond the current
  set (multishot, bundles, zero-copy send, registered descriptors) lands
  behind a probe and with an A/B result on zev's own scenarios. The report's
  feature table records what has been measured elsewhere and where it lost.
- **Scope.** zev serves the operations zoxy uses. Adding an operation or a
  backend is a design decision, recorded before code. Not in zev: coroutines,
  a `std.Io` implementation, process and platform utilities, and in the first
  version epoll or IOCP.
- **Consumers.** zoxy pins zev by content hash and re-audits on every pin
  move, so every commit on `main` must pass the gates: any of them can become
  a pin. A commit that changes the contract names the zoxy call sites it
  affects. zrk is not a consumer.
- **Workflow.** Small slices, one commit per slice, descriptive commit
  messages (§ references welcome once DESIGN.md exists). Push and open PRs
  only when asked.
- **Before committing a slice, run both reviewers on the diff**:
  `tiger-style-reviewer` for style and library invariants, and
  `performance-reviewer` for hot-path cost and for whether the slice carries
  the measurement it needs. They are independent, so run them in parallel.
