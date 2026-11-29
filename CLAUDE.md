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

The library, its three backends and every gate below exist and pass;
io_uring is exercised against a real kernel on both architectures:
aarch64 through `-Dlinux-docker`, and x86_64 natively (Linux 7.2.15,
Intel Core Ultra 7 258V), where `zig build ci`, 4,096 simulator seeds and
every bench scenario pass and the size guards hold. zoxy's adapter onto
zev — the report's first adoption step — is `src/io/ZevIo.zig` on zoxy's
`zev-adapter` branch, selected by `-Dio-backend=zev`; zoxy's contract
scenarios and its live gate (`smoke` and `smoke-release`) pass on it over
kqueue, and over io_uring on both architectures. Not yet done:

- merging the adapter. The A/B it exists for ran on the bench host (#2):
  zoxy's benchmark (`bench/run.zig`, ReleaseSafe, five ABBA rounds of
  10 s per band) found no zoxy band where zev regresses under the
  guard's rule, every drain clean, and zev's memory budget 74 KiB
  (0.03%) larger. The run rules out a large regression, not a small one:
  its latency thresholds are 15–125%, as noisy as the rows that never
  touch zoxy, and its overload row is fixed by the admission ratio
  (5,003 req/s on both), not by the loop. What is left is rebasing
  `zev-adapter` onto zoxy `main` and its PR;
- making zoxy-io/zev public: zoxy's `zev-adapter` branch pins zev by
  content hash at 3102a73, and a machine without access to the private
  repository cannot fetch it (only `-Dio-backend=zev` builds ask).

The performance review's first A/B measurements are done (#5–#8): several
accepts armed per listener or multishot accept, `RECVSEND_POLL_FIRST` on
buffer-select receives, and cancels with `IOSQE_CQE_SKIP_SUCCESS` showed no
win and stay out (DESIGN.md §8, §11); the timer heap stays binary, a 4-ary
one measuring slower, and its sifts now move a hole (timer churn −3.4%).

The first commit `--compare` can build as a baseline is the one that
added the library (`zev: the event loop library, its three backends and
its gates`); the initial commit holds documents only.

## Gates — run before every commit

- `zig build ci` — everything in this list except the wall-clock
  benchmark, in one step.
- `zig build test` — unit tests, including the size guards on embedded types
  and the failing-allocator tests on hot paths.
- `zig build conformance` — the shared contract suite on every backend the
  host can run: io_uring on Linux, kqueue on macOS, the simulator everywhere.
  `-Dlinux-docker` also builds the Linux binary and runs it in a container
  with io_uring allowed, so a macOS host exercises the production backend
  against a real kernel (the same flag works on `zig build test`). A kqueue
  failure is fixed in the kqueue backend, never by changing the contract.
- `zig build sim` — seeded simulator workloads, 256 seeds by default
  (`-- <first> <count>` for more). A failure prints its seed;
  `zig build sim -- <seed>` replays the exact schedule. Every seed runs twice
  and the two traces must match.
- `zig build costs` — the structural cost table. For each operation and cost
  scenario: SQEs, CQEs, `io_uring_enter` calls, clock reads and embedded
  bytes, compared exactly against the checked-in table. Any change fails
  until the table is updated in the same commit, so a regression is always
  visible in the diff and an improvement is always recorded.
- `zig build lint` — function length (70 code lines), unbounded loops, and the
  rule that OS interfaces are imported only by backend files.
- `zig build cross` — every backend compiles for x86_64 and aarch64 Linux
  and macOS from either host.
- `zig build fmt` — the format gate (`zig fmt --check` over `src`, `tools`,
  `scripts`, `bench` and the build files). A PostToolUse hook in
  `.claude/settings.json` formats `.zig` and `.zon` files as they are edited.

### The benchmark degradation guard

- `zig build bench -- --compare <ref>` (Linux with io_uring only) builds
  `<ref>` and the working tree with ReleaseSafe, the configuration zoxy ships,
  and runs them interleaved on the same host (`--runs N`, five by default).
  A scenario regresses when two things hold at once: the candidate's median
  is worse by more than twice the baseline's run-to-run spread in that
  session, and every candidate run is slower than every baseline run
  (1 chance in 252 at five runs under no real change). Only the
  baseline's spread sets the bar, so a candidate cannot raise its own by
  being noisy; the second condition is what keeps identical code from
  failing. Bands from different hosts or kernels are never compared.
- **When it is required:** for every slice that touches a hot path — the
  tick, submission and delivery, timers, cancels, the io_uring backend, or
  any type a consumer embeds per slot — and for every commit that is to
  become a zoxy pin. `<ref>` is the slice's parent commit. macOS cannot run
  it, since kqueue performance is not measured, so these slices need the
  Linux bench host before they commit.
- **The bench host** is a ThinkPad: Intel Core Ultra 7 258V (x86_64;
  P-cores 0–3, LP E-cores 4–7), Linux 7.2.15, on AC with the `performance`
  platform profile. Its guard was checked A/A in #1. Every session runs
  pinned to one P-core: `taskset -c 2 zig build bench -- --compare <ref>`.
  Unpinned, runs land on either core type and timer churn's threshold
  reaches 73%; pinned, every scenario's is 2.8–14% at nine runs. Leave two
  minutes between sessions. The host's firewall tracks loopback
  connections, a nine-run session leaves about 128,000 of its 262,144
  conntrack entries in TIME_WAIT for 120 s, and a full table drops SYNs:
  a scenario that suddenly takes seconds, with `nf_conntrack: table full`
  in `journalctl -k`.
- **Scenarios** (`bench/main.zig`), each chosen because the research found
  it is where loops differ:
  - timer churn at 4,096 live timers, mostly moved later and rarely fired;
  - echo ping-pong at 1, 100 and 1,000 connections, the range in which
    io_uring goes from losing to winning on batching;
  - a cancel storm at 1,000 connections, the kind of load that wedged
    zio's submission queue;
  - an accept burst of 500;
  - provided-buffer head receives on 1,000 connections, a tenth speaking.

  Their libxev twins live in zoxy, which pins the fork, so zev keeps no
  dependency (#4): `bench/micro/libxev_scenarios.zig`, built by zoxy's
  `bench-micro` on Linux, mirrors these scenarios as of befddb1; a change
  to one here needs the same change there. Interleaved and pinned on the
  bench host, they are level within a few percent except timer churn,
  where libxev's kernel timeout removals cost about 495× zev's userspace
  timers, and echo_1, where libxev led by 3–4% in two sessions (#4). A
  reference point, not a gate.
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
