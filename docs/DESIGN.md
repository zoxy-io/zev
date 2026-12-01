# zev design

The settled design of zev: what ships and why. Bare § references in code
and commits point here. The research behind it is
[reports/Zig event loop design for zoxy.md](../reports/Zig%20event%20loop%20design%20for%20zoxy.md);
where this document and the report differ, this document is what the code
does, and §11 records each difference.

## 1. Goals and non-goals

zev is the event loop of one consumer, zoxy: a single-threaded L4/L7 proxy
that allocates nothing after startup and proves its resource budgets in
closed form. zev exists to make the loop-shaped parts of that proxy small
and hard to get wrong:

- **Exactly one terminal delivery per armed op**, including cancelled ops,
  owned by the library rather than re-derived by every caller.
- **Userspace timers** that move earlier or later synchronously, with
  nothing to cancel and no completion to wait for.
- **Library-owned cancels**: one call, no second completion, idempotent.
- **No allocation after `init`**, and a completion queue that cannot
  overflow because the loop counts and asserts its bound.
- **A deterministic simulator** as a first-class backend, under the same
  generic layer as production, so simulated and real loops cannot disagree
  about ordering.

Non-goals: a general-purpose runtime, coroutines, a `std.Io`
implementation, multithreading, process utilities (signal installation,
watchdog alarms, entropy, fd limits, opening files), epoll and IOCP in the
first version, and any performance claim without an A/B measurement
(CLAUDE.md, the benchmark degradation guard).

## 2. Shape: one generic layer, three backends

```
caller (zoxy)
   │  typed ops, timers, posts, owners          src/root.zig
   ▼
generic layer: Loop(Backend)                    src/Loop.zig
   │  op records in, completion records out     src/contract.zig
   ▼
io_uring (production)  simulator  kqueue (macOS development)
```

`Loop(Backend)` is the only type a caller instantiates. The backend
contract (`src/contract.zig`) is deliberately minimal: perform an operation
record, request a cancel, hand back completion records up to a wait
deadline, read a monotonic clock, and own the few socket calls that are
synchronous (listen, bind, close, shutdown, options, addresses).
Everything a caller relies on for order and lifetime is implemented once,
above it. `assertBackend` checks every declaration by its full signature
at comptime.

**Authority.** io_uring and the simulator define the API: every operation,
result shape, error set and guarantee exists because the production ring
needs it or the simulator must model it. kqueue implements the API for
macOS development and has no vote (`Authority.conforming`). What kqueue
cannot do is emulated or reported as a capability, never designed around.
Correctness claims are made for Linux with io_uring and for the simulator.
`root.zig` exports `Platform` (io_uring on Linux, kqueue on macOS) and
`Simulator`; a caller instantiates `Loop(zev.Platform)` in production and
`Loop(zev.Simulator)` under test, and nothing else changes.

## 3. The generic layer: op cells, owners, delivery

**Op cells.** An operation's state is an `Op` embedded in the struct that
arms it — 16 bytes on io_uring: the callback's trampoline, a 16-bit
generation, the op kind and two flags (armed, cancel requested), plus the
backend's per-op state (`void`-sized where none is needed). Arguments go
straight to the backend at submit and are not stored. Ops are armed as

```zig
loop.recv(Stream, .recv_client, stream, socket, buffer, onRecv);
fn onRecv(stream: *Stream, outcome: zev.Recv) void { ... }
```

The field is a `std.meta.FieldEnum(T)` value, so a misspelt or mistyped
field is a compile error naming the type and field. The trampoline is
generated per (type, field, callback) and recovers the owner with
`@fieldParentPtr`, so no context pointer is stored.

**Tags.** `user_data` is the cell's address in the low 48 bits and its
generation in the high 16; every delivery asserts the cell is armed and the
generation matches. The cancel tag (`cancel_user_data`) cannot collide with
a cell. A datagram op (`DatagramOp`) is a cell plus the message header the
kernel reads and writes for it.

**Delivery discipline.** One tick is: one backend reap (flush, wait once,
copy at most `completions_per_tick_max` completions), one clock read (§5), then
in order — deliver completions, fire due timers, run the posts queued
before this tick, run owed drain notifications. A callback therefore never
runs inside the call that armed or cancelled its op, inside another
callback, or while completions are being reaped. An op is disarmed before
its callback runs, so the callback may re-arm the same cell.

**Owners.** Every type that arms ops, timers or posts embeds exactly one
`Owner` (found by reflection; none or two is a compile error). It counts
what the loop still references — armed ops, armed timers, queued posts —
and implements teardown as a state: `close(T, owner, on_drained)` marks it
closing, its callbacks keep running (they carry sockets and buffers that
must be returned), and `on_drained` runs once the count reaches zero —
right after the delivery that emptied it, or on the next tick if it
emptied outside a delivery. Never inside `close`. `reopen` returns a
drained owner to service. How to force outstanding ops (shutdown, cancel,
reset) stays the caller's decision.

**One op per direction on a stream.** At most one receive-direction and
one send-direction op is armed per stream socket, and one accept per
listener: two in one direction could reorder bytes on io_uring. A datagram
socket is different, because every datagram arrives whole: many receives
and sends may be armed on one at once (a QUIC endpoint keeps eight and
thirty-two), and each receive takes one datagram.

**No re-entry.** `tick` and `run` assert they are not called from inside a
tick: an inner reap would overwrite the batch the outer tick is still
delivering.

**Cancel.** `cancel(T, field, owner)` is idempotent and a no-op on an op
that is not armed. The target still delivers exactly once — `Canceled`, or
its own result if it completed first. The cancel's own completion is
consumed by the loop and never reaches the caller.

**Reflection.** `opCount(T)` and `timerCount(T)` count a type's cells at
comptime: the per-owner terms of a caller's `ops_max` and `timers_max`.

## 4. Results and errors

Each op kind delivers an `Outcome(Value, Error)`: the value or a narrow
error, and the raw errno (zero on success). Errnos stay in the backend's
own numbering; the backend's `errorClass` maps one to a backend-neutral
`ErrorClass`, and one generic table maps that class to the kind's error
set. A caller classifies pressure (out of buffers, out of memory, fd
limit, address unavailable) with `Loop.errorClass(outcome.errno)`, so the
cause behind `Unexpected` is never lost.

| kind | value | error set |
|---|---|---|
| accept | `Socket` | Canceled, Unexpected |
| connect | `Socket` | Refused, Unreachable (also time-outs), Canceled, Unexpected |
| recv | bytes | EndOfStream (a zero-byte read), Reset, Canceled, Unexpected |
| recv_select | `Selected` (len, buffer id) | recv's, plus NoBuffers |
| send | bytes | Reset (also EPIPE), Canceled, Unexpected |
| recv_from | `Datagram` (len, peer) | Canceled, Unexpected |
| send_to | bytes | Canceled, Unsupported (GSO refused), Unexpected |
| write | bytes | Canceled, Unexpected |
| wait | — | Canceled, Unexpected |

Sends and receives may be short; at most one receive-direction and one
send-direction op is armed per socket at a time.

## 5. Timers, posts and the tick

**Timers** are intrusive entries (`Timer`, 40 bytes) in an indexed binary
min-heap ordered by key, then by a 64-bit insertion sequence that never
wraps. `timerSet` and
`timerStop` are synchronous and need no completion. Moving a deadline
later only stores it — the HAProxy rule: an entry may sit earlier than its
deadline and is re-queued when its key comes due. Moving it earlier is a
decrease-key. Each tick passes the earliest key to the backend as its wait
timeout; on io_uring that is `IORING_ENTER_EXT_ARG`, so no timer ever costs
an SQE. At most `timers_per_tick_max` timers fire and at most
`timer_requeues_per_tick_max` re-queue per tick: a batch of deadlines moved
later in one tick shares one frozen-clock key, so it comes due together,
and the cap keeps that batch from turning one tick into O(n log n) work. A timer popped
for firing and then stopped or set again by an earlier callback in the
same batch is skipped: stopping or setting it clears its batch entry, so
the batch never reads it again. Its owner may drain within the batch, and
be released or reused before the batch ends.

**Posts** (`Post`, 16 bytes) defer a call to the next tick with no kernel
involvement: the replacement for zero-delay kernel timers.

**The clock** is read once per tick, after the wait returns, and frozen
across the batch (`Loop.now`). Within `run` the wait timeout is computed
from the previous tick's reading, so a timer can fire late by one tick's
processing time; deadline logic must be correct under that bound. A tick
the caller drives, and `run`'s first, may follow a pause of any length, so
before a wait a timer bounds — the earliest key still ahead of the reading
in hand — it reads the clock once more: a timer that came due during the
pause fires on entry instead of being waited for again.

## 6. The simulator

`src/backend/Simulator.zig` is a complete backend: virtual stream and
datagram sockets with bounded receive buffers and real backpressure,
listeners with backlogs, virtual files, notifiers, a provided-buffer group,
a virtual clock that jumps to the next event, and a seeded adversary:

- every completion delayed by a uniform draw (completions on different
  sockets arrive in any order);
- short reads and writes;
- connection resets on a transfer attempt, or transfers that fail under
  kernel pressure and leave the connection as it was, and dials that
  fail under it (ENOMEM unless a scenario names another errno);
- dials refused, or black-holed until cancelled (also a full backlog);
- datagrams, each segment of a segmented send on its own: dropped,
  duplicated (each copy its own receive), corrupted (one octet changed,
  the same in both copies), sent from source port 0 (which Linux
  delivers, and which no reply can go to), or held in flight by a uniform
  draw, which reorders them. In flight a datagram is the network's: it
  lands on whichever socket holds its address when it arrives, if any —
  bound to it exactly, or else to the unspecified address on its port, as
  a dial reaches a listener — and one sent while the network holds as
  many as all receive queues together is lost. A socket bound to the
  unspecified address sends from loopback, as the kernel's route picks;
- NAT rebinds: a send from which on its socket's datagrams carry a new
  source port, for good, while replies to that port still arrive (and,
  kinder than a NAT, so do those to the bound one, the only address a
  simulated peer knows);
- accepts that find the fd table full (the connection stays queued),
  dials with no route, and segmented sends the device or the path
  refuses (EIO or EINVAL);
- writes and datagram sends that wait one reap, so a cancel can beat them
  as it can a queued kernel op, and a full file that fails rather than
  writing zero bytes;
- virtual time charged per reap, so the frozen clock is stale.

Odds cannot say "this one", so a test can also aim a fault at the next
operation of a kind: `failNextAccept` on a listener (the connection stays
queued), `failNextDial` to a destination (one-shot, several in turn),
`blackHole` for a destination (every dial hangs until cancelled, whether
anything listens or not), `failNextSetOption`, `failNextTransfer` on a
socket (its next receive or send, failed as soon as it is armed), and
`failNextWrite` on a file (writing nothing). Each fails with the errno
the test names, from the simulator's own `Errno`, so what is exercised is
the caller's mapping of zev's error classes; none draws from the PRNG, so
aiming one moves no other fate. `failNextReap` fails the loop's next reap
with `SystemResources`, as io_uring's enter does under kernel pressure,
before any time passes or anything is collected: what the loop had queued
must still be there for the tick after. `stallWrites` makes a file a slow disk:
each write's bytes land when it is performed and its completion comes a
set time later, writes stalling side by side, a cancel too late to stop
one finding nothing; `shortWrites` makes it a pipe, each write liable to
move only part of what it asked.

Everything above completes, which is faithful to io_uring and blind to the
class of bug a caller's watchdog and drain backstop exist for: an op the
backend took and never delivers. A test strands ops for that.
`strandPending(kind)` takes every op of a kind the backend holds, waiting
or with its completion already queued; `strandNext(kinds)` takes the next
op submitted of any of them, such as the cancel a teardown arms once it is
under way, and `strandedNext` says what it took; `hasPending(kind)` says
whether there is one to take. Cancels are a kind of their own: a stranded
cancel never lands and never reaches its target, which completes on its
own. A stranded op stays armed in the generic layer for good, so its owner
never drains, and a cancel of it lands having found nothing, as io_uring's
does for an op it lost. It still counts against its socket, as the
kernel's would still hold the file: closing the socket under it is the
caller's bug, the slot a backstop must not release under a live op, and
the close check catches it. A harness tidying its own peers at teardown
lets theirs go with `abandon`, and with `abandonQueuedSockets` every
socket still owed when its loop stopped: a dial's or an accept's whose
completion is queued, or was taken by a strand once decided (its socket
stays open, as the kernel's file would once installed, and no owner will
learn it), and a connection still waiting in an open listener's backlog,
reset as a closing listener resets it. A run left with only stranded ops
reports `Deadlock` once no timer is armed: until then the caller's
watchdog can still fire. Timers are the
generic layer's and never reach the backend, so a strand cannot take one.
`zig build sim` strands one kind on one seed in eight and checks that each
owner left holding a stranded op reached its own backstop.

Two things zoxy's own simulator did that this one does not: deliver a
random-size batch drawn from a shuffle of everything ready, and bias short
transfers toward one byte and toward the whole length. Neither is a knob
here, on measurement (#13): zoxy's sweep, moved onto this simulator
(zoxy-io/zoxy#509), reaches every rung of its census that it reached
before, with the same exemptions, and two branches its old simulator
never did, with per-completion delays standing in for the shuffle. The
one-byte deliveries parsers break on are zoxy's directed tests'. A gap in
either that the sweep shows later is the evidence for adding one.

It is never kinder than the kernel: a cancel that loses the race leaves the
target's own result, end of stream consumes no provided buffer, a closed
peer fails a later send, and a unix socket file outlives its listener until
the caller removes it. It also checks the caller: closing a
socket with an op armed on it is an assertion. `xoshiro256**` seeded
through SplitMix64 is written out so a seed replays across Zig versions;
equal keys order by sequence. A reap with nothing pending and no timeout
reports `Deadlock`.

## 7. Memory and budgets

- **No allocation after `init`.** The loop allocates its timer slots and
  buffer bookkeeping at `init`; each backend allocates its tables there.
  No public function reachable after `init` takes an allocator.
- **The completion queue cannot overflow.** `ops_max` bounds armed ops
  (one terminal completion each) and `cancels_max` bounds cancels in
  flight (one completion each); the loop asserts both on every submit and
  sizes the completion queue to `completionEntries(ops_max, cancels_max)`.
- **Per-tick work is bounded**: completions, timers, posts and drains each
  by a constant or by the length of a list detached at the tick's start.
  Nothing per tick scales with the number of owners or timers.
- **Sizes are guarded.** `Op`, `Timer`, `Post`, `Owner` and `DatagramOp`
  sizes are asserted per backend in tests, because callers multiply them
  by their slot counts.

## 8. The io_uring backend

One ring per loop, `SINGLE_ISSUER | DEFER_TASKRUN | COOP_TASKRUN |
SUBMIT_ALL` with an explicit `CQSIZE`. A kernel older than 6.1 refuses
those flags and init reports `KernelTooOld`: there is no plain-ring
fallback (§11). Required: `IORING_FEAT_EXT_ARG` and
`IORING_FEAT_NODROP`, and every opcode zev uses, checked with
`IORING_REGISTER_PROBE` at init — never inferred from the kernel version.
Init errors distinguish a refused ring (`PermissionDenied`: seccomp or
`kernel.io_uring_disabled`, which is what Docker's default profile gives),
a missing syscall (`Unsupported`: also what an emulator without io_uring
gives), memory limits (`SystemResources`, often `RLIMIT_MEMLOCK`), an old
kernel (`KernelTooOld`) and a budget past the kernel's 65,536-entry
completion queue (`BudgetExceedsRing`). The completion queue is the
budget rounded up to a power of two. Sockets stay blocking: the kernel
tries every network op non-blocking first and arms internal poll itself.

Ops are single-shot `ACCEPT`, `CONNECT` (the socket created synchronously
at submit, its address staged in a per-SQE slot that lives until the
kernel consumes the SQE), `RECV`, `RECV` with `IOSQE_BUFFER_SELECT` from
one ring-mapped provided-buffer group, `SEND` with `MSG_NOSIGNAL`,
`RECVMSG`, `SENDMSG` (with a `UDP_SEGMENT` control message for GSO),
`WRITE` at the file position, a `READ` of an eventfd for notifiers, and
`ASYNC_CANCEL`. A full submission queue is flushed inline (a submit-only
enter, which runs no callbacks); a second failure is a broken invariant.

Measured and kept out, on the bench host (`--compare`, pinned):

- **Batched accepts** (#5). Arming 8 or 32 single-shot accepts per
  listener, or one multishot accept (`IORING_ACCEPT_MULTISHOT`), moved
  the accept burst by −1.2%, −2.2% and −3.0%, each inside the guard's
  threshold (7.8–15.5%). The burst costs 6.1–6.5 µs per connection, almost
  all of it the kernel's handshake and socket setup, so an SQE and a CQE
  per accept leave little to batch. One single-shot accept per listener
  stays, and multishot's contract change (a delivery that leaves its cell
  armed) is not made.
- **`IORING_RECVSEND_POLL_FIRST` on buffer-select receives** (#6). Head
  receives at 1,000 connections, a tenth speaking, moved by −0.5% against
  a 10.2% threshold; nothing else moved. With no measured benefit, the
  flag would add only a probe and a poll round trip on a socket that
  already holds data, which no scenario measures.
- **Skipping the enter on a tick with no kernel work** (#22). A reap
  with a zero wait that submits nothing, with no op or cancel outstanding,
  can only learn that nothing is there; the experiment counted the SQEs
  whose completions had not been copied back, and returned at once when
  there were none. On 200,000 post-only ticks (Core Ultra 7 258V, Linux
  7.2.15, one P-core, 5 runs a session), enters fell from 200,000 to none,
  and each tick from 176 to 25 ns and from 132 to 18 ns in two sessions:
  −86%, far beyond the post-only threshold of either. That is a
  microbenchmark of a tick zoxy does not have. By its code (zoxy
  `dbe4b26`, `Server.start` and `ZevIo.armSignalWait`) it arms its
  listeners' accepts and a signal wait before `run`, and re-arms the wait
  inside its own callback, so while `run` serves some kernel op is always
  outstanding and the skip never fires. The count's own cost — an add per
  submit and cancel and a subtraction per reap — was not resolved:
  another workload loaded the host through both sessions, and the other
  seven scenarios, inside the guard, had thresholds of 7–275%. With no
  production tick to win, it stays out; the candidate and its scenario are
  in #22. Only zoxy's teardown drain, after it cancels the signal wait,
  ticks with nothing outstanding, and that is not a hot path: the skip is
  worth revisiting only for a consumer with no standing kernel op.
  Whatever is tried here, an enter
  is never skipped while kernel work is outstanding: under
  `DEFER_TASKRUN` only an enter that gets events runs its task work
  (documented: io_uring_setup(2), `IORING_SETUP_DEFER_TASKRUN`).

## 9. The kqueue backend

Readiness emulating completion. Sockets are non-blocking. Each op is
attempted when the backend next reaps; one that would block is registered
`EV_ONESHOT` on its filter and attempted again on readiness. kqueue holds
one registration per descriptor and filter, so ops waiting on the same one
— many datagram receives on one socket — form a chain behind a single
registration, found through a fixed table sized at init to twice the
completion budget (`src/backend/waiters.zig`, backend-neutral so its bounds
are tested on every host); readiness retries the whole chain, and a
waiter that still blocks joins the new chain's end through its tail, so
one event that sends n receives back to wait costs O(n), not O(n²); a
cancel unlinks one waiter, and the registration goes with the last.
Results go to a FIFO sized to the completion budget, in io_uring's
encoding. A
provided-buffer receive takes its buffer at readiness and reports
`NoBuffers` when the group is empty, as io_uring does. Cancel deletes the
registration immediately. Notifiers are a pipe. File writes are blocking
writes (development only). UDP GSO is reported unavailable
(`udpSegmentsMax` is 1). kqueue performance is not measured.

A unix-socket `listen` whose path exists fails with `AddressInUse` on
every backend: zev never deletes a socket file, so removing a stale one is
the caller's startup step. How long a path may be is each backend's
(`Loop.unix_path_bytes_max`): 107 bytes on io_uring and the simulator,
Darwin's 103 on kqueue, so the development platform's shorter limit does
not constrain production.

## 10. Testing and gates

- `zig build test`: unit tests, size guards, a reflection test that no
  public function but `init` and `deinit` takes an allocator, and the
  conformance suite on the host backends.
- `zig build conformance`: one suite of eleven scenarios on every backend
  the host can run (io_uring on Linux, kqueue on macOS, the simulator
  everywhere, with and without faults); `-Dlinux-docker` runs the Linux
  binary in a container from macOS.
- `zig build sim -- [first] [count]`: seeded workloads — dialling clients
  under dial and idle deadlines, an echoing server with idle deadlines,
  cancels racing completions, under per-seed faults — checking that arms
  equal deliveries, received bytes are a prefix of those sent, every owner
  drains and every socket closes; each seed runs twice and the traces must
  match. A failure prints its seed.
- `zig build costs`: the structural cost table (`costs.zon`), exact.
- `zig build lint`: function length, unbounded loops, OS-import boundary,
  no `anytype` in a public signature.
- `zig build cross`, `zig build fmt`, and `zig build ci` for all of them.

zoxy holds the adapter to its own seam as well: its contract suite runs
its generic scenarios against `ZevIo`, and its live gate (`zig build smoke
-Dio-backend=zev`) runs the real proxy on zev, on kqueue and — built for
Linux and run in a container — on io_uring.
- `zig build bench -- --compare <ref>`: the wall-clock A/B guard
  (CLAUDE.md).

## 11. Where this differs from the report

- **Cancels are not `IOSQE_CQE_SKIP_SUCCESS`.** Every cancel produces one
  completion of its own. That costs one CQE per cancel — cancels are rare —
  and buys exact accounting: `cancels_in_flight` is decremented by an
  observed completion, so the completion-queue bound is a count, not an
  argument about which cancels the kernel suppressed. The flag was
  measured (#8): with it set, and a cancel's entry released when its
  target delivers `Canceled`, the cancel storm at 1,000 connections moved
  by +0.7% against a 3.5% threshold on the bench host, nothing else
  moving. A suppressed CQE is lost next to the cost of cancelling the
  target. The release rule would also need a proof, not checked against
  the kernel, that no target ends `Canceled` after its cancel answered
  `EALREADY` (io-wq work that is already running), or one completion
  would be released twice.
- **Socket calls are in the contract.** The report placed listen, bind and
  socket options in a caller-owned platform interface. They are in zev
  because the simulator's virtual network needs them and the conformance
  suite cannot run without them. Process utilities stay out.
- **Synchronous calls keep their errno.** `listen`, `udpBind`, the socket
  options and `notifierInit` return named errors, and `Loop.lastErrno()`
  answers the errno behind the last one that failed.
- **A buffer group of any size.** io_uring's ring is a power of two, but the
  group holds exactly the count the caller states, up to 2^15: zoxy sizes
  it from its config.
- **Owners are mandatory.** Every type that arms anything embeds an
  `Owner`, which is what makes drain notification and the exactly-once
  assertions the library's rather than the caller's.
- **The kqueue backend is kept** for macOS development, under the rule
  that it has no vote in the API (§2); the report had dropped it.
- **No plain-ring fallback.** zoxy today gives a kernel older than 6.1 a
  plain ring; zev refuses it with `KernelTooOld`. Without `DEFER_TASKRUN`
  completions arrive through signalled task work — a ring no gate
  measures — and 6.1 is the baseline the report and CLAUDE.md set.
- **The benchmark guard needs two conditions.** A regression is a median
  worse by more than twice the baseline's run-to-run spread *and* every
  candidate run slower than every baseline run: a spread estimated from a
  handful of runs alone failed identical code. The bar is the baseline's
  spread only, so a candidate that adds jitter cannot widen its own
  threshold; the ordering condition bounds a false failure at 1 in
  C(2n, n). On the bench host this rule raised no flag in A/A at five and
  nine runs (#1).
