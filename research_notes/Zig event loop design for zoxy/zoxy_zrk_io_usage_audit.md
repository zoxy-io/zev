# zoxy + zrk event-loop usage audit (local source, read-only)

Citation legend (all sources are files on disk or `git log` output; no web sources):
- `zoxy/…` = `/Users/floatdrop/github.com/zoxy-io/zoxy/…` (HEAD f8513f2, 2026-11-28; 855 commits)
- `zrk/…` = `/Users/floatdrop/github.com/zoxy-io/zrk/…` (HEAD 60f6e1b, v3.0.4; 163 commits)
- `libxev/…` = `zoxy/zig-pkg/libxev-0.0.0-86vtcxuDFAB_NXH5YretjkCVWx8-MGlWxZ4fp_GZ1C_7/…` (the pinned fork)
- `zio/…` = `zrk/zig-pkg/zio-0.20.1-xHbVVI0wLwDgE2dXWDCWH0UfCQYEhnBYHs1Td12oAGeR/…`
- `commit <sha>` = `git log -1 <sha>` in the named repo.

Counting conventions (stated once, used throughout):
- "code lines" = non-blank lines that do not start with `//`; "total lines" includes comments and blanks. Counted with small Python scripts over the files (function range = leading doc comment through the closing brace at the function's indentation).
- "non-test call site" = a line matching `<receiver ending in io>.<op>(` in a `src/` file outside `src/io/`, excluding `*_test.zig`, `Test*.zig`, `src/testing/`, and anything after the file's first top-level `test ` block. Calls routed through a wrapper (`server.upstreamRecv`, `shed.closeQuietly`) count once, at the wrapper.
- Scripts named `scratchpad/<name>.py` are throwaway counters kept in `/private/tmp/claude-501/-Users-floatdrop-github-com-zoxy-io-zev/45d82dce-0d66-4f08-9a7a-2f90d8277493/scratchpad/` (session-temporary; the method is described next to each number so it can be re-derived with grep/wc).
- Sizes: `src/` + `sim/` = 128,356 lines; `src/` alone 114,225; `src/` non-test 83,599; `sim/` 14,131 (`find … | xargs wc -l`).

## The contract: every operation in src/io/io.zig, classified, with call-site counts

### Takeaway
The seam is 47 required declarations (5 types + 42 functions): 14 completion-delivering async ops, 18 synchronous socket/buffer controls, 2 clocks, 2 loop controls and 6 process-level functions. Only 202 non-test call sites exist outside `src/io/`, 73 of them async ops; 18 functions have exactly one call site and one (`listenerAddress`) has none, while `nowNs` (53), `timerStart` (19), `shutdown` (18), `recv` (15), `fillRandom` (14), `send` (12) and `closeNow` (10) carry most of the traffic.

### Cited Findings
- `assertIoInterface` lists 47 names: `Socket, Listener, Completion, UdpSocket, DatagramCompletion` plus 42 functions — zoxy/src/io/io.zig:411-469 (counted by regex over the `required_decls` array).
- Contract rules stated in the header: "callbacks are comptime fn parameters in last position and run to completion" — zoxy/src/io/io.zig:7-8; "Completions are caller-owned … No op allocates, and an armed completion is never resubmitted" — zoxy/docs/DESIGN.md:206-209; "Plain ops. Single-shot accept, recv, send and connect, plus single-shot buffer-select (`recvGroup`)" — zoxy/docs/DESIGN.md:210-211; "A callback never suspends and never runs another callback inline" — zoxy/docs/DESIGN.md:212-214.
- Per-op table. Columns: class; non-test call sites outside `src/io/` (files). Obtained with `scratchpad/count_ops.py` (regex described above).

| op | class | sites (files) |
|---|---|---|
| `accept` | async | 2 (Server.zig, admin.zig) |
| `connect` | async | 5 (Server, http/consult, http/h2/origin_pool, http/proxy, net/health) |
| `connectCancel` | async cancel (2nd completion) | 3 (Server, h2/origin_pool, net/health) |
| `recv` | async | 15 (Server 5, proxy 3, admin, consult, h2/Connection, h2/origin_pool, health, pump, upstream_tls) |
| `recvGroup` | async (buffer-select) | 1 (http/proxy.zig) |
| `send` | async | 12 (Server 3, h2/origin_pool 2, admin, consult, h2/Connection, proxy, health, pump, upstream_tls) |
| `close` | async | 1 (admin.zig) |
| `logWrite` | async (file write) | 1 (access_log.zig) |
| `timerStart` | async / time | 19 (Server 7, h2/origin_pool 5, admin 2, health 2, upstream_tls 2, dns/resolver 1) |
| `timerCancel` | async cancel (2nd completion) | 7 (Server 2, health 2, admin, h2/origin_pool, resolver) |
| `recvFrom` | async (datagram) | 2 (h3/Endpoint, dns/resolver) |
| `sendTo` | async (datagram, GSO) | 2 (h3/Endpoint, dns/resolver) |
| `datagramCancel` | async cancel (2nd completion) | 2 (h3/Endpoint, dns/resolver) |
| `signalWait` | async, persistent, internal completion | 1 (Server) |
| `listen` / `listenClose` | sync control | 2 / 2 (Server, admin) |
| `listenerAddress` | sync control | 0 (only `src/io/` tests use it) |
| `bufferGroupSlice` / `Return` / `Count` / `Bytes` | sync control | 1 / 2 / 1 / 1 |
| `setNodelay` / `setLingerRst` | sync control | 1 / 2 |
| `shutdown` | sync control | 18 (Server 6, admin 3, proxy 3, relay 2, consult, h2/origin_pool, health, upstream_tls) |
| `closeNow` | sync control | 10 (Server 3, health 3, shed 2, h2/origin_pool, upstream_tls) |
| `peerAddress` / `localAddress` | sync control | 1 / 1 (Server) |
| `udpBind` / `udpAddress` / `udpSegmentsMax` / `udpClose` | sync control | 2 / 1 / 1 / 2 |
| `logReopen` | sync control (file) | 1 (access_log) |
| `nowNs` | time | 53 (Server 20, health 7, h3/driver 7, proxy 4, h2/origin_pool 4, admin 3, resolver 3, h3/Endpoint 2, consult, h2/Connection, Conn) |
| `nowWallNs` | time | 4 (Server 2, h2/origin_pool, upstream_tls) |
| `run` / `stop` | loop control | 1 (app.zig:298) / 1 (Server) |
| `alarmStart` / `alarmCancel` | process-level | 2 / 2 (Server) |
| `fillRandom` | process-level | 14 (h3/Endpoint 5, Server 4, resolver 2, h2/origin_pool, health, upstream_tls) |
| `abort` / `wantsOperatorDump` | process-level | 1 / 1 (Server) |
| `lastPressure` | diagnostic side channel | 1 (Server, read inside `witnessKernelPressure`, which itself has 47 call sites) |

- Totals from that table: 202 call sites; async ops 73; `Server.zig` alone has 73 lines containing an `io.<fn>(` call (`python3` count of `\bio\.[a-zA-Z]+\(` in zoxy/src/Server.zig).
- Functions with exactly one non-test call site (18): `recvGroup, bufferGroupSlice, bufferGroupCount, bufferGroupBytes, close, logWrite, logReopen, signalWait, setNodelay, peerAddress, localAddress, lastPressure, run, stop, abort, wantsOperatorDump, udpAddress, udpSegmentsMax`. `listenerAddress` has zero outside `src/io/` (`grep -rn listenerAddress` finds only src/io/{io,SimIo,XevIo,contract_test}.zig).
- Data ops are never cancelled; teardown forces them with `shutdown(2)`: "a send or recv is never canceled (§5) — shutting the socket down is what makes it complete" — zoxy/src/net/health.zig:780-784; "recv/send Canceled unreachable through the seam today: no caller cancels a data op (§5 cancels connects and timers only)" — zoxy/src/io/contract_test.zig:36-38; `ShutdownHow.read` exists to "Force an armed *recv* to completion while the connection stays writable (#247)" — zoxy/src/io/io.zig:221-229.
- Contract parts whose shape is explained in-source by libxev behaviour:
  - Cancels take a second caller-owned completion and deliver their own callback: "timer cancel consumes its second caller-owned completion" — zoxy/src/io/XevIo.zig:6-7; signatures zoxy/src/io/io.zig:16, 36, 92.
  - `lastPressure`: "libxev's own mapping funnels every unnamed errno through `posix.unexpectedErrno` and keeps nothing, so without that field this classification would have no input at all" — zoxy/src/io/XevIo.zig:1710-1713; fork commit "keep the raw errno on the Completion" — zoxy/build.zig.zon:52-53, 184-194 ("left a c10k run reporting 227,628 indistinguishable failures").
  - `nowNs` reaches into loop internals: "The io_uring backend does NOT refresh `cached_now` each tick … Reading the field raw would return the time of the last timer submission, arbitrarily stale" — zoxy/src/io/XevIo.zig:1848-1854, 1878-1890; "The hash pin (build.zig.zon) fixes the field layout reached into here" — XevIo.zig:1875.
  - `timerStart` takes ns but libxev timers take ms: `divCeil(delay_ns, ns_per_ms)` — zoxy/src/io/XevIo.zig:1379-1381.
  - "libxev's `.rearm` is never used for a timer, because it reuses the old absolute time" — zoxy/docs/DESIGN.md:252-253; XevIo.zig:3-6.
  - `peerAddress` is a separate `getpeername` because "the sockaddr libxev's accept op fills … is a bare `posix.sockaddr`, 16 bytes, so the kernel truncates every IPv6 peer into it" — zoxy/src/io/XevIo.zig:1321-1327.
  - `logWrite` is its own op because "the io_uring backend submits `send` for a TCP write, which a non-socket fd answers with ENOTSOCK" — zoxy/src/io/XevIo.zig:1282-1283; `logReopen` is synchronous because the async alternative "is a fork op (`IORING_OP_OPENAT` — the op union is closed, §4 pin policy)" — XevIo.zig:1253-1263.
  - `udpBind` is hand-written: "zoxy binds its UDP sockets itself rather than through the watcher's `bind`, which sets SO_REUSEPORT and SO_REUSEADDR" — zoxy/build.zig.zon:74-78.
  - `recvFrom` remaps EOF: "An empty datagram is legal, and libxev reports it as end of stream" — zoxy/src/io/XevIo.zig:2036-2038, 2070.
  - "Sockets stay blocking, which is libxev's io_uring choice" so data I/O must go through the ring — zoxy/docs/DESIGN.md:199; XevIo.zig:7-9.
- Doc drift the name-only check does not catch: the header documents `listen(io, address)` (zoxy/src/io/io.zig:11) while both backends take `(io, address, mode: ?Io.FileMode)` (zoxy/src/io/XevIo.zig:453).

### Inferences
- What the proxy needs from a loop is small and closed: single-shot stream ops (accept/connect/recv/send), one buffer-select recv, datagram recv/send with GSO, one file write, a monotonic per-tick clock, timers, an fd-level `shutdown` that forces armed ops to deliver, an eventfd-style wakeup, and cancel for connect/timer/datagram-recv only.
- Roughly a third of the function surface (the 18 single-use functions) exists for one caller each; a library need not model them as first-class loop features (e.g. async `close` is used only by the admin plane; every data-path close is `closeNow`).
- `listenerAddress` is dead weight outside the seam's own tests.

### Gaps
- Call sites reached through other receiver spellings or multi-line method chains would be missed by the regex; a spot check for non-`io.` receivers found only test files (`bed.sim_io.timerStart` etc.), so the under-count risk for non-test code looks small but is not zero.
- I did not count call sites inside `sim/` actors per op beyond the first pass (they are test populations, not the proxy).

## Adapter cost: what XevIo.zig is made of, the recv delivery path, completion sizes

### Takeaway
`XevIo.zig` is 2,395 lines (1,505 code): per-op callback adapters and error translation are 24% of total lines (33% of code lines), workarounds for libxev/backend differences 20%, and 39% is syscall code that has nothing to do with the loop (listen/bind/sockopt 20%, process utilities 19%). A recv result crosses five function layers and three lossy translations between the CQE and protocol logic.

### Cited Findings
- Line classification of zoxy/src/io/XevIo.zig by top-level declaration (script `scratchpad/xev_classify.py`; every declaration assigned to exactly one bucket; sum = 2,395):

| bucket | total lines | code lines | contents |
|---|---|---|---|
| A. per-op adapters + error translation | 582 (24.3%) | 489 (32.5%) | accept 44, connect 58, connectCancel 28, recv 38, recvGroup 58, send 44, logWrite 48, close 29, timerStart 28, timerCancel 25, signalWait 16, onNotifierWake 23, recvFrom 43, sendTo 53, datagramCancel 27, onCancelReaped 15 |
| B. libxev / backend-difference workarounds | 472 (19.7%) | 291 (19.3%) | `delivers_accept_cancel`+`reportsCanceled`+`mapAcceptError` 48, `submitPending` 35, `onOrphanedAccept` 21, `failConnect` 28, `recvGroupEmulated` 73, `loopCancel` 44, `recordPressure`/`lastPressure` + its comptime pin 51, `nowNs` 47, `sendSegmented`+`SegmentControl`+GSO consts 94, `clearArmedAccept` 10, backend-selection consts 21 |
| C. process/platform utilities | 445 (18.6%) | 187 (12.4%) | alarm watchdog 110, signal install/notify 88, log sink open/close/reopen 69, fd limit 59, fillRandom 55, nowWallNs 39, abort/dump 25 |
| D. synchronous socket syscalls | 488 (20.4%) | 300 (19.9%) | listen/listenUnix/listenIp/stale-socket handling 198, address decode (peer/local/bound) 93, listenClose+unlink 69 (its body also holds the two accept-cancel workaround arms), UDP bind/address/segments/close 61, sockopts/shutdown/closeNow/closeFd 57, listenerAddress 10 |
| E. loop setup, state, lifecycle, buffer-group management | 408 (17.0%) | 238 (15.8%) | init 74, initBufferGroup 54, initLoop 59, deinit 23, buffer group accessors 45, fields/types |

- Mechanical markers in the same file (grep counts): 17 `fn adapter(` closures; 19 `return .disarm`; 9 `@as(anyerror, …)` widenings (lines 688, 871, 980, 1110, 1194, 1933, 2069, 2135, 2194); 23 lines of comptime backend conditionals (`xev.backend`, `uses_buf_ring`, `needs_thread_pool`, `delivers_accept_cancel`, `@hasField`); 3 zero-delay timers used only to defer a delivery (lines 731, 909, 1062).
- Why the widenings exist: "each xev backend exposes a different ConnectError set (io_uring says TimedOut, kqueue says ConnectionTimedOut), and a switch may only name members" — zoxy/src/io/XevIo.zig:868-870; "kqueue's ReadError has no ConnectionResetByPeer" — XevIo.zig:977, 1109, 1191; "CompletionQueueOvercommitted exists only on io_uring" — XevIo.zig:687, 1932.
- `delivers_accept_cancel`: epoll "implements its `.cancel` as `stop_completion`, which drops the op without calling anything back, so a caller waiting for its accept waits forever (#203) and the seam owes the delivery" — zoxy/src/io/XevIo.zig:55-76; the synthesized delivery uses a zero-delay timer on the listener's cancel completion — XevIo.zig:717-739, 765-784. Root-cause narrative: zoxy commit 8f26cff ("10 of 10 runs, deterministic").
- `submitPending`: "libxev submits at the top of a tick and never inside its callback loop, so an accept armed from a callback is still queued when a `listenClose` later in that same tick cancels it — and cancelling a queued op only marks it dead: no completion, no callback" — zoxy/src/io/XevIo.zig:661-694 (fix commit 377ce9c).
- `failConnect`: socket-creation or address failures are delivered "asynchronously, via a zero-delay timer, so a callback never runs inline with the submission that asked for it" — zoxy/src/io/XevIo.zig:897-923.
- `loopCancel`: "The kqueue backend … never grew the convenience wrapper, so we build the completion by hand" — zoxy/src/io/XevIo.zig:2244-2286.
- `sendSegmented`: "libxev's UDP watcher writes no control message", so the UDP GSO `sendmsg` op, its msghdr/iov/cmsg and callback are built in the adapter — zoxy/src/io/XevIo.zig:2144-2209, 185-213.
- Dev backends differ in kind: "On kqueue and epoll, libxev runs `close` and file writes on its own thread pool" — zoxy/docs/DESIGN.md:217-219; XevIo.zig:40-45; provided buffers are emulated off io_uring (bind at arm time) — XevIo.zig:46-51, 1049-1120; `result_errno` exists on io_uring only so pressure is "unclassified" elsewhere — XevIo.zig:1714-1724.
- The fork carries seven commits over upstream: io_uring setup flags, CQ depth (`IORING_SETUP_CQSIZE`), raw errno on Completion, `recv_group`, a kqueue submit fix (upstream issues "#122 (2024) and #169 (2025), both open"), AF_UNIX connect, UDP sender decode — zoxy/build.zig.zon:43-62, 140-168.
- Layers for one stream recv on io_uring, CQE to protocol code:
  1. `Loop.tick_` copies CQEs into a 128-entry stack array and iterates — libxev/src/backend/io_uring.zig:167, 197-212.
  2. `Completion.invoke` stores `result_errno`/`result_flags`, switches on the op tag and builds a `Result` union, mapping `-errno` to an error set (`readResult`: only CANCELED, CONNRESET, NOBUFS named; everything else `posix.unexpectedErrno`) — libxev/src/backend/io_uring.zig:722-730, 885-914.
  3. The watcher's generated type-erased callback unwraps `r.recv` and re-materialises `(Userdata, loop, completion, TCP, ReadBuffer, ReadError!usize)` — libxev/src/watcher/stream.zig:556-584.
  4. The XevIo adapter recovers `*XevIo` with `@fieldParentPtr("loop", loop)`, calls `recordPressure`, discards the socket and buffer arguments, widens to `anyerror`, maps to the 4-member `Io.RecvError`, casts `usize→u32`, returns `.disarm` — zoxy/src/io/XevIo.zig:964-988.
  5. The application callback, e.g. the pump's `onRecv`, whose first two statements are bookkeeping: `stream.delivered(op, bit)` (generation assert + clear armed bit) and `if (server.exchangeOver(stream)) return;` — zoxy/src/net/pump.zig:247-251; zoxy/src/net/Stream.zig:1067-1071.
- Information lost on that path: the raw `res` is collapsed to an error set at layer 2 (recoverable only through the fork's `result_errno`, read at layer 4 into a single process-wide `last_pressure` that "is valid only inside a completion callback") — zoxy/src/io/XevIo.zig:138-143, 1697-1703; cqe flags are kept only by the fork's `result_flags`/`bufferId` — libxev/src/backend/io_uring.zig:670-679; xev's error set is collapsed again to `EndOfStream | Reset | Canceled | Unexpected` at layer 4 — zoxy/src/io/io.zig:260-266. A historic cost of this double mapping: EPIPE "fell through to `Unexpected` and spent months being counted as §8 kernel pressure" — zoxy/src/io/io.zig:319-329; XevIo.zig:1196-1202.
- Completion sizes: io_uring 152 bytes (test `expectEqual(152, @sizeOf(Completion))`, "128 before the `connect` op learned AF_UNIX") — libxev/src/backend/io_uring.zig:1227-1235; epoll 208 — libxev/src/backend/epoll.zig:1454-1460; kqueue only guarded `<= 256` — libxev/src/backend/kqueue.zig:1988-1993; zoxy's own record: "`Completion` grows 128 -> 152 bytes (io_uring) and 184 -> 208 (epoll). zoxy holds two per conn and four per stream, so the effective config's arena grows by 144 B x conn slots" — zoxy/build.zig.zon:129-136.
- Completions embedded per slot type (grep `IoType.Completion|DatagramCompletion` in non-test src):
  - Conn: 2 (`op_deadline`, `op_deadline_cancel`) — zoxy/src/net/Conn.zig:236-237.
  - Stream: 4 (`op_data_client_to_upstream`, `op_data_upstream_to_client`, `op_connect`, `op_connect_cancel`) — zoxy/src/net/Stream.zig:422-425.
  - Admin: 7 (accept, accept_retry, send, recv, deadline, deadline_cancel, close) — zoxy/src/admin.zig:74-83.
  - Health: checker 2 (`op_rest`, `op_rest_cancel`) + 6 per probe (connect, send, recv, deadline, call, cancel) — zoxy/src/net/health.zig:161-162, 242-256.
  - HTTP/2 origin connection: 4 (`op_io`, `op_send`, `op_timer`, `op_cancel`) — zoxy/src/http/h2/origin_pool.zig:322-325.
  - HTTPS origin session: 2 (`op_send`, `op_recv`) — zoxy/src/net/upstream_tls.zig:109-110.
  - QUIC endpoint: per receive 1 `DatagramCompletion` + 1 cancel `Completion` (×8), per send 1 `DatagramCompletion` (×32) — zoxy/src/http/h3/Endpoint.zig:97-114; zoxy/src/constants.zig:850-853.
  - Resolver: 2 (timer, timer_cancel) + per socket 1 datagram + 1 cancel + per query 1 datagram — zoxy/src/dns/resolver.zig:83-84, 101-102, 125.
  - Access log: 1 — zoxy/src/access_log.zig:432. Server: 4 (drain deadline, drain stuck, loop watchdog, upstream sweep) + 2 per listener (accept, retry) — zoxy/src/Server.zig:458-474, 543-547. Inside XevIo: 1 notifier completion + 1 cancel completion per listener — zoxy/src/io/XevIo.zig:132, 232.

### Inferences
- Per admitted connection on io_uring: 6 × 152 = 912 bytes of completions, of which 3 × 152 = 456 bytes exist for the timer, the timer's cancel and the connect's cancel (arithmetic on the cited sizes and counts).
- Buckets B+C+D (1,405 of 2,395 lines, 59%) are not "event loop adapter" work in the narrow sense; a purpose-built loop removes B, while C and D have to live somewhere regardless (see the platform question below).
- Bucket A would shrink but not vanish with a purpose-built loop: if the loop delivered `(userdata, result)` with a seam-shaped error set and raw errno, each 25–58-line adapter becomes a direct call; the 489 code lines are almost entirely re-shaping of arguments and errors.
- The single global `last_pressure` side channel is a consequence of losing errno in the result type; a result carrying errno makes it unnecessary.

### Gaps
- `@sizeOf(DatagramCompletion)` (xev.Completion + `xev.UDP.State` + msghdr/iov/address/cmsg, zoxy/src/io/XevIo.zig:185-199) is not stated in any comment or test; I did not compile to measure it.
- kqueue's exact `@sizeOf(Completion)` is not pinned anywhere (only the ≤ 256 guard).
- No measurement was taken of adapter CPU cost; the only profile statement found is that `copy_cqes` showed as ~17% of on-CPU but removing the copy "showed no win" (zoxy commit 57b3f66).

## Op bookkeeping duplication: every hand-rolled armed-set

### Takeaway
The lead is confirmed in substance but not in form: there are nine slot types that hand-roll "which of my completions are in flight, and may I release yet", implemented in five different styles; only two (Conn, Stream) use the exact `Op{completion, generation_at_submit}` + `Armed` + `arm/delivered/armedCount` shape. Generation checks exist only on those two pooled types.

### Cited Findings
- `generation_at_submit` appears only in Conn.zig and Stream.zig (`grep -c`: 3 each). `pub const Armed = packed struct` appears 5 times: Conn (u2), Stream (u4), Admin (u8), health Probe (u8), h2 origin Slot (u8) — zoxy/src/net/Conn.zig:411, zoxy/src/net/Stream.zig:906, zoxy/src/admin.zig:106, zoxy/src/net/health.zig:264, zoxy/src/http/h2/origin_pool.zig:330.
- Inventory (fields; generation check; how release-on-empty is enforced):

| # | slot type | bookkeeping form | generation check | release / quiescence rule |
|---|---|---|---|---|
| 1 | Conn — zoxy/src/net/Conn.zig:411-419, 496-535 | `Op{completion, generation_at_submit}` ×2; `Armed` u2 {deadline, deadline_cancel}; `arm` asserts `armedCount() <= conn_ops_max` and tracks a peak | yes, `delivered` asserts `op.generation_at_submit == conn.generation` | `continueTeardown` returns unless `conn.armedCount()==0 and conn.stream.armedCount()==0` and no shared stream armed — zoxy/src/Server.zig:4961-4962 |
| 2 | Stream — zoxy/src/net/Stream.zig:906-920, 1037-1075 | same shape, own type ("deliberately its own type: the generation recorded here is the *stream's*"); `Armed` u4 {2 data, connect, connect_cancel}; asserts `<= stream_ops_max` | yes | released with its conn, or `continueSharedStreamEnd` when `armedCount()==0` — zoxy/src/Server.zig:6931-6939 |
| 3 | Admin — zoxy/src/admin.zig:73-83, 106-115, 483-495 | bare completions ×7; `Armed` u8; `arm(bit)`/`disarm(bit)`/`armedCount` | no (singleton) | `maybeFinish`: `state == .closing and armedCount()==0`; `isQuiescent` — admin.zig:455-463, 478-481 |
| 4 | Health Probe — zoxy/src/net/health.zig:233-273, 308-310 | bare completions ×6; `armed: Armed` plus a second `canceled: Armed` set and `deadline_canceled_ns`; raw `probe.armed.x = true/false` (no helper) | no (static array) | `settle`: `if (probe.armedCount() != 0) return;` — health.zig:828-857 |
| 5 | Health Checker — zoxy/src/net/health.zig:155-162, 1118-1138 | two bools `armed_rest`, `armed_rest_cancel` + `canceled_rest`; `armedCount` sums probes | no | `continueStop` ladder; `isQuiescent` — health.zig:1110-1116, 1679-1719 |
| 6 | HTTP/2 origin Slot — zoxy/src/http/h2/origin_pool.zig:316-340 | bare completions ×4; `Armed` u8 with `any()`; extra `timer_cancel_sent`, `receiving`, `sending`; raw bit writes | no | `continueClose`: `if (slot.armed.any()) …return` — origin_pool.zig:1595-1622 |
| 7 | QUIC Endpoint — zoxy/src/http/h3/Endpoint.zig:91, 97-114 | per-op `armed: bool` / `cancel_armed: bool` plus an endpoint-wide `armed: u32` counter | no | `finishClose`: `if (endpoint.armed != 0) return;` — Endpoint.zig:180-187 |
| 8 | Resolver — zoxy/src/dns/resolver.zig:83-90, 101-105, 125-126 | bools `timer_armed`, `timer_cancel_armed`, `timer_canceled`, per-socket `receive_armed`/`cancel_armed`/`canceled`, per-query `send_armed`, plus `armed: u32` counter | no | `continueStop`: `if (resolver.armed != 0) return;` — resolver.zig:373-393 |
| 9 | Access log — zoxy/src/access_log.zig:428-432, 534-547 | one completion + `writing: bool` + `reopen_pending` | no | `isQuiescent`: `!writing and staging_len == 0` — access_log.zig:636-638 |

- Further, smaller instances of the same idea: Server's `upstream_sweep_armed: bool` (zoxy/src/Server.zig:474-475) and per-listener `accepting` flag (Server.zig:2629-2646); XevIo's own `ListenerEntry.armed_accept` (zoxy/src/io/XevIo.zig:231); the HTTPS-origin `Pending{completion, callback, delivering}` and h2-origin leg equivalents, which track a *virtual* op armed on a borrowed completion — zoxy/src/net/upstream_tls.zig:70-89; zoxy/src/http/h2/origin_pool.zig:396-425.
- Usage volume (non-test, regex counts): 29 `conn/stream.arm(&op, "bit")` calls and 29 matching `.delivered(` calls (Server 11, proxy 9, consult 3, pump 2, h2/Connection 2, h2/exchange 2); 14 `admin.arm/disarm`; 59 raw `armed… = true|false` assignments (health 19, resolver 15, h2/origin_pool 13, h3/Endpoint 9, Server 3); 16 `armed += / -= 1`; 56 `armedCount()` reads.
- Line totals for the bookkeeping helpers themselves: Conn+Stream `arm/delivered/armedCount` = 75 total / 43 code lines (Conn.zig:496-535, Stream.zig:1037-1075); admin `arm/disarm/armedCount/isQuiescent` = 15 lines; health `armedCount`×2 + `isQuiescent` = 31 lines.
- The invariant being protected: "A slot is released only when its armed-op set is empty … Every slot carries a generation, asserted on every delivery. The simulator asserts that no completion ever reaches a freed or reused slot" — zoxy/docs/DESIGN.md:577-592; pool generation bump on release — zoxy/src/mem/Pool.zig:94-101.
- The armed set doubles as the ring-budget proof: `arm` asserts the per-slot op peak "the CQ is sized as `conn_ops_max` per slot, so exceeding it here is the invariant violation the ring budget makes unreachable" — zoxy/src/net/Conn.zig:496-505; Stream.zig:1037-1047.

### Inferences
- Nine distinct copies (five with a packed `Armed` struct, four with ad-hoc bools/counters). The helper code is small (~120 lines); the real cost is the ~150 scattered arm/disarm statements (29+29+14+59+16 by the counts above) and the per-callback prelude (`delivered` + "am I tearing down?") repeated in each completion callback (a signature regex finds at least 28 distinct result-taking `on…` callbacks outside `src/io/`, plus the cancel/close callbacks).
- A library-owned "op set" (completions grouped under an owner, with an in-flight count, an optional owner generation checked at delivery, and a "drained" notification) would absorb all nine. It must keep three properties the code relies on: a per-owner static maximum that can be asserted (ring budget), bit-addressable "is op X armed" queries (used for decisions, e.g. zoxy/src/Server.zig:4744, 7099, 7137), and zero allocation.
- Disconfirming nuance: the armed bits are not only bookkeeping; they are read as protocol state in many places (`stream.armed.connect and !stream.armed.connect_cancel`), so a library cannot hide them entirely.

### Gaps
- I did not audit `sim/` actors or `src/testing/` helpers for the same pattern; they are test code but would also be clients of a shared helper.
- HTTP/2 downstream (`h2/Connection.zig`) and HTTP/3 connections reuse the Conn/Stream ops rather than their own; I verified that by the absence of other embedded completions (grep), not by reading those files in full.

## Timer machinery: users, protocols, race handling, and the ring budget

### Takeaway
On io_uring every libxev timer is a kernel `IORING_OP_TIMEOUT` SQE with its own CQE and every cancel is another SQE+CQE, so "move a deadline earlier" is a two-completion race the proxy handles by hand. Twelve timer roles exist: only one (the connection deadline) is ever cancelled in order to be re-armed earlier, one (the health-probe deadline) is cancelled on the normal path once a verdict is known, four are cancelled only at teardown/drain, six are never cancelled; five further call sites use a zero-delay timer purely as "deliver on the next tick". Half of each connection's ring budget (2 of 4 ops) is the deadline timer and its cancel.

### Cited Findings
- Timer implementation by backend: io_uring preps a kernel timeout per timer (`sqe.prep_timeout`) and removes it with `prep_timeout_remove` — libxev/src/backend/io_uring.zig:534-540, 261-279, 300-335; epoll and kqueue keep a userspace intrusive heap (`timers: TimerHeap`) — libxev/src/backend/epoll.zig:82, 104; libxev/src/backend/kqueue.zig:52, 84.
- libxev offers `timer_reset(c, c_cancel, …)`, which is still cancel-plus-re-arm through a second completion; its comment: "we COULD use IORING_TIMEOUT_UPDATE here … We don't right now" — libxev/src/backend/io_uring.zig:281-335. XevIo does not use it (only `io.timer.run` and `io.timer.cancel` appear — zoxy/src/io/XevIo.zig:731, 909, 1062, 1381, 1407).
- Design statement: "One deadline timer per connection, holding an absolute time. *Later:* moving a deadline later only stores the value. A timer that fires early re-arms for the remainder … *Earlier:* `rebaseTimer` cancels and re-arms … *Teardown* cancels the timer too." — zoxy/docs/DESIGN.md:250-257.
- All `timerStart` (19) / `timerCancel` (7) sites, by role:

| role | arm | cancel | protocol |
|---|---|---|---|
| Conn deadline | zoxy/src/Server.zig:7019 | :4764 (teardown), :7105 (re-base) | lazy tick-and-compare; cancel+re-arm to move earlier; cancel at teardown |
| Loop watchdog tick | Server.zig:1971 | never ("Nothing cancels this timer" :1991-1993) | re-armed from its own callback; refreshes `alarm(2)` |
| Drain deadline / tunnel drain | Server.zig:2051, :2088 | never (:2163, :2145) | one-shot, shared completion, mutually exclusive |
| Drain-stuck backstop | Server.zig:2182 | never | armed from the drain deadline's delivery |
| Parked-upstream sweep | Server.zig:2538 | never (:2550) | one timer for the whole pool, re-armed while anything is parked |
| Listener accept retry | Server.zig:2661 | never (:2685-2686) | backoff after ENFILE-class accept failure |
| Admin accept retry | zoxy/src/admin.zig:233 | never (:245-247) | same |
| Admin scrape deadline | admin.zig:424 | :389 | lazy compare; cancelled at close/teardown |
| Health probe deadline | zoxy/src/net/health.zig:353 | :870 | cancelled as soon as a verdict exists, and at drain |
| Health rest timer | health.zig:1652 | :1693 | cancelled only by drain |
| HTTP/2 origin conn timer | zoxy/src/http/h2/origin_pool.zig:1516, :1545 | :1607 | dial budget then idle window, lazy re-arm; cancelled at close, at most once (`timer_cancel_sent`) |
| Resolver timer | zoxy/src/dns/resolver.zig:430 | :380 | one timer at the earliest deadline clamped to `tickNs`; cancelled only by drain |
| Zero-delay "deliver later" | zoxy/src/net/upstream_tls.zig:483-484; origin_pool.zig:735, 1070, 1080 | never ("Nothing cancels a delivery") | posts a result for a virtual op onto the caller's completion |

- HTTP/3 has no timer of its own: QUIC's loss/idle timers are folded into the Conn deadline through `refreshDeadline` → `rebaseTimer` — zoxy/src/http/h3/driver.zig:318-389.
- The connection-deadline mechanics (functions that exist because the timer is a kernel op that cannot be moved): `armDeadline` 12 lines, `narrowDeadline` 35, `rebaseDeadline` 23, `rebaseTimer` 25, `onDeadline` 48, `onDeadlineRebase` 17, `onDeadlineCancel` 4, `cancelTeardownDeadline` 19, `rebaseExchangeDeadline` 9 = **192 total / 103 code lines** — zoxy/src/Server.zig:7015-7179, 7325-7328, 4754-4772, 6860-6868 (script `scratchpad/fnlines.py`). Policy that would stay regardless (`storeDeadline`, `storeExchangeDeadline`, `storeSharedDeadline`, `storeH2IdleDeadline`, `refreshH2Deadline`, `clearRequestDeadline`, `expireDeadline`, `expireHeadBudget`, `lifetimeOver`) = 218 total / 117 code lines — Server.zig:6788-6858, 6965-7013, 7181-7284.
- State that exists only for the kernel-timer protocol: `deadline_armed_ns` ("The target the deadline timer was last armed for … a caller deciding whether a new target needs a re-base compares against this") — zoxy/src/net/Conn.zig:70-74; `op_deadline_cancel` and `Armed.deadline_cancel` — Conn.zig:237, 413.
- The race, in the code's words: "This cancel and the timer's own Canceled delivery both land; whichever arrives second (its sibling op now free) re-arms at the stored target" — zoxy/src/Server.zig:7163-7168; "A rebase cancel (§8) in flight owns the re-arm — it is still matching against this very completion, so no path here may arm a fresh timer for it to find" — Server.zig:7130-7137; "a second cancel would double-arm the op" — Server.zig:7095-7099.
- Defects traced to this protocol in history: zoxy commit 6143407 ("Guard the deadline expiry behind the rebase cancel (#65)" — "2000 undirected seeds missed it"); zoxy commit a074f78 ("a retry may find its deadline mid-rebase, not missing (#253)" — "reaching it needs three completions to interleave one specific way. That is why 4096 seeds never produced one and a million-seed shard did"); zoxy commit 49faa6c ("a stale yield corrupted the ring … the same Completion address submitted while still in the ring").
- Measured cost of kernel-timer re-basing: "QUIC moves a connection's deadline on nearly every packet … At 2k req/s on 200 connections it re-based 5.2 times a request, and io_uring's timeout removal was 13% of the process"; after adding `deadline_armed_ns` and a 1/16 slack heuristic "1.6 re-bases a request remain" — zoxy commit 485f8ab; heuristic at zoxy/src/http/h3/driver.zig:378-389.
- Other timer-cancel race handling outside Conn: health probe `armCancelDeadline` 20 lines + the raced-fire branch and `deadline_canceled_ns` tie logic in `onProbeDeadline` (42 lines, counter `health_probe_deadline_raced`) — zoxy/src/net/health.zig:725-766, 859-878, 233-241; rest timer `onRestCancel` + `canceled_rest` — health.zig:152-160, 1670-1677, 1689-1702; h2 origin `timer_cancel_sent` ("a timer whose completion is lost would otherwise turn every cancel's completion into the next cancel, a spin no virtual time passes in") — zoxy/src/http/h2/origin_pool.zig:316-321, 1597-1612; resolver `onTimerCancel`, `timer_canceled` — zoxy/src/dns/resolver.zig:85-87, 376-381, 395-401; admin `cancelDeadline`/`onDeadlineCancel` — zoxy/src/admin.zig:386-396, 411-414.
- Ring budget: `conn_ops_max = 2` ("The deadline and its cancel are all that is left here") and `stream_ops_max = 2` — zoxy/src/constants.zig:692-729; `inFlightOps` = conn_slots×2 + stream_slots×2 + 2×(listeners+admin) + admin 3 + access log 1 + probes×3 + 4 singletons (signal wake, drain timer, sweep, watchdog tick) + h2 origin conns×4 + QUIC endpoints×48 + resolver ops — constants.zig:1648-1702; the ceiling: "At a ⅞ fill of 65536 CQ entries, the 58 fixed ops … yields (57344 − 58) / 4 = 14321 conn slots" — zoxy/docs/DESIGN.md:535-542; comptime-asserted at constants.zig:2114-2133 (`conn_slots_max: u32 = 14321`, constants.zig:59).
- Timer-related shares inside the fixed terms: admin conn 3 = "the send, the deadline, and the deadline-cancel co-armed" — constants.zig:25-35; probe 3 = "one leg + the deadline + one cancel" — zoxy/src/net/health.zig:258-263; listener 2 = "its armed accept — or the accept-retry backoff timer — plus the async cancel that reaps it" — constants.zig:1618-1620; resolver `2 * sockets + queries + 2` where the `+2` is "the refresh timer with its cancel" — constants.zig:1687-1698.

### Inferences
- With synchronous userspace timers (start/reset/stop, no completion, no `Canceled` delivery), the connection deadline reduces to `storeDeadline` + `timer.reset(conn.deadline_ns)` + an `onDeadline` that only runs `expireDeadline`. Removed outright: `rebaseTimer`'s cancel path, `onDeadlineRebase`, `onDeadlineCancel`, `cancelTeardownDeadline` (becomes a synchronous stop), the `deadline_cancel` guards and the `Canceled` branch in `onDeadline`, `deadline_armed_ns`, `op_deadline_cancel`, `Armed.deadline_cancel`. Estimate: 150–190 of the 192 mechanics lines in Server.zig, plus roughly 100 more lines across health, origin pool, resolver and admin (estimate: sum of the function ranges cited above; not separately scripted).
- Teardown would stop waiting on timer deliveries: the Conn's own armed set becomes empty by construction, so only the stream's ops gate release.
- The lazy "fire early, compare, re-arm for the remainder" scheme could remain as an optimisation (it avoids a timer-structure update per relayed chunk — zoxy/src/net/pump.zig:358-364), but it would no longer be required for correctness.
- Ring budget without kernel timers (my arithmetic on the cited closed form, not a number from the repo): per-connection divisor 4 → 2; fixed terms drop the drain timer, sweep and watchdog tick (−3), the admin deadline and its cancel (−2), and per probe the deadline and, when no connect is cancelled, its cancel. The CQ-derived ceiling would roughly double (≈ (57344 − ~37) / 2 ≈ 28,650), at which point other ceilings bind first: `buffer_group_entries_max = 1 << 15` (constants.zig:1771) and the fd budget of 2 fds per conn slot (zoxy/docs/DESIGN.md:548).
- The five zero-delay timers outside `src/io/` and three inside it are a missing "post a completion to the next tick" primitive, currently paid for with a kernel timeout SQE each on io_uring.
- Disconfirming points: (1) six of twelve timer roles are never cancelled and cost nothing in complexity today — the pain is concentrated in the one timer that moves earlier and in drain-time cancels; (2) libxev's own epoll/kqueue backends already run timers in userspace, so the mismatch is specific to its io_uring backend; (3) `IORING_TIMEOUT_UPDATE` exists in the kernel and could remove the cancel+re-arm race without leaving kernel timers (libxev chose not to use it), so "userspace timers" is one fix among two.

### Gaps
- The loop watchdog's contract is "the loop must deliver a timer" (zoxy/src/Server.zig:1940-1952); I found no statement on whether a userspace timer firing would be accepted as equivalent proof of loop liveness.
- No profile data for timer SQE cost on the HTTP/1.1 or L4 paths was found; the 13% figure is HTTP/3-specific.
- I did not count test lines devoted to these races (regression tests for #65, #253 exist per the commit messages).

## Cancel machinery: every cancel op, its second completion, and the invariants relied on

### Takeaway
There are four cancel kinds (connect, timer, datagram, and the listener's internal accept cancel) at 12 application call sites plus one inside the seam. Each costs a second completion, a callback that exists only to hear "the cancel finished", an armed bit, and usually a "cancel already sent" flag; stream data ops are never cancelled.

### Cited Findings
- Call sites: `connectCancel` — zoxy/src/Server.zig:7295, zoxy/src/net/health.zig:885, zoxy/src/http/h2/origin_pool.zig:1582; `timerCancel` — Server.zig:4764, 7105, zoxy/src/admin.zig:389, health.zig:870, 1693, origin_pool.zig:1607, zoxy/src/dns/resolver.zig:380; `datagramCancel` — zoxy/src/http/h3/Endpoint.zig:172, resolver.zig:387; internal accept cancel — zoxy/src/io/XevIo.zig:700-740.
- Second completions that exist only to carry a cancel: Conn `op_deadline_cancel`; Stream `op_connect_cancel`; Admin `op_deadline_cancel`; Probe `op_cancel` ("The one cancel completion, reused across this probe's targets — legal because a probe's cancels are serialized") — health.zig:253-256; Checker `op_rest_cancel`; h2 origin Slot `op_cancel` ("One cancel at a time rides `op_cancel`: the dial's first, then the timer's") — origin_pool.zig:1595-1596; Resolver `timer_cancel` + one per socket; QUIC Endpoint one per receive (8 per endpoint); XevIo `ListenerEntry.cancel_completion`.
- Callbacks that exist only to receive a cancel's own completion (11): `onDeadlineCancel`, `onDeadlineRebase`, `onConnectCancel` (Server.zig:7325, 7169, 7304); admin `onDeadlineCancel` (admin.zig:411); `onProbeCancel`, `onRestCancel` (health.zig:768, 1670); `onCancel` (origin_pool.zig:1587); `onTimerCancel`, `onReceiveCancel` (resolver.zig:395, 403); `onReceiveCancel` (Endpoint.zig:218); `onCancelReaped` (XevIo.zig:2288). Nine of the eleven only clear a bit and re-enter a `continue…`/`settle` routine; `onDeadlineRebase` additionally re-arms the timer and `onConnectCancel` routes a consult or checks the pending verdict.
- Armed bits/flags for cancels (9): `Conn.Armed.deadline_cancel`, `Stream.Armed.connect_cancel`, `Admin.Armed.deadline_cancel`, `Probe.Armed.cancel`, `armed_rest_cancel`, `Slot.Armed.cancel`, `timer_cancel_armed`, resolver `Socket.cancel_armed`, Endpoint `Receive.cancel_armed`. "Cancel already spent" flags (6): `Probe.canceled`, `canceled_rest`, `timer_cancel_sent`, `timer_canceled`, resolver `Socket.canceled`, `deadline_canceled_ns`.
- Ring-budget charge for cancels: Stream peak "a dial and its cancel" — zoxy/src/net/Stream.zig:897-911; QUIC endpoint `2 * quic_endpoint_receives + quic_endpoint_sends` (a cancel per receive) — zoxy/src/constants.zig:1700-1702; resolver `2 * sockets` — constants.zig:1687-1698; listener `2 *` — constants.zig:1618-1620, 1673.
- Invariants callers state and rely on:
  - Every op reaches a terminal completion, including a cancelled or failed-to-start one: "a black-holed dial must still reach a terminal completion or its slot could never be released" — zoxy/src/io/io.zig:16-18; XevIo.zig:842-853, 897-901.
  - A cancel racing completion is legal and silent: "NotFound: the connect already completed — a legal race" — XevIo.zig:945-946, 1416-1417, 2230-2231.
  - A cancel in flight must not be able to match a freshly re-armed op on the same completion: zoxy/src/Server.zig:7068-7071, 7130-7137, 7152-7158, 7196-7198.
  - Never submit a second cancel for the same op ("would double-arm the op"): Server.zig:4742-4746, 4754-4758, 7095-7099; health.zig:233-240, 895-905.
  - A callback never runs inline with the call that armed or cancelled: XevIo.zig:718-726, 897-901; "A synchronous callback here would re-enter the caller from the middle of its own drain".
  - A cancelled op's result may be either success or `Canceled`, and the caller must handle both (e.g. a connect that succeeds during teardown yields a socket that must be closed) — zoxy/src/net/health.zig:415-440; zoxy/src/http/proxy.zig:523-538 (same capture-then-release shape for a ring buffer).
  - A lost completion is a liveness hazard that needs its own bound: `timer_cancel_sent` (origin_pool.zig:316-321), the drain-stuck backstop and `alarm(2)` watchdog (zoxy/src/Server.zig:2173-2181; zoxy/src/io/XevIo.zig:1453-1467).

### Inferences
- For connect and datagram-recv cancels the second completion is not strictly a libxev artefact: io_uring's `ASYNC_CANCEL` produces its own CQE. What a library can remove is the *application-visible* half: own the cancel SQE internally, drop its result, and guarantee exactly one terminal callback on the target op. That would delete 11 callbacks, 9 armed bits and most of the 6 "already cancelled" flags, while the CQ budget would still have to count the cancel's CQE unless the library suppresses it (kernel `CQE_SKIP_SUCCESS`; my knowledge, not stated in the repos).
- Timer cancels disappear entirely with userspace timers (previous question), which is 7 of the 12 application cancel sites.
- The "exactly one terminal delivery per armed op, never inline" rule is the property every caller is written against; a replacement loop must make it a hard guarantee on every backend, since #203 was precisely a backend that did not.

### Gaps
- Whether any caller depends on the *order* of the cancel's completion relative to the target's is only documented for the deadline re-base ("whichever arrives second"); I did not find a general statement.

## Teardown: "teardown is a state", and how much of it is generic

### Takeaway
Every slot type implements the same skeleton — mark a terminal state, force every armed op to deliver (shutdown for data ops, cancel for connect/timer/datagram), re-enter a `continue…` function from every completion callback, and when the armed set is empty close fds synchronously and release. The generic "wait for drained, then release" part is small per type but is re-implemented seven times and threaded through every completion callback; the protocol-specific part (what to release, in what order, what to log) is larger.

### Cited Findings
- The rule: "Teardown is a *state*, not an event. It shuts down the sockets so a pending recv completes, then cancels the timer and any in-flight dial … The last completion closes the fds synchronously and releases the slot" — zoxy/docs/DESIGN.md:577-588.
- Conn/Stream: `beginTeardown` (44 lines: shutdown both sockets or RST/TLS-alert exception, cancel connect if armed and not already cancelling, quiesce shared streams, cancel deadline, `continueTeardown`) — zoxy/src/Server.zig:4709-4752; `continueTeardown` (61 lines; the generic gate is lines 4961-4969, the rest is closes, consult/pool releases, pick completion, access-log emit, policy completion, `releaseConn`, `maybeStopAfterDrain`) — Server.zig:4940-5000; `releasePooledResources` (81 lines, entirely protocol-specific ordering) — Server.zig:4858-4938.
- Callback prelude: every exchange completion opens with `exchangeOver`/`exchangeEnding` ("the shape every completion on an exchange's op opens with") — Server.zig:6956-6963; counts: `exchangeOver(` 13, `exchangeEnding(` 10, `isTearingDown()` 32, `continueTeardown(` 24, `beginTeardown(` 56 non-test occurrences (regex count).
- Equivalents: admin `beginClose`/`beginTeardown`/`continueTeardown`/`submitClose`/`onClose`/`maybeFinish` = 53 lines — zoxy/src/admin.zig:352-409, 453-463; health `beginStop` + checker `continueStop` + probe `continueStop` + `endArmedLeg` + `closeSocket` + `settle` ≈ 168 lines — zoxy/src/net/health.zig:780-857, 895-922, 1086-1108, 1679-1719; h2 origin `close`/`onCancel`/`continueClose` = 50 lines — zoxy/src/http/h2/origin_pool.zig:1571-1622; resolver `beginStop`/`continueStop` + two cancel callbacks = 58 lines — zoxy/src/dns/resolver.zig:334-410; QUIC endpoint `close`/`finishClose`/`onReceiveCancel` = 32 lines — zoxy/src/http/h3/Endpoint.zig:162-187, 218-224; shared-stream end `quiesceSharedStream`/`continueSharedStreamEnd`/`sharedStreamsArmed` = 41 lines — Server.zig:6912-6954; access log `isQuiescent` — zoxy/src/access_log.zig:636-638.
- Process-level drain is the same pattern one level up: `maybeStopAfterDrain` is called from 11 sites in 7 files (each plane's "I just became quiescent"), and stops the loop only when every plane reports quiescent — zoxy/src/Server.zig:2451-2507; the stuck-drain report names "which plane is stuck" — zoxy commit 8f26cff.
- Non-generic exceptions the skeleton must tolerate: an owed TLS `bad_record_mac` keeps the write side open and the timer armed during teardown — Server.zig:4713-4724, 4814-4856; an HTTP/3 slot being driven defers release — Server.zig:4963-4969; close-with-RST skips shutdown — Server.zig:4725-4735; closes are synchronous and deliberately not ring ops ("Serializing them behind the drain is what cut this budget from five") — zoxy/src/constants.zig:708-714.

### Inferences
- Generic portion per slot type is roughly: one state flag, one "force everything" routine (N conditional shutdown/cancel calls), one gate (`if armed != 0 return`), and one line in each completion callback. Summed over the seven implementations that is on the order of 150–250 lines plus ~80 call-site preludes (estimate from the function sizes and occurrence counts above).
- A library could absorb: tracking the in-flight set per owner, "cancel/force all in-flight ops of this owner", and a single `onDrained(owner)` callback. It could not absorb: the decision of *how* to force (shutdown vs cancel vs RST vs "flush the alert first"), the release order, or the cross-slot dependency (conn waits on its stream and on shared streams).
- Because completion callbacks must still run during teardown (they hold results such as an accepted socket or a bound provided buffer that must be returned — zoxy/src/http/proxy.zig:523-538), "drop callbacks after close" semantics would not fit; delivery-with-a-flag does.

### Gaps
- I did not read `h2/Connection.zig` and `h3/driver.zig` teardown paths line by line; they route into `Server.beginTeardown`/`continueTeardown` (grep counts above) but may contain additional forcing logic.

## Receive/send shape: relay, head ring, and where multishot / bundles / zero-copy would fit or conflict

### Takeaway
All stream I/O is single-shot with one op per direction over caller-owned fixed buffers, strictly recv → send → recv; the only kernel-provided buffers are the single-shot head ring used for idle keep-alive density. Multishot receive conflicts with the relay's backpressure and with head accumulation, and with the "one CQE per armed op" budget; it fits the always-re-armed sites (accept, QUIC/DNS datagram receives) much better.

### Cited Findings
- Relay shape: "strict recv → send → recv in each direction, over one fixed buffer each. The next chunk is never read before the current one is fully written. A slow side therefore stalls the fast side through TCP flow control, and memory per connection is constant" — zoxy/docs/DESIGN.md:683-689; implementation: `armRecv` → `onRecv` → `armSend` → `onSend` (short sends resume via `sendSlice`) → `armRecv`, one `Op` per direction selected by the direction tag — zoxy/src/net/pump.zig:1-13, 225-244, 247-306, 309-371.
- Buffer ownership: relay buffers are pool slots, "2 × `relay_buffer_bytes` (16 KiB; 1–32 KiB)", held for an L4 connection's life or one L7 body relay — zoxy/docs/DESIGN.md:443, 470-473; TLS reads/writes go through engine buffers via the pump's transform hooks — pump.zig:39-55; an idle L7 connection holds "a conn slot and a stream, nothing more" — DESIGN.md:460-464.
- The upstream side of a pump may be a virtual op: `upstreamSend`/`upstreamRecv` dispatch to a raw socket, an HTTPS session, or an HTTP/2 origin leg, each of which later delivers on the caller's completion via a zero-delay timer — zoxy/src/Server.zig:1242-1264; zoxy/src/http/h2/origin_pool.zig:396-425, 1063-1081; zoxy/src/net/upstream_tls.zig:472-486.
- Head ring: `recvGroup` is armed with no buffer on fresh and kept-alive connections — zoxy/src/http/proxy.zig:481-498; on delivery the id is recorded (`head_buffers_in_use`), bytes read via `bufferGroupSlice` — proxy.zig:423-443; zoxy/src/Server.zig:3401-3402; if the head is incomplete the *continuation* is a plain `recv` into the free space of the same bound buffer — proxy.zig:454-462, 500-517; returned via `bufferGroupReturn` at the keep-alive turnaround or teardown — Server.zig:3406-3427, 4898-4902; exhaustion (`NoBuffers`) sheds with a 503 — proxy.zig:542-550; a delivery that raced teardown returns the buffer directly — proxy.zig:523-538. The seam tracks checkout itself because "The kernel cannot observe a double return" — zoxy/src/io/XevIo.zig:158-162, 1149-1155. The ring is registered with `.inc = false` — XevIo.zig:337-342. Capacity and size are asserted equal between Server and backend — Server.zig:747-748.
- Accept: single-shot, re-armed first thing in `onAccept` before admission; on kernel pressure it backs off through a timer instead of re-arming — zoxy/src/Server.zig:2629-2681.
- Datagrams: a QUIC endpoint keeps "8 receives and 32 sends in flight", each receive with its own 1-datagram buffer, completion, msghdr state and cancel completion, re-armed from its callback; sends use UDP GSO (`sendTo` with a segment size, up to 16 datagrams per op) — zoxy/src/http/h3/Endpoint.zig:97-114, 191-216, 618-627; zoxy/docs/DESIGN.md:452; zoxy/src/io/io.zig:86-91.
- Budget rule that any multi-CQE op touches: "CQ overflow is unreachable. The in-flight op count is a closed form (§5) and must fit ⅞ of the CQ … So libxev reporting an overcommitted CQ is a broken invariant, and it panics" — zoxy/docs/DESIGN.md:227-230; zoxy/src/io/XevIo.zig:683-691, 1931-1938.
- Prior consideration of multishot recv in the repo: it "was parked pending 'a recv-submission-bound workload (many mostly-idle connections)', and a 10k-connection run now holds ~20k req/s at 0.8-0.9 of a 1-CPU quota, ~87% kernel … The 2-4% that parked it came from a best-case echo microbench … Flagged measure-before-designing: two optimization priors were refuted by measurement the same day" — zoxy commit c50d1fc (2026-07-27).
- No current source or design text mentions multishot, `SEND_ZC`, bundles, registered files/buffers, linked timeouts or SQPOLL (`grep -rnEi "multishot|SEND_ZC|zerocopy|bundle|fixed file|LINK_TIMEOUT|sqpoll"` over src, sim, docs, build files returns only unrelated "CA bundle" hits).

### Inferences
- Multishot recv on the relay conflicts with three stated properties: (1) backpressure/constant memory (it keeps reading while a send is outstanding); (2) pool accounting (`relay_buffers` bounds L4 concurrency; kernel-selected buffers would move that bound into a ring whose exhaustion is a new shed rung); (3) the closed-form CQ budget, which assumes one CQE per armed op. A closed form still exists for multishot-with-provided-buffers (undelivered success CQEs ≤ buffers in the group), but it is a different formula.
- Multishot recv on request heads conflicts with contiguous accumulation: each delivery lands in a different ring buffer, whereas the parser re-parses one growing buffer; it would need copying or incremental buffer rings.
- Plausible fits: multishot accept (the accept is always re-armed unless draining; error termination maps onto the existing retry timer) and multishot `recvmsg` for the QUIC endpoint and resolver sockets (process-lifetime sockets, always re-armed, and it would remove 8 receive completions + 8 cancel completions per endpoint in favour of one op and one cancel).
- Zero-copy send conflicts mildly: it yields a second (notification) CQE per send and the buffer may not be reused until it arrives, so the "send completed → arm next recv into the same buffer" step would need an extra state and the per-stream op budget would count the notification; payloads are capped at 16–32 KiB chunks, where the benefit is doubtful. Send bundles have no obvious home because each direction has exactly one buffer in flight.
- The head ring already captures the main density benefit of provided buffers (idle sockets pin no memory); what a library could add is first-class ownership tracking (the seam re-implements checkout tracking) and a non-emulated story for non-io_uring backends.

### Gaps
- No measurements exist in the repo for multishot accept/recvmsg or zero-copy send; the only data point is the commit message above.
- I did not verify kernel-version constraints for these features against the project's stated floor (provided-buffer rings need 5.19 — zoxy/docs/DESIGN.md:234-237).

## The simulator seam: SimIo, the contract suite, and what is generic

### Takeaway
`SimIo.zig` is 2,745 lines (1,852 code) and is a complete second backend: a pending-op list with a PRNG-driven batch scheduler, a virtual clock, virtual TCP and UDP networks with fault injection, and twins of the proxy-specific seam functions. About 70% of it is generic event-loop/network simulation that could live in a library; `assertIoInterface` checks names only.

### Cited Findings
- Self-description: "virtual sockets, a virtual clock, and a seeded adversarial scheduler running the real data path single-threaded with no real fds. All nondeterminism flows from one PRNG … delivers completions in PRNG-permuted bounded batches without refreshing the clock mid-batch … splits reads and writes down to one byte, delays/refuses/black-holes/pressure-fails connects, and injects resets between batches" — zoxy/src/io/SimIo.zig:1-12.
- Line classification of SimIo.zig by declaration (script `scratchpad/sim_classify.py`):

| bucket | total | code |
|---|---|---|
| Scheduler, pending queue, virtual clock, run loop, completion/op/result types, timers | 731 (26.6%) | 515 |
| Virtual TCP: sockets with generations, listeners, accept queues, byte rings, connect fates, shutdown/close | 699 (25.5%) | 541 |
| Virtual UDP network: datagram queue, drop/duplicate/corrupt/delay/rebind, GSO | 460 (16.8%) | 362 |
| Fault-injection and inspection API for tests | 237 (8.6%) | 125 |
| Provided-buffer group twin | 99 (3.6%) | 72 |
| Proxy/platform-specific: log sink, alarm watchdog, signals, abort, pressure cause, wall clock, key stream | 336 (12.2%) | 170 |
| Struct fields and small constants (not split) | 183 (6.7%) | 67 |

- Core mechanics: `Completion {op, ready_at_ns, pending_index, userdata, callback, state, dropped}` and a 14-member `OpKind` — SimIo.zig:382-432; `run` loop: fire alarm if due, deliver due signals, land datagrams, collect ready ops, if none advance the virtual clock to the earliest wake (+jitter) or return `error.Deadlock`, else deliver a shuffled random-sized batch, then maybe inject a reset / kernel pressure — SimIo.zig:1631-1690; `deliverBatch`: "The clock deliberately does not advance inside the batch" — SimIo.zig:2218-2231; readiness per op kind — SimIo.zig:2164-2216.
- Adversary knobs (partial I/O, inbox size, connect delay/refuse/blackhole/pressure, reset %, kernel-pressure %, log stall, batch size, UDP drop/dup/corrupt/delay/rebind) — SimIo.zig:297-344.
- Capabilities production cannot express: ops "the backend took and will never deliver" (`dropPendingOps`, `armDropNext`) to model #203-class lost completions — SimIo.zig:388-392, 1332-1380; a seeded `fillRandom` so "a handshake [is] replayable" — zoxy/src/io/io.zig:56-58; `abort` recorded instead of exiting — io.zig:64-67.
- Test-only SimIo API usage by tests and the sim harness (regex counts over src + sim): `sinkBytes` 31, `scheduleSignal` 16, `abortedWith` 11, `blackholeAddress` 9, `setPressureCause` 7, `injectConnectError` 7, `injectSetOptionError` 5, `dropPendingOps` 5, `alarmFired` 4, others ≤ 3. SimIo exposes 24 public functions outside the contract; XevIo exposes 11.
- Scale of what sits on the seam: `sim/` is 14,131 lines (Harness.zig 5,802); `src/*_test.zig` total 25,599 lines, "directed suites, mostly over SimIo (14 files)" — zoxy/docs/DESIGN.md:2066; the gate runs 4,096 seeds per change and 10 × 100k nightly — DESIGN.md:1628.
- Contract suite: zoxy/src/io/contract_test.zig is 1,883 lines, 35 tests = 13 `contract:` (six generic scenarios each run on both backends — echo :275/:295, provided-buffer group :467/:486, fillRandom :540/:549, read-half shutdown :1515/:1524, datagram echo :1657/:1672, segmented send :1764/:1776 — plus one CQSIZE check), 9 `simio:`, 13 `xevio:` (grep `^test "…`). Its header keeps a per-errno coverage ledger "decided per arm, never by omission" — contract_test.zig:1-41. Stated purpose: "A sim that is kinder than the kernel proves nothing — this file is what keeps the two backends semantically aligned" — contract_test.zig:1-5. Also in `src/io/`: sim_io_test.zig (327 lines, 8 tests) and xev_smoke_test.zig (591 lines, 8 tests "pinning the exact API shapes of the pinned libxev") — zoxy/src/io/xev_smoke_test.zig:1-7.
- Not run as a both-backend scenario (single-backend tests only): accept-cancel on listener close (xevio :1215, :1295), connect cancel (xevio :1366), timer-cancel races, `logWrite`, `signalWait` (`grep -c` in contract_test.zig: `logWrite` 0, `signalWait` 0, `timerCancel` 1, `connectCancel` 1).
- `assertIoInterface` strictness: a loop over names with `@hasDecl` only — zoxy/src/io/io.zig:411-469; signatures are enforced implicitly by generic instantiation. A script diff of the 42 contract functions' parameter lists between the two backends found only two cosmetic differences (`nowWallNs` takes `*const SimIo` vs `*XevIo`; a trailing comma in `listen`).
- A drift the seam does not prevent: `loop_completions_per_tick_max = 256` "bounds both callback batches and `Io.now_ns` staleness" is referenced only by SimIo (`grep`: zoxy/src/constants.zig:913; zoxy/src/io/SimIo.zig:330), while libxev's io_uring loop reaps into a fixed 128-entry array and loops until done — libxev/src/backend/io_uring.zig:167-212.
- Known limit of the two-backend approach: `Server(.{ .Io = XevIo })` "is instantiated only by main", so a listener-table sizing bug was one "Every admin-enabled deployment hits … and nothing in the test suite would" — zoxy/src/io/XevIo.zig:254-262.

### Inferences
- Generic and library-suitable: the scheduler/clock/pending-queue core, virtual stream sockets, virtual datagram network, the provided-buffer twin, generation-checked handles, lost-completion injection and the deadlock detector — about 1,990 of 2,745 lines (72%) by the table above (first three rows + buffer group).
- Proxy-specific and likely to stay outside a loop library (or behind a "platform" interface): log sink bytes, alarm watchdog, signals, abort, pressure-cause setter, wall clock — 336 lines.
- The value of the simulator depends on the application-facing contract being identical across backends *including delivery discipline* (never inline, exactly once, clock frozen within a batch). A library that ships its own deterministic backend would have to preserve those semantics and the test hooks (24 functions) for the 14k-line harness to carry over.
- Names-only checking has been adequate in practice (signatures match), but it documents rather than enforces; a library with a single concrete loop type and a simulation backend selected at comptime would make the check unnecessary.

### Gaps
- I did not determine how much of `sim/Harness.zig` depends on SimIo internals versus the 24 public hooks.
- No statement was found about SimIo's own performance (seeds/second) or whether its O(pending) `collectReady` scan (SimIo.zig:2152-2162) is a bottleneck for the nightly 1M-seed runs.

## Process-level functions in the seam: loop concern or platform concern?

### Takeaway
Most process-level functions are in `src/io/` because a lint rule confines raw syscalls there and because the simulator must be able to intercept them, not because they involve the event loop. Only signal delivery (eventfd wake) and the two clocks touch the loop; the rest is a "platform" surface.

### Cited Findings
- The boundary rule: "raw syscalls and the `xev` import live only under `src/io/`" — zoxy/CLAUDE.md:51-52; "that includes the process's own work: raising the descriptor limit and installing signal dispositions are seam functions too" — zoxy/docs/DESIGN.md:202-205.
- Signals: a `sigaction` handler sets an atomic mask and writes an eventfd; the loop waits on it via `xev.Async` with the one `.rearm` in the file, and dispatches `terminate` / `reopen_log` — zoxy/src/io/XevIo.zig:1424-1438, 1547-1550, 1636-1695, 1970-1991; in the simulator signals are "just another scheduled event" — zoxy/src/io/io.zig:105-106. Loop-coupled (needs a wakeup primitive and a persistent waiter); charged 1 op in the ring budget — zoxy/src/constants.zig:1624.
- `alarm(2)` watchdogs: explicitly *not* loop ops — "a deadline that is not a completion … so a backend that has stopped delivering has stopped delivering the thing that would have said so" — XevIo.zig:1453-1467; module-level atomics read from a signal handler — XevIo.zig:1440-1451, 1515-1540; simulator twin fires before each scheduling turn — zoxy/src/io/SimIo.zig:1640-1643. Platform concern, but its *test* twin needs the simulated clock.
- `fillRandom`: `getrandom`/`arc4random_buf`, "Keyed on the OS, not on `xev.backend` — the event backend and the entropy source are unrelated choices" — XevIo.zig:103-107, 1809-1843; in the seam "which is what makes a handshake replayable at all" — io.zig:56-58. Platform concern; 14 call sites.
- fd limit (`ensureFdBudget`, `fdLimit`), log sink (`openLogSink`, `closeLogSink`), `installProcessSignals`: static functions on `XevIo` called from `app.zig`, not part of the generic contract — XevIo.zig:1552-1617, 1211-1243; zoxy/src/app.zig:325, 347-348, 410, 542. Section comment: "What only a program owning a process may do … Here rather than in the application, so the one place raw syscalls are written stays this directory" — XevIo.zig:1552-1558.
- `logWrite` is a ring op on purpose (a stalled pipe must not block the loop) — XevIo.zig:1273-1283; `logReopen` is a deliberate synchronous exception — XevIo.zig:1253-1263.
- `abort`/`wantsOperatorDump`: process exit behind the seam so "the one path a caller takes when it cannot continue is not the one path no gate can enter" — io.zig:64-69; XevIo.zig:1953-1968.
- `nowWallNs`: a direct `clock_gettime(CLOCK_REALTIME)`, unrelated to the loop's cached monotonic clock — XevIo.zig:1908-1929; `nowNs`: the loop's per-tick cached clock — XevIo.zig:1878-1890.
- Size: the process/platform bucket is 445 total / 187 code lines of XevIo.zig and 336 / 170 of SimIo.zig (classification tables above).

### Inferences
- Event-loop concerns: `signalWait` (as a generic cross-thread/signal-safe wakeup), `nowNs`, `logWrite` (as a generic async file write), `run`/`stop`.
- Platform concerns that merely need a simulation twin: `alarmStart/alarmCancel`, `fillRandom`, `nowWallNs`, `abort`, `wantsOperatorDump`, fd limits, signal installation, log sink open/reopen/close, plus all of bucket D (listen/bind/sockopts/address decoding).
- A split into `Loop` (library) and `Platform` (proxy-owned, with real and simulated implementations) would move roughly 930 lines of XevIo (buckets C + D) out of the loop adapter without changing the lint boundary; the simulator would still need both halves to share one virtual clock (alarm and wall clock advance with simulated time — SimIo.zig:1097, 1447).

### Gaps
- I did not read `app.zig` in full to enumerate every static `XevIo.*` call; the grep shows six distinct functions/constants used there.

## Genericity cost: how `Server(runtime)` / `runtime.Io` is threaded

### Takeaway
The whole serving path is comptime-generic over a `Runtime{Io: type, extensions}` value: 19 non-test type constructors and 17 non-test files (25,174 lines, 30% of non-test `src/`) mention the Io type. I found no complaint about compile times or error messages; the genericity is relied upon (zero-cost dispatch, different handle types per backend, and it also carries the extension type lists), and its one documented cost is that the production instantiation is not exercised by tests.

### Cited Findings
- `Runtime = struct { Io: type, extensions: Extensions = .{} }`, "A struct *value* rather than a type, so a server reads as `Server(.{ .Io = SimIo })` — and Zig memoizes a generic on a comptime value" — zoxy/src/extension.zig:66-74.
- Non-test generic type constructors (grep `^pub fn [A-Z]…(comptime (runtime|IoType)`): `Server`, `Budget`, `AccessLog`, `Admin`, `UpstreamPool`, upstream_tls `Driver`, `Relay`, `Conn`, `Stream(IoType, ConnType)`, health `Checker`, consult `Engine`, h3 `Driver`, h2 `Driver`, h2 `Exchange`, h2 origin `Mux`, `Proxy`, `Resolver`, h3 `Endpoint`, h3 `Half` = 19; plus 7 test-support generics (`Origin`, `HttpsOrigin`, `Nameserver`, tls `TestClient`, `TestOrigin`, `TestOriginSized`, h3 `TestClient`) and the pump (generic over direction and policy, reached through `Stream`).
- Files mentioning `IoType` outside `src/io/`: 23 total, 17 non-test, 25,174 lines (`grep -rl … | xargs wc -l`); non-test `src/` is 83,599 lines.
- What the genericity buys, per source: callbacks are `comptime` function parameters, so no function pointers are stored by callers — zoxy/src/io/io.zig:7-8; the two backends have different handle and completion types (`Socket = enum(i32)` vs `packed struct(u32){index, generation}`; `xev.Completion` vs a 7-field sim struct) — zoxy/src/io/XevIo.zig:164, 176; zoxy/src/io/SimIo.zig:364-367, 382-395; a drifted backend "fails to compile with a named missing declaration instead of a template soup error" — io.zig:408-410.
- The same `Runtime` carries six comptime extension lists (pickers, request/response/connection policies, probes, handlers) and types are specialised on them (`completes_picks`, `completes_policies`, …) — zoxy/src/extension.zig:44-64; zoxy/src/net/Conn.zig:247-257.
- Documented cost: the XevIo instantiation of `Server` is compiled only by the binary (`app.zig:47`), so backend-specific defects are invisible to unit tests — zoxy/src/io/XevIo.zig:254-262; CI therefore has a separate `backends` job that only *compiles* kqueue and epoll builds — zoxy/CLAUDE.md:35-37; zoxy/docs/DESIGN.md:1633.
- Searches for dissatisfaction (`grep -rnEi "template soup|compile times?|memoiz|instantiat"` over src and docs) returned only the two neutral statements quoted above.
- Coding rules that constrain any replacement API: "Functions run to completion without suspending — this is why our I/O is callback-based" — zoxy/docs/TIGER_STYLE.md:76-78; "Callbacks are the last parameter" — TIGER_STYLE.md:105; "Static allocation only … No dynamic allocation … after `init`" — TIGER_STYLE.md:15-17.

### Inferences
- Replacing libxev does not by itself remove the generic parameter: the simulator still needs a different backend, and `Runtime` would remain for extensions. A library could, however, make `Io` a single concrete type with a comptime-selected backend (real or simulated), which keeps the tests and reduces `IoType.Completion`-style spelling.
- A coroutine- or `std.Io`-style interface is ruled out for the proxy by its own written rules (run-to-completion, callback-last, no allocation), independent of performance.
- No evidence of pain from genericity itself; the pain evidence is about backend *behavioural* divergence (#203) rather than about types.

### Gaps
- No build-time measurements were taken or found. I cannot say whether instantiating the 7,330-line `Server` twice (SimIo in tests, XevIo in the binary) is a noticeable compile cost.

## zrk and zio: usage, allocation, style comparison, and whether zrk could share a callback loop

### Takeaway
zrk is written against `std.Io` (blocking-style calls in stackful coroutines) and touches zio directly in only three non-test lines; it runs one coroutine per connection plus one watchdog coroutine for timeouts, and enforces deadlines by shutting the socket down from the watchdog — the same "shutdown forces the read" trick the proxy uses. zio allocates stacks (mmap slabs) and task objects (growing pool) at runtime, though stacks can be pre-warmed and per-op state and timers are allocation-free. zrk would need a coroutine/`std.Io` layer on top of any shared callback loop; zio itself is already built that way.

### Cited Findings
- Stated architecture: "Connections run as coroutines on a zio io_uring runtime (`std.Io`-compatible), one connection per coroutine" — zrk/docs/internals.md:17-18; "One request in flight per connection (like wrk/wrk2)" — internals.md:3.
- Direct zio references in non-test code: 3 lines, all in main.zig — `zio.Runtime.init(arena, .{ .executors = .exact(cfg.threads) })`, `zio.SignalKind`, `zio.Signal.init` — zrk/src/main.zig:37-41, 284, 290. The other 42 `zio.Runtime.init` occurrences are in test blocks (script splitting each file at its first `test `). Everything else goes through `std.Io`: top non-test usages by regex count — `Io.Writer` 34, `Io.Timestamp` 19, `io.sleep(` 14, `.close(io` 14, `Io.Duration.fromNanoseconds` 13, `Io.Reader` 11, `Io.Group` 7, `Io.Mutex` 5, `group.concurrent(io` 4 (+4 on named groups), `group.cancel(io` 3 (+4), `Io.Condition` 2, `Io.Timeout` 2, `.connect(io` 1, `Io.Queue` 1.
- Why zio at all: "Zig 0.17's default `std.Io.Threaded` backend hasn't implemented connect-with-timeout yet … zio does implement it, which is why zio is a hard dependency" — zrk/docs/library.md:160-169. zrk also calls `std.posix.setsockopt` directly for TCP_NODELAY — zrk/src/connection.zig:1937-1944.
- Tasks: the runner launches one task per connection with `group.concurrent(io, connection.run, .{p})` ("guarantees real parallelism across executor threads") and ends the run with `stop.store(true)` + `group.cancel(io)` — zrk/src/runner.zig:229-244, 336-340. Serial HTTP/1.1/HTTP/2 path: one extra long-lived `watchConnection` task per connection when a timeout or deadline-abort is configured, plus short-lived `watchTimer` tasks around the TLS and HTTP/2 handshakes — zrk/src/connection.zig:325-335, 386-391, 442-447. Multiplexed HTTP/2: "Three coroutines share one connection: `muxSend` …, `muxReceive`, and `muxWatch`" — connection.zig:770-783. HTTP/3: "One coroutine per connection", sleeping in `receiveManyTimeout` until the earliest of several deadlines (a hand-rolled per-connection event loop) — zrk/src/h3conn.zig:26, 632-649.
- Timeout/cancellation style: connect uses `Io.Timeout` on `address.connect` — connection.zig:1946-1950; request deadlines are published to the watchdog with two atomic stores (`arm`/`disarm` with a seqlock epoch) and on expiry the watchdog calls `stream.shutdown(io, .both)` "to unblock the pending read" — connection.zig:659-753; per-request spawn+cancel was abandoned for cost — zrk commit eceb976 ("that spawn/cancel pair costs milliseconds per request" on the Threaded backend); pacing uses `io.sleep` — connection.zig:507-510.
- Reliability history with zio at scale: a dropped cancel when the 256-entry SQ was full wedged 10k-connection runs — zrk commit 3d7edc7; zoxy/build.zig.zon:275-280; a cross-thread timer-heap race under ~20k timer arm/clear per second — zrk commit 7933f39; coroutines migrating between executors force a lock around stats — zrk/src/stats.zig:4; zrk/docs/internals.md:8-10.
- Where zio allocates at runtime (zio 0.20.1 source):
  - Coroutine stacks: `mmap` per stack or per 64-slot slab; defaults 8 MiB reserved / 256 KiB committed per stack; a shrink pass every 60 s returns capacity to the OS; `prewarm: usize = 0` "Number of stacks to allocate and commit up front (at runtime init)"; per-executor cache of 16 — zio/src/coro/stack.zig:61-124; zio/src/coro/stack_pool.zig:52-108; zio/src/runtime.zig:139-142, 1878-1883.
  - Task objects: `Closure.alloc` → `TaskPool.alloc`, a mutex-protected free-list pool backed by an arena for sizes ≤ `alignForward(@sizeOf(AnyTask)+128, 128)`, falling back to `rt.allocator.alignedAlloc` for larger closures; the pool grows one item at a time and has no pre-size call — zio/src/task.zig:100-141, 957-995; zio/src/utils/memory_pool.zig:15-57.
  - Per-op state: on the coroutine's stack (`var op = ev.NetRecv.init(…); try waitForIo(&op.c)`), no heap allocation — zio/src/net.zig:47-54, 946-954; zio/src/common.zig:771-790.
  - Timers: an intrusive pairing heap per loop per clock domain, under one mutex — zio/src/ev/loop.zig:143-147, 248, 273-276, 414-433; zio/src/ev/heap.zig:24-30; i.e. userspace timers, with only two wall-clock timeout SQEs handed to the kernel — zio/src/ev/backends/linux/io_uring.zig:1389-1425.
  - Runtime init: `allocator.create(Runtime)`, executor/worker lists — zio/src/runtime.zig:1796-1801, 1855.
- zio's structure: a callback-completion core (`ev/`: `Loop`, `Completion{op, state, flags, userdata, callback}`, backends for io_uring/epoll/kqueue/poll/IOCP; 15,510 non-test lines) with coroutines (`coro/`, 3,845 lines) and the `std.Io` vtable (`io.zig`, 6,193 lines) layered on top; total 80,750 lines — `wc -l`; zio/src/ev/completion.zig:269-299; `waitForIo` sets `c.callback = null` and parks the task — zio/src/common.zig:771-779.
- zrk's own memory statement: "Per-connection transport buffers and coroutine stacks still scale with `-c`" — zrk/docs/internals.md:15-16; per-connection read/write buffers live on the coroutine's frame (`read_buf: [16 KiB]`, `write_buf: [8 KiB]`) — zrk/src/connection.zig:228-229, 271-272.
- Side-by-side for "connect → send → receive with a deadline" (line counts by script `scratchpad/sbs.py`; the two are comparable in role, not identical in scope):

  zrk, coroutine style — zrk/src/connection.zig:298, 447, 528-534, 1736-1742, 1946-1950:
  ```zig
  var stream = connect(io, p.address, connect_timeout_ns) catch |err| { … };   // Io.Timeout on connect
  wd_group.concurrent(io, watchConnection, .{ io, &stream, &wd, p.timeout_ns }) catch {};
  wd.arm(deadline_ns, co_binds);                 // two atomic stores
  app_writer.writeAll(wire.http1) catch return .write_failed;
  app_writer.flush() catch return .write_failed;
  const resp = httpmod.parseResponse(app_reader, wire.method) catch return .read_failed;
  wd.disarm();
  if (wd.fired.load(.acquire)) …                 // watchdog shut the socket down
  ```
  Supporting pieces: `connect` 5 lines, `performWork` 30, `Watchdog` 40, `watchConnection` 54, `watchTimer` 14, `deadlineBoundedTimeout` 8 = **151 total / 85 code lines**. (The whole per-connection `run` is 373 / 210.)

  zoxy, callback style — the health prober's http check, zoxy/src/net/health.zig:
  ```zig
  probe.armed.deadline = true;  server.io.timerStart(&probe.op_deadline, …, onProbeDeadline);   // :352-359
  probe.armed.connect  = true;  server.io.connect(&endpoint, &probe.op_connect, …, onProbeConnect); // :361-368
  // onProbeConnect → armSend → onProbeSend (short-write resume) → armRecv → onProbeRecv → settle
  // settle: verdict known → armCancelDeadline → onProbeCancel / onProbeDeadline (raced fire) → settle again
  // deadline fired first → endArmedLeg: connectCancel, or shutdown(.both) to force send/recv
  ```
  Functions: `begin` 59, `onProbeConnect` 52, `armSend` 16, `onProbeSend` 40, `armRecv` 17, `onProbeRecv` 38, `onProbeDeadline` 42, `onProbeCancel` 11, `endArmedLeg` 30, `closeSocket` 16, `settle` 30, `armCancelDeadline` 20, `armCancelConnect` 14, probe `continueStop` 28 = **413 total / 304 code lines**, excluding request rendering and response judging.

### Inferences
- zrk plausibly cannot move to a callback-only library without a rewrite of its 3,652-line `connection.zig` and its `std.Io.Reader/Writer`-based TLS, HTTP/1.1 (zurl) and HTTP/2 layers; it needs a coroutine/`std.Io` layer. Since zio is itself "callback core + coroutine layer", a shared core with an optional coroutine/`std.Io` layer is architecturally precedented, but `ev/` is only 15.5k of zio's 80.7k lines; the remainder (coroutines, scheduler, the `std.Io` vtable, sync primitives, fs/net/dns wrappers, OS shims, tests) is what zrk actually programs against, so "share the loop" saves zrk little unless that layer is also provided.
- zio's runtime allocations could mostly be pre-sized for a zoxy-style budget: stacks via `prewarm` (and shrinking disabled with `shrink_interval = .zero`); task objects cannot be pre-sized through the public options I found and fall back to a general allocator for large closures. At 256 KiB committed per stack, 10k connections with a watchdog task each would commit on the order of 5 GiB if every stack touched its committed region (arithmetic; actual RSS depends on pages touched) — which is the opposite of the proxy's "idle is cheap" requirement.
- The 2.7× (total) / 3.6× (code) line ratio in the side-by-side overstates the style gap somewhat: the prober also carries drain-stop handling, op-budget asserts and kernel-pressure witnessing, and zrk's version offloads parsing/buffering to `std.Io.Reader`. Even so, roughly 100 of the prober's 413 lines are cancel/deadline-race handling (`onProbeDeadline`, `onProbeCancel`, `armCancelDeadline`, `armCancelConnect`, `endArmedLeg`) that a loop with synchronous timers and library-owned cancels would remove — i.e. much of the gap is the loop's shape, not callbacks as such.
- Both codebases independently converged on "one timer per connection, earliest deadline wins, force the blocked op with shutdown": zrk's `Watchdog` collapses the wire timeout and CO abort "into a single deadline instead of two timers" (zrk/src/connection.zig:514-531), mirroring zoxy's one-deadline rule. A library-level "deadline that forces an op" primitive would serve both.

### Gaps
- I did not measure zrk's actual per-connection memory or task count at runtime; figures are from source and docs.
- Whether zio exposes a way to pre-size the task pool elsewhere (outside `RuntimeOptions`) was not exhaustively checked.
- zrk's `h2conn.zig` and `tls.zig` were not read; I rely on call-site greps for their `std.Io` usage (24 and 18 mentions).

## Explicit statements about dissatisfaction with libxev or plans to replace it

### Takeaway
I found no statement in either repository that libxev is to be replaced, and no reference to a new event-loop library. What exists is a long, well-documented trail of friction: a seven-commit fork, several production-relevant bugs traced to backend behaviour, and repeated notes that upstream issues/PRs remain open — alongside two recorded cases where a suspected libxev cost turned out not to matter.

### Cited Findings
- Fork and audit burden: "Audited fork: zoxy-io/libxev branch zoxy-udp-error-address = … upstream 451a2bc … plus six commits … plus one commit"; each pin move requires a written re-audit; the comment block above the dependency is ~150 lines — zoxy/build.zig.zon:43-194. Policy: "Dependencies are audited forks pinned by content hash … A pin moves only after re-audit" — zoxy/CLAUDE.md:43-45.
- Upstream responsiveness as recorded by the project: the kqueue submit bug is "mitchellh/libxev#122 (2024) and #169 (2025), both open, both load-level repros with no mechanism named; #227 and #234 are the IOCP and epoll members of the family. mitchellh/libxev#224 clears the same assert with `c.next = null` … which truncates whichever list the node was linked in and silently orphans the rest — the reason this carries its own fix" — zoxy/build.zig.zon:162-168; the fork's PRs are described as "standing open like the rest of the stack — the PR is the audit vehicle, the pin is the record" — build.zig.zon:170-173.
- Capability gaps stated as facts about libxev: closed op union (no `OPENAT`) — zoxy/src/io/XevIo.zig:1258; errno discarded by the mapping — XevIo.zig:1710-1713 and build.zig.zon:192-194; no provided-buffer receive (added in fork) — build.zig.zon:170-182; no CQ sizing or setup flags (added in fork) — build.zig.zon:49-51; UDP watcher cannot send control messages — XevIo.zig:2144-2145; accept's sockaddr truncates IPv6 — XevIo.zig:1321-1327; `Completion.connect` could not express AF_UNIX — build.zig.zon:103-110; cancel semantics differ per backend — XevIo.zig:55-76; kqueue lacks `Loop.cancel` — XevIo.zig:2244-2248; timers on io_uring cannot move earlier without cancel + re-arm — zoxy/docs/DESIGN.md:250-256.
- Incidents attributed to loop/backend behaviour (zoxy `git log`): #203 drain wedge from epoll's silent cancel — commits 8f26cff, 52b0b50, 4aa5d38, 377ce9c; #314 kqueue submit livelock ("a core pinned, both listeners dead, SIGTERM never delivered") — commit d0c404a, build.zig.zon:140-160; stale `cached_now` — commit 8f2d4eb; EPIPE counted as kernel pressure — commit 68bf782; unreadable errno — commit 249f992; deadline/cancel races #65 and #253 — commits 6143407, a074f78; timeout-removal cost on HTTP/3 — commit 485f8ab. `git log --oneline -i --grep=libxev --grep=xev` returns 68 of 855 commits.
- The watchdog layers exist because a loop might stop delivering: "#203 was the shape; #206's simulator can strand it on demand" — zoxy/src/io/XevIo.zig:1453-1467; zoxy/docs/DESIGN.md:1576-1612.
- Correctness claims are explicitly scoped to one backend: "That is one more reason the correctness claims are io_uring's" — zoxy/docs/DESIGN.md:217-219; kqueue and epoll are "for development" — DESIGN.md:165.
- Disconfirming / tempering evidence:
  - A suspected libxev hot spot was measured and shelved: in-place CQE reaping "showed no win … the 17% was an attribution artifact, the pin stays put" — zoxy commit 57b3f66.
  - Multishot recv was parked on a 2–4% microbenchmark gain, with the note "two optimization priors were refuted by measurement the same day" — zoxy commit c50d1fc.
  - XevIo calls itself "thin adapters over libxev's io_uring loop" — zoxy/src/io/XevIo.zig:1-2; the design document lists libxev as a settled dependency ("proactor event loop: io_uring, with kqueue and epoll for development") — DESIGN.md:165.
  - The seam already isolates libxev completely (lint-enforced import boundary) — zoxy/CLAUDE.md:51-52, so replacement is cheap in *blast radius* (one 2,395-line file plus smoke tests) whatever the motivation.
- zrk side: no dissatisfaction with zio is stated as policy; history shows two zio bugs hit at scale and fixed upstream or via a temporary fork (zrk commits 3d7edc7, b4adcff, 7933f39), and zio is described as a hard dependency for connect-with-timeout — zrk/docs/library.md:160-169. zoxy pins zio only for the bench harness — zoxy/build.zig.zon:245-285.
- "Planned features are tracked as GitHub issues, not here" — zoxy/CLAUDE.md:8; issue numbers referenced in connection with the loop/seam include #203, #206, #226, #311, #314, #449, #452, and fork PRs zoxy-io/libxev#2, #3, #5.

### Inferences
- The documented friction clusters in four areas a purpose-built loop could address directly: (1) cancel/terminal-delivery semantics that differ by backend; (2) kernel timers on io_uring; (3) lossy error mapping; (4) a closed op set that forces forking for each new kernel feature (CQSIZE, provided buffers, AF_UNIX, GSO).
- The absence of any written replacement plan in these two repositories means the motivation for a new library has to be argued from this trail, not quoted; the existence of the `zev` working directory is outside the audited sources.
- The two null results (CQE copy, multishot recv) argue for framing a replacement in terms of correctness, simplicity and ownership of the op set rather than raw throughput.

### Gaps
- GitHub issue and PR bodies were not read (no web access by design); only their numbers and the summaries quoted in source comments and commit messages are available.
- I did not read all 68 libxev-related commit messages; the eleven most relevant were read in full.
