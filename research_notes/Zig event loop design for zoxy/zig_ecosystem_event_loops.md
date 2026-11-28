# Zig ecosystem event loops and async I/O runtimes (state as of 2026-11-28, Zig 0.17.1)

Conventions used in these notes:

- All GitHub activity numbers (commit dates, open PR/issue counts, releases) were read from the GitHub REST API on **2026-11-28**. Zig release dates are from `ziglang.org/download/index.json` on the same day: 0.16.0 = 2026-04-13, 0.17.0 = 2026-10-01, 0.17.1 = 2026-11-02, master = 0.18.0-dev.
- Local source citations use `ROOT/path:line` with these roots (line numbers are from the exact trees on disk, read 2026-11-28):
  - `XEV` = `/Users/floatdrop/github.com/zoxy-io/zoxy/zig-pkg/libxev-0.0.0-86vtcxuDFAB_NXH5YretjkCVWx8-MGlWxZ4fp_GZ1C_7` (the **patched fork** the proxy pins, not upstream)
  - `ZIO` = `/Users/floatdrop/github.com/zoxy-io/zrk/zig-pkg/zio-0.20.1-xHbVVI0wLwDgE2dXWDCWH0UfCQYEhnBYHs1Td12oAGeR` (zio v0.20.1)
  - `STD` = `/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std` (Zig 0.17.1 standard library)
- "Upstream libxev" means `mitchellh/libxev` main at commit `451a2bc` (2026-10-20), fetched from GitHub; where fork and upstream differ this is stated.
- Struct sizes were measured by me with `@sizeOf` at comptime under Zig 0.17.1 (`zig build-obj -fno-emit-bin` + `@compileLog`), target `x86_64-linux` unless noted. They are measurements of the local trees, not numbers from any README.

## libxev (mitchellh/libxev): maintenance state in 2026 and the io_uring backend

### Takeaway
Upstream libxev is alive but in low-throughput, single-merger maintenance: one person merges in sporadic batches, there are no releases, and 40 PRs / 43 issues are open, including several correctness bugs in exactly the areas the proxy patched (kqueue submit, epoll cancel, io_uring cancel ambiguity). Its io_uring backend is a deliberately minimal one-shot proactor: zero setup flags, no multishot, no provided buffers, no registered fds, no zero-copy, one kernel timeout per timer, and cancel that needs a second caller-owned completion.

### Cited Findings

Maintenance (upstream, as of 2026-11-28):

- Last commit on main is 2026-10-20, "update to Zig 0.17 (#249)", a merge by Mitchell Hashimoto of work authored by an external contributor (Leah Amelia Chen, commits dated 2026-10-03). The commit before that is 2026-05-06 (a dependabot bump); before that 2026-04-17 ("Zig 0.16 Compatibility (#220)"), 2026-03-09, and a batch of six merges on 2026-02-27. — [libxev commits](https://github.com/mitchellh/libxev/commits/main)
- Every merge commit in the last 40 commits is by Mitchell Hashimoto; no other committer merges. — [libxev commits](https://github.com/mitchellh/libxev/commits/main)
- 12 PRs were merged in 2026 to date, while 46 PRs were opened in 2026; 30 were merged in calendar 2025. — [libxev merged PRs](https://github.com/mitchellh/libxev/pulls?q=is%3Apr+is%3Amerged)
- 40 PRs are open; the oldest is #86 "add iouring waitid operation" from 2024-02-13. 43 issues are open; the oldest is from 2023-01-18. — [libxev open PRs](https://github.com/mitchellh/libxev/pulls), [libxev open issues](https://github.com/mitchellh/libxev/issues)
- The repository has no GitHub releases and no tags; consumers pin commits. — [libxev releases](https://github.com/mitchellh/libxev/releases)
- Zig version tracking: Zig 0.16 support landed 2026-04-17 (four days after Zig 0.16.0), Zig 0.17 support landed 2026-10-20 (19 days after Zig 0.17.0). Issue #248 "Zig 0.17" is still open and PR #250 "Finish the Zig 0.17 update: CI, nix, libxev.pc and the Stream decls tests" (opened 2026-10-03, updated 2026-11-05) is unmerged. — [libxev commits](https://github.com/mitchellh/libxev/commits/main), [PR #250](https://github.com/mitchellh/libxev/pull/250), [issue #248](https://github.com/mitchellh/libxev/issues/248)
- Eleven PRs opened between 2026-10-20 and 2026-11-28 (#253–#260, #262–#264) are open, and main has had no commit since 2026-10-20, so nothing was merged in that window. — [libxev open PRs](https://github.com/mitchellh/libxev/pulls), [libxev commits](https://github.com/mitchellh/libxev/commits/main)
- The README states "Project Status: Stable for most use cases", names Ghostty and zml as production users, claims "Zero runtime allocations", and says libxev does not implement or accept `std.Io` because "libxev is a very old library that predates `std.Io`" and adopting it would "break our API significantly". — [libxev README](https://github.com/mitchellh/libxev/blob/main/README.md); same text in `XEV/README.md:10-15,40-41,100-116`
- Issue #219 "Implement `std.Io` interface" (2026-04-14) is open with one comment. — [issue #219](https://github.com/mitchellh/libxev/issues/219)

Upstream gaps that match the proxy's fork patches:

- Upstream `Loop.init` calls `linux.IoUring.init(entries, 0)` with zero setup flags, under a `TODO(mitchellh): add an init_advanced function` comment. Upstream `Options` has only `entries` and `thread_pool`: no setup flags, no CQ sizing. — [upstream io_uring.zig @451a2bc L64-72](https://github.com/mitchellh/libxev/blob/451a2bc03644c2b70fb28a808313d12989bfa8e3/src/backend/io_uring.zig#L64-L72), [upstream loop.zig @451a2bc L11-27](https://github.com/mitchellh/libxev/blob/451a2bc03644c2b70fb28a808313d12989bfa8e3/src/loop.zig#L11-L27)
- PR #228 "loop: expose io_uring setup flags through Options" (opened 2026-07-12) is still open with zero comments after 4.5 months. — [PR #228](https://github.com/mitchellh/libxev/pull/228)
- The fork adds `io_uring_flags` and `cq_entries` (IORING_SETUP_CQSIZE) to `Options`, `result_errno` and `result_flags` to `Completion`, and a `recv_group` operation using `IOSQE_BUFFER_SELECT`. None of these exist upstream. — `XEV/src/loop.zig:18-49`, `XEV/src/backend/io_uring.zig:68-84,485-489,654-679,715-718,1044-1056`
- Issue #58 "Pre-allocating buffers and registering them to io_uring" has been open since 2023-08-06 with zero comments; issue #182 "Add batch send and recv support" open since 2025-07-18. — [issue #58](https://github.com/mitchellh/libxev/issues/58), [issue #182](https://github.com/mitchellh/libxev/issues/182)

io_uring backend behaviour (read from the fork; fork-only additions are marked):

- Opcodes used: ACCEPT, CLOSE, CONNECT, POLL_ADD (one-shot only), READ, RECV, RECVMSG, SEND, SENDMSG, SHUTDOWN, TIMEOUT (with `IORING_TIMEOUT_ABS`), TIMEOUT_REMOVE, WRITE, ASYNC_CANCEL. `recv_group` (RECV + `IOSQE_BUFFER_SELECT`) is fork-only. — `XEV/src/backend/io_uring.zig:408-580`
- No multishot of any kind is possible without restructuring: every CQE is treated as terminal (`self.active -= 1; c.flags.state = .dead;` then the callback), with no `IORING_CQE_F_MORE` check. — `XEV/src/backend/io_uring.zig:204-212`
- Not used anywhere in the backend: multishot accept/recv, provided buffer rings (upstream), registered/direct fds, registered buffers, SEND_ZC, bundles, `IORING_ENTER_EXT_ARG`, linked SQEs/LINK_TIMEOUT, MSG_RING. The full list of `prep_*` calls is the list above. — `XEV/src/backend/io_uring.zig:408-580`
- `sendmsg` with a buffer is `@panic("TODO: sendmsg with buffer")`. — `XEV/src/backend/io_uring.zig:513-516`
- Timers on io_uring are one kernel `IORING_OP_TIMEOUT` (absolute) per timer. Resetting a timer submits `TIMEOUT_REMOVE` through a second completion and re-arms on the cancel CQE; the code comments that `IORING_TIMEOUT_UPDATE` is deliberately not used. — `XEV/src/backend/io_uring.zig:300-335,534-543`
- By contrast the epoll and kqueue backends use a userspace intrusive heap for timers. — `XEV/src/backend/epoll.zig:82,104`, `XEV/src/backend/kqueue.zig:52,81-84`
- Cancel requires a second caller-owned completion `c_cancel`; it submits `ASYNC_CANCEL` keyed on the target completion's pointer, and the target's own callback receives `error.Canceled` from its own CQE. — `XEV/src/backend/io_uring.zig:591-628,579`
- Upstream issue #233 (2026-07-29, open, zero comments): because cancel matches on `user_data` = completion pointer, under completion reuse "both `success` and `NotFound` are ambiguous about which request was canceled"; reproduced with libxev's own `queueWrite` re-arm. — [issue #233](https://github.com/mitchellh/libxev/issues/233)
- SQ-full handling: the completion is pushed onto an intrusive `submissions` queue and retried on the next `submit`. — `XEV/src/backend/io_uring.zig:382-401,242-251`
- CQ overflow has no dedicated handling: `CompletionQueueOvercommitted` is in `SubmitError` and propagates out of `run`. CQEs are drained 128 per batch into a stack array. — `XEV/src/backend/io_uring.zig:168,197-202,226-238`
- Loop time is `clock_gettime(MONOTONIC)` cached per tick. — `XEV/src/backend/io_uring.zig:142-149`
- No allocator is used anywhere in the backends, watchers or loop; a search of `src/` (excluding benches) for allocator calls and `mmap` hits only a heap unit test. The optional `ThreadPool` (used by epoll/kqueue for blocking file work, not by io_uring) spawns OS threads. Callbacks are function pointers generated by comptime wrappers, receive a typed `Result`, and return `.disarm` or `.rearm`. — `XEV/src/heap.zig:319` (only hit), `XEV/src/loop.zig:51-59,80-88,106-123`

Completion footprint (fork, measured):

- `xev.Completion` is **152 bytes** on io_uring and **208 bytes** on epoll (x86_64-linux); **256 bytes** on kqueue (aarch64-macos). `Loop` is 224 / 312 / 408 bytes respectively. The io_uring `Result` union is 24 bytes. — measured from `XEV/src/backend/io_uring.zig:639-679`, `XEV/src/backend/epoll.zig`, `XEV/src/backend/kqueue.zig`
- The fork's `Completion` carries two extra fields (`result_errno`, `result_flags`) that upstream lacks. — `XEV/src/backend/io_uring.zig:668,679`
- `ReadBuffer`/`WriteBuffer` embed a 32-byte inline array variant, which is part of why the completion is this large. — `XEV/src/backend/io_uring.zig:1116-1149`

Notable open bugs upstream:

- kqueue submit double-queue: issue #122 "[kqueue] hits unreachable code with high completion loads" has been open since 2024-10-15 (7 comments). Three separate unmerged PRs target the same defect: #224 (2026-06-27), #257 "Fix kqueue running a ready completion twice when over 256 changes are submitted" (2026-10-28), and #262 "kqueue: don't take pending events in submit" (2026-11-17). — [issue #122](https://github.com/mitchellh/libxev/issues/122), [PR #224](https://github.com/mitchellh/libxev/pull/224), [PR #257](https://github.com/mitchellh/libxev/pull/257), [PR #262](https://github.com/mitchellh/libxev/pull/262)
- The fork carries its own fix for this, with a comment explaining the mechanism (a submission queue longer than the 256-entry event array is drained in batches; a later batch's reply reports readiness for a completion already pushed, splicing an intrusive list). — `XEV/src/backend/kqueue.zig:179-182,256-303`
- epoll cancel: in the tree on disk, `stop_completion` for an fd-based operation does `EPOLL_CTL_DEL`, decrements `active` and marks the completion dead without invoking the cancelled operation's callback; only timers get a `.cancel` callback. — `XEV/src/backend/epoll.zig:570-585,870-925`
- Upstream issue #230 (2026-07-29): the epoll cancel branch guards on the cancel's own state rather than the target's, so "canceling a dead or never-registered completion panics, and on a recycled fd it silently deregisters a live one". Issue #231 (same day): cancelled TCP operations leak the dup'd fd. PR #237 "epoll: fix cancellation and duplicate fd retirement" (2026-08-27) is unmerged. — [issue #230](https://github.com/mitchellh/libxev/issues/230), [issue #231](https://github.com/mitchellh/libxev/issues/231), [PR #237](https://github.com/mitchellh/libxev/pull/237)
- Issue #234 (2026-08-18): epoll dispatch invokes callbacks for completions the owning queue no longer holds; the reporter states a reproducible SIGSEGV in Ghostty 1.3.1 was traced to it, and groups it with #169 (generic), #224 (kqueue) and #227 (IOCP) as one "completion-reuse class". — [issue #234](https://github.com/mitchellh/libxev/issues/234)
- IOCP: open issues #70, #81, #137 (panics), #227 (completion reuse corrupts the loop), #252 (accept loop reuses the connected socket on re-arm). — [libxev open issues](https://github.com/mitchellh/libxev/issues)
- Issue #85 "api: add generic cancelation function to all backends" open since 2024-01-28. — [issue #85](https://github.com/mitchellh/libxev/issues/85)
- Issue #216 (2026-04-08) reports idle threads showing high iowait because of blocking `io_uring_enter` waits; PR #258 "io_uring: add an opt-in for NO_IOWAIT accounting" (2026-10-28) is unmerged. — [issue #216](https://github.com/mitchellh/libxev/issues/216), [PR #258](https://github.com/mitchellh/libxev/pull/258)

### Inferences
- The fork is not a temporary divergence. Upstream's merge rate (12 PRs in 11 months, one merger, a five-month gap between substantive merges) and the fate of the io_uring-flags PR make it unlikely that seven patches will be absorbed soon; the fork is effectively a permanently maintained library already.
- libxev's io_uring design assumptions (one CQE per completion, pointer-as-user_data, kernel timer per timeout, second completion for cancel) are structural, not missing features. Adding multishot accept/recv, bundles or generation-tagged cancel means changing the `Completion` state machine and the tick loop, not adding an opcode arm.
- At 152 bytes per completion, a connection that embeds separate read, write, timer and cancel completions carries roughly 600 bytes of loop state before any application data.
- The cross-backend abstraction is where most upstream bugs live (kqueue, epoll, IOCP). A project that only ships io_uring in production pays for that surface in audit effort without using it.

### Gaps
- Upstream `Completion` size was not measured separately; the fork's two added fields may or may not change it after padding.
- IOCP and WASI completion sizes were not measured.
- I did not diff the fork against upstream line by line, so I confirmed only five of the seven fork patches by direct reading (setup flags, CQ sizing, raw errno/flags, provided-buffer receive, kqueue submit fix); the AF_UNIX connect and UDP fixes were not located.
- No statement from the maintainer about libxev's roadmap or review capacity in 2026 was found.

## zio (lalinsky/zio, v0.20.x): architecture, where it allocates, io_uring features, benchmarks

### Takeaway
zio is the most actively developed Zig runtime (57 commits in the last 30 days, releases every 2–6 weeks, effectively one author) and is three separable layers: a callback proactor `zio.ev`, a stackful coroutine library `zio.coro`, and the `zio.Runtime` scheduler that implements `std.Io`. The Runtime allocates task objects and mmap'd stacks on demand with no hard caps, so it cannot guarantee zero allocation after startup; the `zio.ev` layer underneath is allocation-free on io_uring but uses only basic one-shot io_uring features.

### Cited Findings

Maintenance (as of 2026-11-28):

- Latest release v0.20.1 on 2026-11-12; v0.20.0 on 2026-11-11; 15 releases from v0.9.0 (2026-03-02) through v0.20.1. — [zio releases](https://github.com/lalinsky/zio/releases)
- 57 commits in the 30 days to 2026-11-28 and 204 in the 90 days to that date; last push 2026-11-28. — [zio commits](https://github.com/lalinsky/zio/commits/main)
- Contributor counts: lalinsky 1,936 commits; the next human contributor has 16. — [zio contributors](https://github.com/lalinsky/zio/graphs/contributors)
- 5 open PRs, 41 open issues; 709 stars; repository created 2025-09-16. — [zio repository](https://github.com/lalinsky/zio)
- Main targets Zig 0.17; the v0.19.x line and a `zig-0.16` branch serve Zig 0.16. `minimum_zig_version = "0.17.0"` in v0.20.1. — [zio README](https://github.com/lalinsky/zio/blob/main/README.md), `ZIO/build.zig.zon`
- zio originally sat on libxev and replaced it with its own loop in v0.5.0 (2026-01-24): "I replaced `libxev` with a custom I/O event loop, that has better cross-platform support, natively supports multiple threads each running its own event loop, supports more filesystem operations". — [zio changelog](https://github.com/lalinsky/zio/blob/main/docs/changelog.md)

Architecture:

- README: zio "schedules lightweight coroutines onto a pool of OS threads" and is "a full implementation of the standard library's `std.Io` interface". It is "built in layers, and each layer is usable on its own": `zio.ev` (callback-based loop "in the same space as libuv or libxev"), `zio.coro` (stackful coroutine primitives), `zio.Runtime`. — [zio README](https://github.com/lalinsky/zio/blob/main/README.md)
- Scheduling mode is a comptime option: `single_executor`, `pinned`, or `work_stealing` (default). `-fsingle-threaded` forces `single_executor`; the blocking thread pool still exists in that mode. — `ZIO/src/options.zig:22-44,58-82`
- `RuntimeOptions.executors` defaults to `.exact(1)`. — `ZIO/src/runtime.zig:137-162`
- Context switching is implemented for x86_64, x86, aarch64, arm, thumb, riscv32/64, loongarch64, powerpc64. — [zio README](https://github.com/lalinsky/zio/blob/main/README.md)

Where it allocates at runtime (read from v0.20.1 source):

- Coroutine stacks: default 8 MiB reserved and 256 KiB committed per stack. — `ZIO/src/runtime.zig:139-142`
- Stacks come from a `StackPool` that carves slots out of mmap'd slabs (64 slots per slab by default); a cold acquire does `slabReserve` (mmap) and/or one `mprotect`, and falls back to an individual mmap. — `ZIO/src/coro/stack_pool.zig:76-79,190-231,463-481`, `ZIO/src/coro/stack.zig:61-128,217-243`
- Stacks grow on demand through a SIGSEGV/SIGBUS handler on an alternate signal stack that `mprotect`s more of the reservation (1.5x growth). — `ZIO/src/coro/stack.zig:329-399,461-493,605`
- The pool has a `prewarm` option ("Number of stacks to allocate and commit up front (at runtime init)") and `shrink_interval = .zero` disables shrinking so the pool "holds its high-water mark until deinit". — `ZIO/src/coro/stack_pool.zig:57-87,515-531`
- There is no option that caps the number of stacks or tasks; I found no `max_tasks`/`max_stacks`/preallocation limit in the task, runtime or stack-pool sources. — `ZIO/src/coro/stack_pool.zig:51-108`, `ZIO/src/runtime.zig:137-162`
- A per-executor stack cache (default 16) sits in front of the pool; the pool itself is mutex-protected. — `ZIO/src/coro/stack_pool.zig:89-107,283-297`
- Task objects: each spawn allocates from `TaskPool`, a free-list memory pool over an arena on the runtime allocator. A pool miss calls the backing allocator (`allocNew`); there is no preheat. Pool items are 384 bytes (measured); closures that do not fit are allocated directly with `rt.allocator.alignedAlloc` on every spawn. The pool takes a mutex on every alloc and free. — `ZIO/src/task.zig:98-135,959-994`, `ZIO/src/utils/memory_pool.zig:39-57`
- Per-operation state is not heap-allocated in the native API: the `ev` completion lives on the calling coroutine's stack (`var op = ev.NetRecv.init(...)`) and the task parks on it. — `ZIO/src/net.zig:47`, `ZIO/src/common.zig:743-789`
- The `std.Io` batch path does allocate: a `BatchState` from `rt.allocator` and per-operation completion data from a pool. — `ZIO/src/io.zig:755-787`
- Timers are intrusive nodes in per-clock userspace heaps (no allocation), guarded by a per-loop mutex. — `ZIO/src/ev/loop.zig:143-167,248,273-276,404-430`
- Channels take a caller-provided buffer (`init(buffer: []T)`). — `ZIO/src/sync/channel.zig:635`
- Backend init: epoll and kqueue allocate event arrays once at init; the `poll` backend appends to an ArrayList at runtime; the io_uring backend ignores its allocator argument. — `ZIO/src/ev/backends/linux/epoll.zig:244-247`, `ZIO/src/ev/backends/kqueue.zig:259,292`, `ZIO/src/ev/backends/poll.zig:330`, `ZIO/src/ev/backends/linux/io_uring.zig:449`
- The DNS resolver (custom resolver on by default for Linux) allocates for hosts/resolv.conf parsing and its cache. — `ZIO/src/runtime.zig:164-166`, `ZIO/src/dns/resolver/hosts.zig:38-74`
- The blocking thread pool spawns OS threads on demand up to a default maximum of 512. — `ZIO/src/ev/thread_pool.zig:53-75`
- `Runtime` itself is 183,552 bytes (measured, single_executor/io_uring) and is heap-allocated by `Runtime.init`; `Runtime.initStatic` exists for externally owned instances. — `ZIO/src/runtime.zig:1855`, [zio changelog 0.13.0](https://github.com/lalinsky/zio/blob/main/docs/changelog.md)
- The author's own benchmark notes confirm the stack cost: with 10k tasks alive "Every task needs its own live stack, and zio `mmap`s each one separately, which is where the time goes. Preallocating stacks in bulk up front (planned, and handy for server workloads too) should close the gap." (written 2026-07-16, before the slab pool and `prewarm` landed in v0.17.0 on 2026-08-05). — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md), [zio changelog 0.17.0](https://github.com/lalinsky/zio/blob/main/docs/changelog.md)

The `zio.ev` callback layer:

- `zio.ev` is described as a "Callback-based async I/O event loop, similar to libuv or libxev" with "Zero-allocation intrusive data structures" and "Cancellation support for all operations". — `ZIO/src/ev/README.md:1-17`
- Measured sizes (x86_64-linux, io_uring backend, single_executor): base `ev.Completion` 104 bytes; `ev.NetRecv` 192; `ev.NetSend` 192; `ev.NetAccept` 136; `ev.NetConnect` 120; `ev.NetClose` 112; `ev.Timer` 168; `ev.Loop` 6,880 (it embeds a 256-entry CQE buffer). — measured from `ZIO/src/ev/completion.zig:269-309`, `ZIO/src/ev/backends/linux/io_uring.zig:436-447`
- Completion state is one atomic word. The callback is an optional function pointer taking `(loop, completion)` and returning `void`; the result is read from the typed operation struct (for example `timer.getResult()`), and re-arming is done by calling `loop.add(c)` again or setting a `rearm` flag. — `ZIO/src/ev/completion.zig:270-294`, `ZIO/src/ev/README.md:21-48`
- A third-party CPython asyncio loop (blazio) is built on `zio.ev` alone. — [zio README](https://github.com/lalinsky/zio/blob/main/README.md)

io_uring feature use (v0.20.1):

- Setup flags are hard-coded: `SINGLE_ISSUER | DEFER_TASKRUN | COOP_TASKRUN`, plus `ATTACH_WQ` for secondary loops. Ring size is `queue_size: u16` (default 256) passed to `IoUring.init`; there is no CQSIZE option. — `ZIO/src/ev/backends/linux/io_uring.zig:449-462,520-527`, `ZIO/src/ev/loop.zig:539-545`
- Waiting uses `io_uring_enter2` with `IORING_ENTER_GETEVENTS | IORING_ENTER_EXT_ARG` and a timespec, so ordinary timers cost no SQE; wall-clock (BOOTTIME/REALTIME) deadlines use one kernel `IORING_OP_TIMEOUT` per clock domain with a generation counter. — `ZIO/src/ev/backends/linux/io_uring.zig:16-26,1389-1425,1433-1464`
- The only multishot use is a multishot `POLL_ADD` on the cross-thread waker eventfd. — `ZIO/src/ev/backends/linux/io_uring.zig:486-489,552-571`
- Network opcodes are one-shot ACCEPT, CONNECT, RECV, RECVMSG, SEND, SENDMSG, SHUTDOWN, CLOSE, POLL_ADD, plus BIND/LISTEN on kernels 6.11+ (probed via `IORING_REGISTER_PROBE`), SPLICE for sendfile, and file/dir opcodes. — `ZIO/src/ev/backends/linux/io_uring.zig:96-100,177-183,620-835,1193-1215`
- It reads `IORING_CQE_F_SOCK_NONEMPTY` (Linux 6.10+) to drain accept backlogs with fewer round trips. — `ZIO/src/ev/backends/linux/io_uring.zig:327,1544`
- Not used: multishot accept/recv, provided buffer rings, registered/direct fds, registered buffers, SEND_ZC, bundles. Issues "Multishot accept API" (#260) and "Multishot recv API" (#261) have been open since 2026-01-30. — `ZIO/src/ev/backends/linux/io_uring.zig` (no occurrences), [issue #260](https://github.com/lalinsky/zio/issues/260), [issue #261](https://github.com/lalinsky/zio/issues/261)
- Cancel submits `ASYNC_CANCEL` with an internal tagged `user_data`; the caller supplies no second completion. If the ring refuses the SQE the code logs "dropping cancel SQE ... target may never complete". — `ZIO/src/ev/backends/linux/io_uring.zig:1325-1351`
- SQ full: flush with a non-blocking submit and retry; if the kernel still refuses, park the completion on a pending list. — `ZIO/src/ev/backends/linux/io_uring.zig:1362-1376`

zio's own benchmark (zio-benchmarks README, results committed 2026-07-16; bare-metal Intel Xeon E-2176G 6c/12t, 62 GiB, Ubuntu 24.04, kernel 6.8, glibc 2.39, median ± stdev of 9 rounds):

- Compared against Go, tokio, Asio and PhotonLibOS. libxev is **not** in this benchmark. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- TCP echo, msgs/s, single-threaded io_uring zio vs others: `lat` (1 conn) zio-uring-st 43k, tokio 43k, go 41k; `many` (1000 conns) zio-uring-st 127k vs zio-uring-mt 425k, tokio 421k, go 393k; `pipe` (64 conns, 16 in flight) zio-uring-st 818k, tokio 940k, asio 846k, go 668k. tokio/go/asio rows are multi-threaded. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- io_uring vs epoll inside zio, single-threaded: `many` 127k vs 103k; `pipe` 818k vs 520k. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- Spawn/teardown of 10k no-op tasks, single-threaded: zio 2.0–2.1 ms, tokio 4.6 ms, go 16.1 ms. With 10k tasks alive for 10 ms: zio 54–55 ms, tokio 17.4 ms, go 28.6 ms (attributed by the author to per-stack mmap). — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- Changelog claims for later versions: v0.19.0 (2026-10-05) "On io_uring, short-lived connections use about 14% less CPU and small TCP reads and writes are about 5% faster". — [zio changelog](https://github.com/lalinsky/zio/blob/main/docs/changelog.md)

### Inferences
- "zio is not allocation-free" is accurate for `zio.Runtime` and is structural: a stackful model needs a stack per concurrent task, and zio has no fixed task/stack budget that fails instead of growing. With `prewarm = N`, `shrink_interval = .zero` and bounded spawn size, steady-state operation can avoid syscalls and allocator calls up to N concurrent tasks, but the N+1th task allocates silently, and stack growth past the committed size commits memory through a signal handler.
- `zio.ev` is the one existing, actively maintained Zig library that is both callback-style and allocation-free on io_uring. As a base for the proxy it would still need the same class of additions the libxev fork carries (CQ sizing, provided buffers, multishot), and it brings cross-thread machinery (atomic completion state, timer mutex, eventfd waker) that a single-threaded loop does not need.
- zio's author leaving libxev for a purpose-built loop in January 2026 is a precedent for the decision the team is weighing.
- The benchmark numbers predate the v0.17–v0.20 stack-pool and io_uring work, so they understate current spawn-heavy performance; they are from the author and have no independent replication.

### Gaps
- No benchmark comparing zio (or `zio.ev`) directly with libxev was found.
- The zio-benchmarks results have not been re-run since 2026-07-16 as far as the repository shows; no numbers exist for v0.20.x.
- I did not verify whether releasing a stack ever issues `madvise`; the changelog says release makes no syscalls after v0.17.0, and `stackRecycle` is referenced only from one site in `stack.zig`.
- Whether `zio.ev` is considered a stable public API (versus an internal layer that happens to be exported) is not stated in the README.

## Zig's std.Io in 0.17: implementations, concurrency primitive, allocation, and the status of stackless coroutines

### Takeaway
In Zig 0.17.1 only `std.Io.Threaded` is complete. The evented implementations are stackful-fiber runtimes that the core team labels experimental, and the io_uring one still returns `error.NetworkDown` for TCP listen/accept/connect and allocates a roughly 60 MiB fiber from the general allocator per task. `std.Io` as an interface presupposes tasks that block on a stack; it has no completion/callback surface, and stackless coroutines remain an open proposal with no shipped language support.

### Cited Findings

Implementations present in 0.17.1:

- `std.Io.Evented` is a comptime alias: `Uring` on Linux, `Kqueue` on the BSDs, `Dispatch` on Apple platforms, and `void` where fibers are unsupported. Fiber context switching exists only for aarch64, riscv64 and x86_64. — `STD/Io.zig:28-39`, `STD/Io/fiber.zig:1-4`
- Zig 0.16.0 release notes: `Io.Threaded` "is feature-complete and well-tested, including Cancelation"; `Io.Evented` is "work-in-progress, experimental, serving to inform the evolution of the interface" and is "based on userspace stack switching with work stealing"; "Io.Evented does not yet implement networking"; `Io.Kqueue` is "proof-of-concept only". — [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html)
- Devlog 2026-02-13 (Andrew Kelley), "io_uring and Grand Central Dispatch std.Io implementations landed": both "should be considered experimental because there is important followup work to be done"; both are "based on userspace stack switching, sometimes called 'fibers', 'stackful coroutines', or 'green threads'"; follow-ups include better error handling, more test coverage, an undiagnosed performance degradation when the compiler runs on the evented mode, and a builtin "to tell you the maximum stack size of a given function". — [Zig devlog 2026](https://ziglang.org/devlog/2026/)
- In the 0.17.1 source the io_uring implementation still wires `netListenIp`, `netAccept`, `netConnectIp`, `netListenUnix`, `netConnectUnix` to `...Unavailable` functions that return `error.NetworkDown`; only `netBindIp`, `netClose`, `netShutdown` are real. — `STD/Io/Uring.zig:774-786,5053-5106`
- In the same file, `net_send` and `net_read` operations return `error.NetworkDown` with `// TODO`, `net_write` is `@panic("TODO implement net_write operation")`, and batched `net_accept/receive/send/read/write` are `@panic("TODO")`. — `STD/Io/Uring.zig:2109-2121,2407-2423,2528-2532`
- The Dispatch (macOS) implementation likewise maps listen/accept/bind/connect to `Unavailable` and panics on net operations. — `STD/Io/Dispatch.zig:452-464,1713-1716`
- The Kqueue implementation does name real `netListenIp`/`netAccept`/`netConnectIp` functions but has dozens of `@panic("TODO")` bodies elsewhere in its vtable. — `STD/Io/Kqueue.zig:647-651,754-1307`
- The Zig 0.17.0 release notes (first 100k characters read) contain no changes to the evented implementations; the only `std.Io` item found was "Added `std.Io.Semaphore.waitTimeout`". — [Zig 0.17.0 release notes](https://ziglang.org/download/0.17.0/release-notes.html)
- Codeberg issue #31200 "std.Io.IoUring: implement `processReplacePath` and `processSpawnPath`" (opened 2026-02-13 by andrewrk, milestone "Upcoming") is open with no comments. — [ziglang/zig #31200](https://codeberg.org/ziglang/zig/issues/31200)
- Ziggit, 2026-04-11 to 04-14: a user asking about io_uring networking in 0.16.0 concluded "not in 0.16.0"; no core team member replied; the zio author replied that zio would let people "use evented Io even if it's not finished in stdlib". — [Ziggit thread](https://ziggit.dev/t/zig-0-16-0-std-io-evented-io-uring-networking/14881)

Concurrency primitive and allocation:

- `std.Io.Uring` is an M:N fiber scheduler: per-thread `Thread` structs each own an `IoUring`, a ready queue and a free-fiber queue, with work stealing between threads. — `STD/Io/Uring.zig:98-145,273-300`
- Each fiber is one allocation from the backing allocator of `Fiber + result + stack + closure`, where `min_stack_size = 60 * 1024 * 1024`; finished fibers go to a per-thread free list and are reused. Dispatch also uses 60 MiB; Kqueue uses 4 MiB. — `STD/Io/Uring.zig:256-265,273-316`, `STD/Io/Dispatch.zig:196-210`, `STD/Io/Kqueue.zig:90-104`
- Rings are created with `COOP_TASKRUN | SINGLE_ISSUER` and a default of 8 entries (`log2_ring_entries = 3`); cross-thread wakeups use `MSG_RING`; cancellation uses `ASYNC_CANCEL` with `IOSQE_CQE_SKIP_SUCCESS`; futexes use `FUTEX_WAIT`/`FUTEX_WAKE` opcodes; sleeps use `IORING_OP_TIMEOUT`. — `STD/Io/Uring.zig:800,889-892,380-400,1963-2050,4985`
- `std.Io.Threaded` allocates per task: `gpa.alignedAlloc` for each group task and each future. Its concurrency primitive is an OS thread pool with configurable `stack_size`, `async_limit`, `concurrent_limit`. — `STD/Io/Threaded.zig:495-506,672-679,1622-1639`
- The `std.Io` vtable is built around `async`/`concurrent`/`await`/`cancel` taking a `start` function plus copied context, and blocking-style operation functions (`netAccept`, `netConnectIp`, `operate`, `sleep`). There is no completion-registration or callback entry point. — `STD/Io.zig:51-110`

Stackless coroutines / language-level async:

- Proposal #23446 "stackless coroutines as low-level primitives" (mlugg, opened 2025-04-03) is open, labelled `proposal` with milestone "urgent"; 81 comments on GitHub, last GitHub update 2026-04-22. It states that userland async on the `Io` interface with green threads "is likely to become the preferred method", and that stackless coroutines are wanted because stackful ones "simply aren't supported on some targets, such as Wasm and SPIR-V". — [ziglang/zig #23446](https://github.com/ziglang/zig/issues/23446)
- Proposal #6025 "async/await/suspend/resume" (re-introduce the stage1 language feature) was closed on 2025-07-26; it "Competes with #23446". — [ziglang/zig #6025](https://github.com/ziglang/zig/issues/6025)
- Proposal #23367 "restricted function types", which #23446 assumes, is open and labelled `accepted` (last GitHub update 2025-07-07). — [ziglang/zig #23367](https://github.com/ziglang/zig/issues/23367)
- The GitHub repository `ziglang/zig` is described as "Moved to Codeberg" and was last pushed 2025-11-27, so GitHub issue activity after that date is not authoritative. — [ziglang/zig on GitHub](https://github.com/ziglang/zig)
- The roadmap in the 0.16.0 release notes lists: a short 0.17 cycle (LLVM 22, build system split), then completing/stabilising the language, the aarch64 backend, linkers, the fuzzer, and moving LLVM to a process dependency. It does not mention stackless coroutines or `Io.Evented`. — [Zig 0.16.0 release notes](https://ziglang.org/download/0.16.0/release-notes.html)
- The 0.17.0 release notes' forward-looking items for 0.18 concern LLVM 23, musl 1.2.6, WASI libc and the ELF linker; none concern `std.Io` or async. — [Zig 0.17.0 release notes](https://ziglang.org/download/0.17.0/release-notes.html)

### Inferences
- `std.Io` is not usable as the I/O substrate of a zero-allocation, callback-style, single-threaded server in 0.17. It presupposes a task with a stack per concurrent activity; the only allocation-free way to use it is `Io.Threaded` in blocking style, which is not an event loop.
- The standard evented io_uring backend is not a candidate base even ignoring the model mismatch: it cannot accept or connect TCP in 0.17.1, has an 8-entry default ring, and its per-fiber allocation depends on overcommit.
- Nothing in the 2026 roadmap or 0.17/0.18 notes suggests stackless coroutines will arrive in the 0.18 cycle, so a design that waits for compiler-generated state machines to get zero-allocation tasks has no date to plan against.
- A purpose-built loop does not conflict with `std.Io`: libxev's README takes the same position (stay outside `std.Io`), and zio shows an `std.Io` adapter can be layered on a callback loop later.

### Gaps
- The tail of the 0.17.0 release notes (last ~8k characters) and of the 0.16.0 notes were not fully read; an `Io.Evented` note could exist there, although the 0.17.1 source shows the networking stubs unchanged.
- Codeberg blocked automated issue search, so the post-November-2025 state of the stackless-coroutine proposals on Codeberg (new comments, milestone changes) is unverified.
- No 2026 talk transcript or written statement by Andrew Kelley giving a target release for stackless coroutines or for finishing `Io.Uring` networking was found.
- Quotations from the Zig release notes and devlog were returned by a page-summarising fetch tool, not copied from the raw HTML; they should be re-checked against the pages before being quoted verbatim in a report. In particular the 0.16.0 notes also say (paraphrased by the tool) that `Io.Uring` lacks networking, error handling and test coverage; treat that as substance, not quotation.

## TigerBeetle's IO layer: design, io_uring features, reusability

### Takeaway
TigerBeetle's Linux IO is the minimal reference for the caller-owned-completion design: about 2,000 lines, intrusive completed-queue, comptime type-erased callbacks, one kernel timeout per timer, plain one-shot opcodes and no advanced io_uring features. It is tightly coupled to TigerBeetle's own `stdx` and storage needs, was moved under `src/stdx/io/` in October 2026, has no cancellation API any more, and the public extraction (iofthetiger) is stale.

### Cited Findings
- Location and currency: the IO layer now lives at `src/stdx/io/{linux,linux_epoll,darwin,windows,common,io_testing}.zig`; a 2026-10-15 commit is titled "modules: own crypto, futex, and sleep; IO to stdx". Main was last committed 2026-11-25 (`0aeb306`). `linux.zig` is 1,994 lines. — [tigerbeetle src/stdx/io at 0aeb306](https://github.com/tigerbeetle/tigerbeetle/tree/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io), [linux.zig history](https://github.com/tigerbeetle/tigerbeetle/commits/main/src/stdx/io/linux.zig)
- TigerBeetle pins Zig 0.16.0 (`ZIG_RELEASE="0.16.0"` in `zig/download.sh`), not 0.17, as of 2026-11-28. — [zig/download.sh](https://github.com/tigerbeetle/tigerbeetle/blob/main/zig/download.sh)
- Completion: caller-owned struct with fields `io`, `result: i32`, intrusive `link`, `operation` (tagged union of arguments), `context: *anyopaque`, and a `callback` taking `(*anyopaque, *Completion, *const anyopaque)`. `sqe.user_data = @intFromPtr(completion)`. — [linux.zig L377-L462 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L377-L462)
- Callbacks are comptime-wrapped: each public op takes `comptime Context`, `comptime callback` and stores `erase_types(Context, Result, callback)`. — [linux.zig L1226-L1250 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L1226-L1250)
- CQEs are not dispatched inline: `flush_completions` copies up to 256 CQEs and pushes each completion onto an intrusive `completed` queue; callbacks run one at a time afterwards "to avoid recursion ... unbounded stack usage, and confusing stack traces". — [linux.zig L178-L212 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L178-L212)
- SQ full: `enqueue` logs "submission queue full. flushing. consider resizing IO.init()", flushes submissions synchronously, and takes an SQE (a second failure is `unreachable`). There is no user-space overflow list in the current code. — [linux.zig L214-L232 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L214-L232)
- CQ overcommit: on `CompletionQueueOvercommitted` or `SystemResources` from submit it logs, calls `flush_completions(1)` to wait for and drain at least one completion, then retries. — [linux.zig L141-L175 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L141-L175)
- EINTR on an operation re-enqueues the same completion. — [linux.zig L466-L475 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L466-L475)
- Operations: accept, close, connect, fsync, openat, read, recv, send, statx, timeout, write, plus `next_tick` (never submitted to the kernel). All one-shot. — [linux.zig L789-L845 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L789-L845)
- Timers: `timeout()` submits one relative `IORING_OP_TIMEOUT` per timer (`prep_timeout(&op.timespec, 0, 0)`). The loop's own bounded wait (`run_for_ns`) uses `IORING_ENTER_EXT_ARG` with a timespec instead of a timeout SQE; kernel 5.11+ is required and checked at init. — [linux.zig L64-L72, L233-L250, L451 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L64-L72)
- Cancellation: there is no cancel operation in the current file. `cancel_all` was removed by PR #3734 "io: Remove cancel_all" (merged 2026-05-22). Error sets still map `-ECANCELED`. — [PR #3734](https://github.com/tigerbeetle/tigerbeetle/pull/3734), [linux.zig @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig)
- Not used: multishot, provided buffers, registered fds/buffers, SEND_ZC, linked SQEs. `IO.init(entries: u12, flags: u32, io_std)` passes setup flags through, and the server calls it with flags `0`. — [linux.zig L51-L74 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L51-L74), [src/tigerbeetle/main.zig L110](https://github.com/tigerbeetle/tigerbeetle/blob/main/src/tigerbeetle/main.zig#L110)
- A synchronous fast path exists: `send_now` tries a non-blocking `sendto(MSG_DONTWAIT | MSG_NOSIGNAL)` before falling back to the ring. — [linux.zig L1165-L1184 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L1165-L1184)
- In October 2026 TigerBeetle added a separate epoll-only backend for clients, "for compatibility with older kernels and restricted containers (e.g. Docker with io_uring disabled)". — [src/stdx/io.zig @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io.zig), [linux.zig history](https://github.com/tigerbeetle/tigerbeetle/commits/main/src/stdx/io/linux.zig)
- Coupling: the same file contains TigerBeetle-specific functions (`open_data_file`, `aof_blocking_*`, `DirectIO`, `sector_size`, block-device ioctls) and depends on `stdx` (`QueueType`, `TimeOS`, `unexpected_errno`) and now takes an optional `std.Io`. — [linux.zig @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig)
- iofthetiger: the Codeberg repository describes itself as "pretty much the TigerBeetle IO library with the TigerBeetle specifics removed"; it has 13 commits, an "Update for 0.13.0" commit from June 2024, and a last commit on 2025-11-19. The original URL now resolves to a `thomas-fractalbits/iofthetiger` repository. — [iofthetiger on Codeberg](https://codeberg.org/dude_the_builder/iofthetiger)
- GitHub mirrors/forks of iofthetiger have 0 stars: `theseyan/iofthetiger` ("updated for Zig stable", last push 2026-03-14) and `dustyrockpyle/iofthetiger` (2024-10-11). No `tigerbeetle/iofthetiger` repository exists. — [theseyan/iofthetiger](https://github.com/theseyan/iofthetiger), [dustyrockpyle/iofthetiger](https://github.com/dustyrockpyle/iofthetiger)
- The design is documented in TigerBeetle's blog post "A Programmer-Friendly I/O Abstraction Over io_uring and kqueue", which libxev's README credits as its inspiration. — [TigerBeetle blog](https://tigerbeetle.com/blog/2022-11-23-a-friendly-abstraction-over-iouring-and-kqueue/), `XEV/README.md:17-21`

### Inferences
- TigerBeetle's IO is a pattern to copy, not a dependency to take: it is not packaged, tracks TigerBeetle's Zig pin (0.16 while the proxy is on 0.17), carries storage-engine specifics, and removed the one cancellation facility it had.
- Its choices show what a correctness-first team considered sufficient for a single-threaded server on io_uring: defer callbacks through an intrusive queue, flush synchronously on SQ-full, drain on CQ overcommit, bounded wait through `EXT_ARG`. None of that needs a general-purpose library.
- It is not evidence about high-fan-in network features: a database with a handful of replica/client connections has no need for multishot accept, provided buffers or zero-copy send, which a proxy does.

### Gaps
- TigerBeetle's `Completion` size was not measured (the tree was not built locally).
- The darwin and windows backends were not read in this pass; only the Linux io_uring file and the top-level selector were.
- Whether iofthetiger builds on Zig 0.16/0.17 is unverified; its history suggests Zig 0.13-era code with a small 2025 update.

## Other Zig projects: tardy/zzz, zig-aio, ourio, http.zig, Bun/uSockets, zigcoro, and new io_uring-first loops in 2025–2026

### Takeaway
None of the established alternatives is a zero-allocation callback loop with deep io_uring support: tardy allocates a stack per coroutine, ourio allocates tasks from a general allocator, zig-aio and ourio stopped at Zig 0.15, http.zig is an epoll/kqueue readiness loop plus thread pool, and Bun is no longer a Zig codebase. Two very young single-author libraries that do match the proxy's requirements appeared in autumn 2026 (rotor and baskingspot/uring), which is itself a signal that others reached the same conclusion.

### Cited Findings

tardy and zzz:

- tardy: v0.3.3 released 2026-10-28 for Zig 0.17.0; main tracks `0.18.0-dev.1180`; last commit 2026-11-24; at least 100 commits in 2026, and the eight most recent are all by one person (Bernard Assan); 0 open PRs, 19 open issues; 310 stars. — [tardy repository](https://github.com/tardy-org/tardy), [tardy README](https://github.com/tardy-org/tardy/blob/main/README.md)
- Model: "a thread-local, I/O driven runtime" with per-thread runtime isolation, backends io_uring/epoll/kqueue/poll, and stackful coroutines ("internally called Frames"). — [tardy README](https://github.com/tardy-org/tardy/blob/main/README.md)
- Allocation: each spawned frame gets a heap-allocated stack via `gpa.alignedAlloc` and it is freed when the frame finishes ("Spawns a new Frame. This creates a new heap-allocated stack for the Frame to run"). Task and job tables are pools that are either `.static` (return `error.Full`) or `.grow` (reallocate). — [tardy Coroutine.zig](https://github.com/tardy-org/tardy/blob/main/src/Coroutine.zig), [tardy Runtime.zig](https://github.com/tardy-org/tardy/blob/main/src/Runtime.zig), [tardy core/pool.zig](https://github.com/tardy-org/tardy/blob/main/src/core/pool.zig)
- io_uring use: setup flags `SINGLE_ISSUER` and `COOP_TASKRUN` (kernel-version gated) plus `ATTACH_WQ`; one-shot ops and `timeout`; no multishot, provided buffers, registered files or zero-copy appear in the backend. — [tardy aio/IoUring.zig](https://github.com/tardy-org/tardy/blob/main/src/aio/IoUring.zig)
- zzz (HTTP framework on tardy): v0.3.3 on 2026-10-28, Zig 0.17.0, last commit 2026-10-28, 801 stars, 3 open PRs / 16 open issues. — [zzz repository](https://github.com/tardy-org/zzz)

zig-aio / coro (Cloudef):

- Last human commits 2025-09-16 (Zig 0.15 "writergate" updates); the only later commit is a dependabot bump on 2025-11-24; zero commits in 2026; README says "tested on zig version 0.16.0-dev.234"; no releases; 2 open PRs / 20 open issues; 393 stars. — [zig-aio repository](https://github.com/Cloudef/zig-aio)
- Model: an io_uring-shaped batch API (`aio`) with a POSIX "uringlator" emulation elsewhere, plus stackful coroutines (`coro`). README: "io_uring AIO backend is a light wrapper, where most of the code is error mapping". — [zig-aio README](https://github.com/Cloudef/zig-aio/blob/master/README.md)
- io_uring use: tries `SINGLE_ISSUER | COOP_TASKRUN` with fallbacks and `CLAMP`; supports `link_timeout` and soft/hard links; source carries "TODO: Support IOSQE_BUFFER_SELECT"; init allocates an id table and CQE array. — [zig-aio aio/IoUring.zig](https://github.com/Cloudef/zig-aio/blob/master/src/aio/IoUring.zig)

ourio (rockorager):

- Last commit 2025-12-07; `minimum_zig_version = "0.15.1"`; zero commits in 2026; no releases; 142 stars. — [ourio repository](https://github.com/rockorager/ourio)
- Model: callback runtime "built heavily around the semantics of io_uring", "inspired by libxev", with a `{ptr, callback, msg: u16}` context per task, io_uring and kqueue backends, a mock backend for tests, deadlines via linked timeouts, and cross-thread hand-off via `msg_ring`. — [ourio README](https://github.com/rockorager/ourio/blob/main/README.md)
- Allocation: the runtime owns tasks; `getTask` pops a free list or calls `gpa.create(Task)`. — [ourio.zig](https://github.com/rockorager/ourio/blob/main/src/ourio.zig)
- io_uring use: `CLAMP`, `SUBMIT_ALL`, `COOP_TASKRUN`, `SINGLE_ISSUER`, `DEFER_TASKRUN` (version-gated), `ATTACH_WQ`, `register_eventfd`, `MSG_RING`, `LINK_TIMEOUT`, cancel-any, and a `CQE_F_MORE` check; one-shot accept/recv; no provided buffers or zero-copy. — [ourio Uring.zig](https://github.com/rockorager/ourio/blob/main/src/ourio/Uring.zig)

http.zig (karlseguin):

- Active: last commit 2026-11-28, 81 commits in 2026, master targets Zig 0.17.0, 1,639 stars, 2 open PRs / 13 open issues, no version releases. — [http.zig repository](https://github.com/karlseguin/http.zig)
- Its loop is internal to the HTTP server, not a library: N worker threads each run an epoll (Linux) or kqueue (BSD/macOS) readiness loop and hand parsed requests to a separate thread pool; on other platforms it falls back to thread-per-connection blocking mode. There is no io_uring backend. — [http.zig readme](https://github.com/karlseguin/http.zig/blob/master/readme.md), [http.zig src/worker.zig](https://github.com/karlseguin/http.zig/blob/master/src/worker.zig)

Bun / uSockets:

- As of 2026-11-28 `oven-sh/bun` is predominantly Rust by language bytes (Rust ≈ 92.6 MB, C++ ≈ 13.7 MB, TypeScript ≈ 10.7 MB; Zig is not in the top six), and `src/io/` contains Rust sources; the earliest commit the API returned for `src/io/posix_event_loop.rs` is titled "Rewrite Bun in Rust (#30412)" and dated 2026-05-14. — [oven-sh/bun](https://github.com/oven-sh/bun), [PR #30412](https://github.com/oven-sh/bun/pull/30412)
- Bun's vendored uSockets has two eventing backends, `epoll_kqueue.c` and `libuv.c`; there is no io_uring backend. — [bun-usockets eventing](https://github.com/oven-sh/bun/tree/main/packages/bun-usockets/src/eventing)
- Bun historically depended on io_uring (2022 issues "Linux kernel version doesn't support io_uring, which Bun depends on"), both now closed. — [bun issue #838](https://github.com/oven-sh/bun/issues/838), [bun issue #785](https://github.com/oven-sh/bun/issues/785)

zigcoro:

- Last commit 2025-08-16; last release v0.6.0 on 2024-04-23; README updated for Zig 0.14; depends on a pinned libxev commit; zero commits in 2026. — [zigcoro repository](https://github.com/rsepassi/zigcoro)

New io_uring-first projects, 2025–2026:

- **rotor** (`c4milo/rotor`): created 2026-09-19, v0.11.0, last push 2026-11-25, one author (643 commits), 2 stars, Apache-2.0, `minimum_zig_version = "0.16.0"`. README: completion-based; "rotor allocates nothing. A program gives each loop its memory once, at startup, and every table has a fixed limit"; one loop per thread, no locks; uses "one accept and one receive that each serve many completions, buffers the kernel picks for each receive, and descriptors and buffers registered once"; assertions stay on in release builds. — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md)
- rotor's io_uring backend requires **Linux 6.17 or later**; epoll is the fallback "where io_uring is refused"; kqueue on macOS. Not in v1: TLS, DNS, Unix sockets, process spawning, Windows, a `std.Io` adapter. "The Linux machine rotor is meant to run on in production has not been chosen". — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md)
- **uring** (`baskingspot/uring`): created 2026-11-15, v0.4.0, 39 commits, last push 2026-11-27, 3 stars, MIT, `minimum_zig_version = "0.17.0"`. README: "An io_uring completion loop for Zig: one ring, one tick, and a user_data type you define"; handler known at comptime; "Nothing allocates after `init`, and the loop never closes a descriptor, never frees a byte, and never rearms an operation"; deadlines ride `IORING_ENTER_EXT_ARG`; wraps every opcode std encodes, registered files/buffers/eventfd/NAPI, and `BufferGroup` with multishot receive; setup options include `single_issuer` and `defer_taskrun`. io_uring only. — [baskingspot/uring README](https://github.com/baskingspot/uring/blob/main/README.md)
- The primary author of baskingspot/uring (36 of 39 commits) is the same GitHub user who filed libxev issues #230–#233 in July 2026. — [baskingspot/uring contributors](https://github.com/baskingspot/uring/graphs/contributors), [libxev issue #233](https://github.com/mitchellh/libxev/issues/233)
- Smaller or dormant io_uring-first repositories found by search: `ianic/iox` (io_uring IO library, 79 commits, last push 2025-07-31), `ianic/lio` (2025-07-31), `ianic/httpd` (io_uring + kTLS static server, 2026-06-01), `rockorager/horizon` (io_uring HTTP server, 2025-05-28), `fndome/sws` (single-worker io_uring server, 2026-11-25, 2 stars). — [GitHub search: io_uring language:Zig](https://github.com/search?q=io_uring+language%3AZig+created%3A%3E%3D2025-01-01&type=repositories&s=stars)
- zio's README lists a CPython asyncio loop (blazio) built on `zio.ev`. — [zio README](https://github.com/lalinsky/zio/blob/main/README.md)

### Inferences
- No library with more than a handful of users combines: callback/completion API, zero allocation after startup, single-threaded design, and multishot/provided-buffer io_uring. The two that claim all four (rotor, baskingspot/uring) are weeks to months old, have one author each and 2–3 stars; adopting either means auditing and effectively co-owning it, which is the same cost as the current fork.
- rotor and baskingspot/uring are still useful as design references and as evidence: three independent parties (zio's author in January 2026, a libxev bug reporter in November 2026, rotor's author in September 2026) each wrote a new loop rather than extend libxev.
- rotor's Linux 6.17 floor shows what an uncompromising feature set costs in deployability; a proxy has to choose its own kernel floor deliberately.
- Stackful runtimes (tardy, zig-aio coro, zio.Runtime, std.Io.Evented) all pay a per-task stack, by heap or mmap. That model is incompatible with the proxy's "nothing after startup, state in pool slots" rule regardless of how well the library is maintained.

### Gaps
- rotor and baskingspot/uring source was not read; their feature and allocation claims are from READMEs only and are unverified.
- Bun's reasons for the Rust rewrite and for uSockets not using io_uring were not found in primary sources; only the repository state was verified.
- tardy's README does not publish benchmarks; none were found.
- I did not check Codeberg- or sourcehut-hosted Zig projects beyond iofthetiger, so a non-GitHub loop could have been missed.

## std.os.linux.IoUring in Zig 0.17: what the std wrapper gives a library author

### Takeaway
The 0.17.1 std wrapper covers ring setup, SQE preparation for essentially every networking opcode including multishot accept/recv, zero-copy send, direct descriptors and provided-buffer rings, and file/buffer/NAPI registration. A library author still has to write the loop policy and a handful of things liburing has but std lacks: timed waits via `EXT_ARG`, ring-fd registration, sync cancel, ring resize, futex/msg_ring/fixed-fd-install helpers, and the newest opcodes and setup flags.

### Cited Findings
- Ring lifecycle and queue access: `init`, `init_params` (caller-supplied `io_uring_params`, so any setup flag and `CQSIZE` can be set), `get_sqe` (returns `error.SubmissionQueueFull`), `submit`, `submit_and_wait`, `enter`, `flush_sq`, `sq_ready`, `cq_ready`, `copy_cqes` (batched copy, flushes on `IORING_SQ_CQ_OVERFLOW`), `copy_cqe`, `cq_ring_needs_flush`, `cqe_seen`, `cq_advance`. — `STD/os/linux/IoUring.zig:27-39,139-178,221-335`
- `init_params` asserts `cq_entries == 0` unless `IORING_SETUP_CQSIZE` is set, and maps `EINVAL` to `error.ArgumentsInvalid`. — `STD/os/linux/IoUring.zig:39-66`
- Networking helpers: `accept`, `accept_multishot`, `accept_direct`, `accept_multishot_direct`, `connect`, `recv` (with a buffer-selection variant), `send`, `send_zc`, `send_zc_fixed`, `recvmsg`, `sendmsg`, `sendmsg_zc`, `shutdown`, `socket`, `socket_direct`, `socket_direct_alloc`, `bind`, `listen`, `cmd_sock`, `setsockopt`, `getsockopt`. — `STD/os/linux/IoUring.zig:508-760,1001,1361-1486`
- SQE-level prep functions additionally include `prep_recv_multishot`, `prep_recvmsg_multishot`, `prep_multishot_accept`, `prep_multishot_accept_direct`, `prep_cancel_fd`, `prep_files_update`, `prep_files_update_alloc`, `prep_provide_buffers`, `prep_poll_update`, `prep_link_timeout`, `link_next`. — `STD/os/linux/io_uring_sqe.zig:129-676`
- Timeouts and cancel: `timeout`, `timeout_remove`, `link_timeout`, `poll_add`/`poll_remove`/`poll_update`, `cancel`. — `STD/os/linux/IoUring.zig:840-930,985`
- Registration: `register_files`, `register_files_update`, `register_files_sparse`, `register_file_alloc_range`, `register_eventfd`, `register_eventfd_async`, `register_napi`, `register_buffers`, `get_probe`, and the matching unregisters. — `STD/os/linux/IoUring.zig:1154-1348`
- Provided buffer rings: `BufferGroup` (init, `recv`, `recv_multishot`, `get`, `put`) plus the raw `setup_buf_ring`, `free_buf_ring`, `buf_ring_init`, `buf_ring_mask`, `buf_ring_add`, `buf_ring_advance`. — `STD/os/linux/IoUring.zig:1626-1853`
- `BufferGroup.init` takes an `Allocator` and allocates the buffer block and a `heads` array, and always registers with incremental consumption (`.inc = true`), tracking partially consumed buffers via `IORING_CQE_F_BUF_MORE`. — `STD/os/linux/IoUring.zig:1644-1661,1718-1736`
- Constants present: setup flags through `IORING_SETUP_NO_SQARRAY` (including `SINGLE_ISSUER`, `DEFER_TASKRUN`, `COOP_TASKRUN`, `TASKRUN_FLAG`, `NO_MMAP`, `REGISTERED_FD_ONLY`); `IORING_RECVSEND_BUNDLE`, `IORING_RECV_MULTISHOT`, `IORING_RECVSEND_POLL_FIRST`, `IORING_SEND_ZC_REPORT_USAGE`, `IORING_ACCEPT_MULTISHOT`; CQE flags `F_BUFFER`, `F_MORE`, `F_SOCK_NONEMPTY`, `F_NOTIF`, `F_BUF_MORE`, `F_SKIP`; `IORING_ENTER_EXT_ARG`, `IORING_ENTER_REGISTERED_RING`; the `io_uring_getevents_arg` struct. — `STD/os/linux.zig:7502-7559,7708-7736,7787-7798,7861-7865,8132`
- The opcode enum ends at `RECV_ZC` (after `FTRUNCATE`, `BIND`, `LISTEN`); the register enum runs through `REGISTER_RESIZE_RINGS` and `REGISTER_MEM_REGION`. — `STD/os/linux.zig:7646-7672,7897-7965`
- Missing as helpers (the constants may exist, the wrapper function does not): any wait with timeout via `IORING_ENTER_EXT_ARG` (`enter` takes only `to_submit, min_complete, flags`); `register_ring_fd`; sync cancel; ring resize; clone buffers; pbuf status; `msg_ring`; futex wait/wake; `fixed_fd_install`; `ftruncate`; `read_multishot`; bundle send/recv helpers. A search of `IoUring.zig` for these names returns nothing. — `STD/os/linux/IoUring.zig:178` and absence across the file
- Both zio and TigerBeetle hand-roll the `EXT_ARG` timed enter because std lacks it. — `ZIO/src/ev/backends/linux/io_uring.zig:1445-1464`, [tigerbeetle linux.zig L233-L290 @0aeb306](https://github.com/tigerbeetle/tigerbeetle/blob/0aeb306561365e21b97775c729bfc439f6c16d72/src/stdx/io/linux.zig#L233-L290)
- Missing constants: no `IORING_SETUP_HYBRID_IOPOLL`, no CQE/SQE "mixed" setup flags, no `IORING_ENTER_ABS_TIMER`/`NO_IOWAIT`/`EXT_ARG_REG`, no `IORING_FEAT_*` beyond `LINKED_FILE` in the block read, and no opcodes after `RECV_ZC` (searches for these names in `linux.zig` return nothing). — `STD/os/linux.zig:7502-7559,7861-7894`
- baskingspot/uring's README independently lists what std does not encode: "`msg_ring`, futex operations, `tee`, `madvise`, `openat2`, `timeout_update`, and a generic `URING_CMD`" and "Registration for personalities, restrictions, io-wq worker limits, `sync_cancel`, `clamp`, `pbuf_status`, and `files_update2`". — [baskingspot/uring README](https://github.com/baskingspot/uring/blob/main/README.md)
- The libxev fork's provided-buffer test uses the raw std functions directly (`setup_buf_ring(..., .{ .inc = false })`, `buf_ring_add`, `buf_ring_advance`) rather than `BufferGroup`. — `XEV/src/backend/io_uring.zig:1975-1985`

### Inferences
- A purpose-built io_uring loop on Zig 0.17 does not need to write SQE encoding, ring mmap handling, or buffer-ring registration: std supplies them. The library-specific work is the loop policy (submit/enter/reap ordering, SQ-full and CQ-overflow behaviour), completion lifecycle with multishot, timers, cancellation identity, and a ~50-line `enter` with `EXT_ARG`.
- `std.os.linux.IoUring.BufferGroup` is not usable as-is under a no-allocation-after-startup rule only in the sense that it allocates at init (acceptable) and forces incremental mode; a proxy wanting whole-buffer semantics uses the raw `setup_buf_ring` functions, as the fork already does.
- Features newer than roughly the Linux 6.15 uapi (opcodes after `RECV_ZC`, newer enter flags such as `NO_IOWAIT`) require the library to define its own constants.

### Gaps
- I did not diff std's constants against a specific liburing release header, so "missing versus current liburing" is established by absence of named symbols, not by a complete enumeration.
- `IORING_FEAT_*` constants were read only up to `LINKED_FILE`; later feature bits (for example `RECVSEND_BUNDLE`, `MIN_TIMEOUT`) were searched for by name and not found, but the full block was not printed.
- Whether 0.18-dev has extended the wrapper was not checked.

## Public benchmarks comparing Zig loops to each other or to libuv/tokio

### Takeaway
There are only two public, reproducible benchmark sets, both self-published by library authors in 2026: zio-benchmarks (zio vs tokio/Go/Asio/Photon, no libxev) and rotor's harness (rotor vs libuv and libxev as throughput ratios). No independent, third-party comparison of Zig event loops exists, and libxev has never published numbers.

### Cited Findings
- libxev's README: "I won't post specific benchmark results until I have a better environment to run them in. As a very broad generalization, you shouldn't notice a slowdown using libxev compared to other major event loops"; it ships ports of libuv benchmarks in `src/bench`. — [libxev README](https://github.com/mitchellh/libxev/blob/main/README.md), `XEV/README.md:86-98`
- zio-benchmarks (results committed 2026-07-16): bare-metal Intel Xeon E-2176G (6c/12t, 3.7–4.7 GHz), 62 GiB RAM, Ubuntu 24.04, kernel 6.8, glibc 2.39, performance governor; median ± stdev over 9 interleaved rounds; TCP driven by a Go load generator over loopback without core pinning. Engines: zio single- and multi-threaded (std.Io and native APIs, io_uring and epoll), tokio, Go, Asio, PhotonLibOS. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- zio-benchmarks TCP echo (msgs/s): `lat` zio-uring-st 43k ±1k, tokio 43k ±1k, go 41k ±1k, asio 35k ±1k; `many` (1000 conns) zio-uring-st 127k ±2k, zio-uring-mt 425k ±23k, tokio 421k ±21k, go 393k ±13k; `pipe` zio-uring-st 818k ±10k, zio-epoll-st 520k ±11k, tokio 940k ±49k, asio 846k ±17k, go 668k ±18k. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- zio-benchmarks bulk transfer (GB/s): single connection `send1` is 4.2–4.4 for zio (uring and epoll), go, tokio; 8 connections `send8` zio-uring-st 5.78, zio-uring-mt 14.17, zio-epoll-mt 17.64, tokio 16.65, go 15.15. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- zio-benchmarks in-process (single-threaded, ms, lower is better): queue ping-pong 1 pair zio-native 7.56, tokio 17.37, go 19.35; spawn 10k no-op tasks zio 2.0, tokio 4.57, go 16.10; 10k tasks sleeping 10 ms zio 54–55, tokio 17.36, go 28.61. — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md)
- rotor's harness (README table; runs dated 2026-09-22 in `docs/benchmarks.md`): each server runs one loop on one thread; cells are rotor's throughput divided by the other library's; Linux numbers are from GitHub-hosted 4-vCPU runners on Linux 6.17 with whichever CPU the run was given (AMD EPYC 9V74, Intel Xeon 6973P-C, or AMD EPYC 7763); macOS numbers from an Apple M1 Pro on kqueue. — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md), [rotor docs/benchmarks.md](https://github.com/c4milo/rotor/blob/main/docs/benchmarks.md)
- rotor vs libxev, TCP echo on Linux io_uring: 16 conns × 4 KiB 1.12 / 1.33 / undecided across the three CPUs; 64 conns × 4 KiB 1.04 / 1.27 / 1.08; 16 conns × 64 KiB 0.92 / 1.12 / undecided; 64 conns × 64 KiB 0.91 / 0.99 / undecided. vs libuv: 1.01–1.20 at 4 KiB, 0.95–1.05 at 64 KiB. — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md)
- rotor vs libxev, timer churn on Linux (EPYC 7763): 1.04 at 256 timers and 3.58 at 4,096 timers; on macOS 1.16 and 1.26. — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md)
- rotor's README states the caveat itself: "The Linux columns above come from GitHub-hosted runners" and "the ratios move with the processor"; cells are marked `undecided` when runs disagreed by 10% or more. — [rotor README](https://github.com/c4milo/rotor/blob/main/README.md)
- baskingspot/uring claims "about 3 ns per completion and two clock reads per idle pass" against an equivalent hand-written loop; no hardware or kernel is given in the README. — [baskingspot/uring README](https://github.com/baskingspot/uring/blob/main/README.md)
- A web search on 2026-11-28 for cross-library Zig event loop benchmarks returned no independent comparison; the search tool's own summary was "The results are thin and mostly self-reported, and I found no independent comparison." — [zio-benchmarks README](https://github.com/lalinsky/zio-benchmarks/blob/main/README.md) (only primary source surfaced)

### Inferences
- On the evidence available, the loop library is not the dominant term in TCP echo throughput: rotor, libxev and libuv sit within roughly ±20% of each other at 4 KiB and within noise at 64 KiB, and single-threaded zio on io_uring matches tokio and Go on single-connection latency. The measurable differences are in batching-sensitive cases (pipelined echo: io_uring 818k vs epoll 520k inside zio) and in timer implementation (kernel timeout per timer vs userspace structure at 4,096 timers: 3.58× on one machine).
- The 3.58× timer-churn gap against libxev on Linux is consistent with the source finding that libxev submits one `IORING_OP_TIMEOUT` per timer and a second SQE to reset it; a proxy with per-connection idle timers hits that path.
- Performance alone does not justify a purpose-built loop; the justification has to rest on features (multishot, provided buffers, CQ sizing), cancellation correctness, audit surface and maintenance control. Any performance claim for a new loop would need the team's own harness on its production kernel and hardware.

### Gaps
- No benchmark includes tardy, ourio, zig-aio, TigerBeetle's IO or `std.Io.Evented` against any other Zig loop.
- No public benchmark measures the features the proxy cares about (multishot recv with provided buffers vs one-shot recv, DEFER_TASKRUN on/off, CQ sizing under burst) in a Zig loop.
- rotor's detailed results file was only skimmed for environment metadata; absolute msgs/s, latency and memory rows were not extracted.
- zio-benchmarks used kernel 6.8, which predates several io_uring features (for example `SOCK_NONEMPTY` accept hints need 6.10, bundles 6.10), so it says nothing about newer-kernel behaviour.
- All numbers are author-run; none has been independently reproduced as far as I could find.
