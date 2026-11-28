# io_uring for network servers and proxies: state of the art as of November 2026

Scope and method. Linux only; sockets (TCP, UDP, AF_UNIX). State as of 2026-11-28: latest release is Linux 7.3 (October 2026, inferred from the 7.4 merge window opening around 2026-10-24); mainline is 7.4-rc4. "Documented" means liburing man pages, the liburing wiki, or kernel docs. "Observed" means I read the kernel source at torvalds/linux master (7.4-rc4) and the behaviour is an implementation detail that may differ on older kernels. Version numbers come from the liburing man pages and from Jens Axboe's merge-window pull requests (the merge commit messages in torvalds/linux); where they disagree it is stated. lore.kernel.org and patchwork were not readable in this session (bot wall), so cover-letter numbers are quoted from the merge commits, LWN, or search-engine extracts and are marked when second-hand.

## 1. Feature matrix: which io_uring networking features exist and in which kernel

### Takeaway
Everything a single-threaded proxy ring needs for an idiomatic design (multishot accept and recv, ring-mapped provided buffers, SINGLE_ISSUER + DEFER_TASKRUN, direct descriptors, registered ring fd, SEND_ZC) is present by 6.1; the features that change the send/receive architecture again are 6.10 (bundles, provided buffers for send), 6.12 (incremental buffer consumption, min-wait, absolute wait timers) and 6.13 (ring resize, registered wait regions). 2025–2026 kernels (6.13–7.3) added mostly zero-copy receive (6.15+), security filtering (7.0), and refinements; nothing after 6.13 is required for a conventional TCP/UDP proxy.

### Cited Findings

Table: feature, first kernel, source. "enter(2)/setup(2)/register(2)" are the liburing man pages.

| Feature | Kernel | Source and notes |
|---|---|---|
| IORING_OP_SENDMSG / RECVMSG | 5.3 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_OP_TIMEOUT (relative, IORING_TIMEOUT_ABS) | 5.4 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_OP_ACCEPT, CONNECT, ASYNC_CANCEL (by user_data), LINK_TIMEOUT, TIMEOUT_REMOVE | 5.5 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_FEAT_NODROP (overflowed CQEs kept in kernel instead of dropped) | 5.5 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| IORING_OP_SEND / RECV / CLOSE | 5.6 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| Legacy provided buffers (IORING_OP_PROVIDE_BUFFERS, IOSQE_BUFFER_SELECT) | 5.7 | [Axboe, "io_uring and networking in 2023"](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023); [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_FEAT_FAST_POLL (internal poll instead of worker threads for sockets) | 5.7 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| IORING_ENTER_EXT_ARG (wait timeout passed to io_uring_enter, no timeout SQE) | 5.11 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_OP_SHUTDOWN; IORING_TIMEOUT_UPDATE | 5.11 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| Multishot poll | 5.13 | [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023) |
| Direct (fixed) descriptors instantiated by accept/open ("accept_direct") | 5.15 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) ("the 5.15 kernel, where direct descriptors were introduced") |
| IORING_TIMEOUT_BOOTTIME / REALTIME clock selection | 5.15 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_TIMEOUT_ETIME_SUCCESS | 5.16 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IOSQE_CQE_SKIP_SUCCESS | 5.17 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_OP_MSG_RING (8 bytes of data to another ring) | 5.18 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2); [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023) |
| Registered ring fd (IORING_REGISTER_RING_FDS, IORING_ENTER_REGISTERED_RING) | 5.18 | [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [commit e7a6c00dc77a](https://github.com/torvalds/linux/commit/e7a6c00dc77a) |
| IORING_SETUP_SUBMIT_ALL | 5.18 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| Multishot accept (and multishot accept direct) | 5.19 | [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023); [io_uring_prep_accept(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_accept.3) |
| Ring-mapped provided buffers (IORING_REGISTER_PBUF_RING) | 5.19 | [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [commit c7fb19428d67](https://github.com/torvalds/linux/commit/c7fb19428d67) |
| IORING_CQE_F_SOCK_NONEMPTY (recv), IORING_RECVSEND_POLL_FIRST | 5.19 | [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023); [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3) |
| IORING_SETUP_COOP_TASKRUN, IORING_SETUP_TASKRUN_FLAG | 5.19 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| IORING_OP_SOCKET (incl. direct variant) | 5.19 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| Cancel by fd (IORING_ASYNC_CANCEL_FD), _ALL, _ANY | 5.19 | [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3) |
| Sparse fixed-file table registration (IORING_RSRC_REGISTER_SPARSE) | 5.19 | [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [io_uring_register_files(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_register_files.3) |
| -EBADR from io_uring_enter when a CQE was really dropped | 5.19 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| Multishot recv and multishot recvmsg | 6.0 | [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3); [io_uring_prep_recvmsg(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recvmsg.3) |
| IORING_OP_SEND_ZC with IORING_CQE_F_NOTIF notification CQE; IORING_RECVSEND_FIXED_BUF | 6.0 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_SETUP_SINGLE_ISSUER | 6.0 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| MSG_RING passing of direct descriptors between rings | 6.0 | [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023) |
| IORING_REGISTER_FILE_ALLOC_RANGE; IORING_REGISTER_SYNC_CANCEL; IORING_ASYNC_CANCEL_FD_FIXED | 6.0 | [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3) |
| IORING_SETUP_DEFER_TASKRUN | 6.1 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2); [commit c0e0d6ba25f1](https://github.com/torvalds/linux/commit/c0e0d6ba25f1) |
| IORING_OP_SENDMSG_ZC | 6.1 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| IORING_REGISTER_USE_REGISTERED_RING (register calls via the registered ring index) | 6.3 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| Kernel-allocated, user-mmapped buffer rings (IOU_PBUF_RING_MMAP) | 6.4 (inferred from commit date 2023-03-14, i.e. the 6.4 cycle) | [commit c56e022c0a27](https://github.com/torvalds/linux/commit/c56e022c0a27); flag defined in [uapi io_uring.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/io_uring.h) |
| Multishot timeout (IORING_TIMEOUT_MULTISHOT) | 6.4 | [io_uring_prep_timeout(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_timeout.3) |
| IORING_SETUP_NO_MMAP, IORING_SETUP_REGISTERED_FD_ONLY | 6.5 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| Socket uring_cmd: SOCKET_URING_OP_SIOCINQ / SIOCOUTQ | 6.6 per pull request; man page text reads "6.7" | [6.6 pull, merge c1b7fcf3f6d9](https://github.com/torvalds/linux/commit/c1b7fcf3f6d9) ("Initial support for socket operations through io_uring. Latter half ... 6.7 ... get/setsockopt"); [io_uring_prep_cmd_sock(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cmd_sock.3) |
| IORING_SETUP_NO_SQARRAY | 6.6 | [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2) |
| Cancel by opcode (IORING_ASYNC_CANCEL_OP), explicit _USERDATA | 6.6 | [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3) |
| kernel.io_uring_disabled / io_uring_group sysctls | 6.6 (commit dated 2023-08-21, in the for-6.6 branch) | [commit 76d3ccecfa18](https://github.com/torvalds/linux/commit/76d3ccecfa186af3120e206d62f03db1a94a535f) |
| SOCKET_URING_OP_GETSOCKOPT / SETSOCKOPT | 6.7 | [io_uring_prep_cmd_sock(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cmd_sock.3) |
| IORING_OP_FIXED_FD_INSTALL (turn a direct descriptor into a normal fd); IORING_REGISTER_PBUF_STATUS | 6.8 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2); [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2) |
| NAPI busy-poll registration (IORING_REGISTER_NAPI) | 6.9 | [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2) |
| Recv/send bundles (IORING_RECVSEND_BUNDLE, IORING_FEAT_RECVSEND_BUNDLE); provided buffers for send | 6.10 | [6.10 pull, merge 9961a7859446](https://github.com/torvalds/linux/commit/9961a7859446); [io_uring_prep_send(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_send.3) |
| IORING_ACCEPT_DONTWAIT, IORING_ACCEPT_POLL_FIRST, SOCK_NONEMPTY on accept | 6.10 | [What's new with io_uring in 6.10](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.10) |
| SEND_ZC buffer coalescing (large zero-copy send speedup) | 6.10 | [6.10 pull, merge 9961a7859446](https://github.com/torvalds/linux/commit/9961a7859446) |
| IORING_OP_BIND, IORING_OP_LISTEN | 6.11 | [6.11 pull, merge 3a56e2417329](https://github.com/torvalds/linux/commit/3a56e2417329); [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| Min-wait batching (min_wait_usec in io_uring_getevents_arg, IORING_FEAT_MIN_TIMEOUT) | 6.12 | [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12); [commit 1100c4a2656d](https://github.com/torvalds/linux/commit/1100c4a2656d) |
| Absolute wait timers (IORING_ENTER_ABS_TIMER) and IORING_REGISTER_CLOCK (MONOTONIC or BOOTTIME) | 6.12 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2); [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12) |
| Incremental buffer consumption (IOU_PBUF_RING_INC, IORING_CQE_F_BUF_MORE) | 6.12 | [commit ae98dbf43d75](https://github.com/torvalds/linux/commit/ae98dbf43d75); [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12) |
| Ring resizing (IORING_REGISTER_RESIZE_RINGS; DEFER_TASKRUN rings only) | 6.13 | [io_uring_resize_rings(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_resize_rings.3); [6.13 pull, merge 8350142a4b4c](https://github.com/torvalds/linux/commit/8350142a4b4c) |
| Registered wait regions (IORING_ENTER_EXT_ARG_REG, IORING_REGISTER_MEM_REGION) | 6.13 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2); [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c) |
| Static NAPI tracking (IO_URING_NAPI_TRACKING_STATIC, add/del NAPI id) | 6.13 | [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c); [uapi io_uring.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/io_uring.h) |
| Synchronous MSG_RING without owning a ring (IORING_REGISTER_SEND_MSG_RING) | 6.13 | [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c) |
| Bundles for incrementally consumed buffers and for non-multishot requests | 6.15 | [6.15 pull, merge 91928e0d3cc2](https://github.com/torvalds/linux/commit/91928e0d3cc2) |
| IORING_ENTER_NO_IOWAIT / IORING_FEAT_NO_IOWAIT | 6.15 | [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2) |
| Zero-copy receive, zcrx (IORING_OP_RECV_ZC, IORING_REGISTER_ZCRX_IFQ) | 6.15 | [6.15 zcrx pull, merge ca0b04ba0b35](https://github.com/torvalds/linux/commit/ca0b04ba0b35) |
| IORING_OP_EPOLL_WAIT (reap epoll events through the ring) | 6.15 | [6.15 epoll pull, merge 6df9d086ffcb](https://github.com/torvalds/linux/commit/6df9d086ffcb) |
| Vectored registered buffers (READV_FIXED/WRITEV_FIXED, networking) | 6.15 | [6.15 reg-vec pull, merge eff5f16bfd87](https://github.com/torvalds/linux/commit/eff5f16bfd87) |
| zcrx: multiple interface queues per ring; dma-buf backed areas; IORING_OP_PIPE | 6.16 | [6.16 pull, merge 49fffac983ac](https://github.com/torvalds/linux/commit/49fffac983ac) |
| Multishot recv per-iteration length cap (sqe->len) and total cap (sqe->optlen) | 6.17 | [6.17 pull, merge c3018a2c6ada](https://github.com/torvalds/linux/commit/c3018a2c6ada); [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3) |
| SOCKET_URING_OP_TX_TIMESTAMP; IORING_SEND_VECTORIZED (iovec with plain SEND/SEND_ZC) | 6.17 | [6.17 pull](https://github.com/torvalds/linux/commit/c3018a2c6ada); [kernelnewbies Linux 6.17](https://kernelnewbies.org/Linux_6.17) |
| Mixed-size CQEs (IORING_SETUP_CQE_MIXED); IORING_REGISTER_QUERY; uring_cmd multishot | 6.18 | [6.18 pull, merge 5832d26433f2](https://github.com/torvalds/linux/commit/5832d26433f2) |
| Mixed-size SQEs (IORING_SETUP_SQE_MIXED); SOCKET_URING_OP_GETSOCKNAME (getsockname and getpeername); IORING_REGISTER_ZCRX_CTRL; zcrx shared between rings | 6.19 | [6.19 pull, merge 0abcfd8983e3](https://github.com/torvalds/linux/commit/0abcfd8983e3) |
| cBPF opcode filters and task-inherited restrictions (IORING_REGISTER_BPF_FILTER) | 7.0 | [kernelnewbies Linux 7.0](https://kernelnewbies.org/Linux_7.0) |
| Non-circular SQ (IORING_SETUP_SQ_REWIND; needs NO_SQARRAY, incompatible with SQPOLL) | 7.0 | [7.0 pull, merge f5d4feed174c](https://github.com/torvalds/linux/commit/f5d4feed174c); [uapi io_uring.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/io_uring.h) |
| zcrx large (>4K) rx buffers | 7.0 | [7.0 zcrx pull, merge 041c16acbafb](https://github.com/torvalds/linux/commit/041c16acbafb) |
| BPF struct_ops driven event loop; IORING_TIMEOUT_IMMEDIATE_ARG (timeout value in the SQE); SEND_ZC vectorized registered buffers; separate notification user_data via sqe->addr3; pbuf ring min_left | 7.1 | [7.1 pull, merge 23acda7c221a](https://github.com/torvalds/linux/commit/23acda7c221a); [kernelnewbies Linux 7.1](https://kernelnewbies.org/Linux_7.1) |
| Registered buffers for plain SEND and RECV; opcode filtering on CONNECT; zcrx notifications; task_work lists reworked to FIFO | 7.2 | [7.2 pull, merge 9b40ba14edcd](https://github.com/torvalds/linux/commit/9b40ba14edcd) |
| zcrx dynamic area provisioning | 7.3 | [7.3 pull, merge f5437ff7299e](https://github.com/torvalds/linux/commit/f5437ff7299e) |
| Hardening pass over cancel, io-wq, timeouts, poll; dma-buf registered buffers | 7.4 (rc as of Nov 2026) | [7.4 pull, merge fa899d500a0e](https://github.com/torvalds/linux/commit/fa899d500a0e); [7.4 dma-buf pull, merge ed02f4f7ad9b](https://github.com/torvalds/linux/commit/ed02f4f7ad9b) |

Other facts tied to the matrix:

- Kernel release dates: 6.12 on 17 Nov 2024, 6.13 on 19 Jan 2025, 6.14 on 24 Mar 2025, 6.16 on 27 Jul 2025, 6.17 on 28 Sep 2025, 6.18 on 30 Nov 2025, 6.19 on 8 Feb 2026, 7.0 on 12 Apr 2026, 7.1 on 14 Jun 2026, 7.2 on 16 Aug 2026 — [kernelnewbies LinuxVersions](https://kernelnewbies.org/LinuxVersions). Mainline Makefile reads 7.4-rc4 on 2026-11-28 — [torvalds/linux Makefile](https://github.com/torvalds/linux/blob/master/Makefile).
- 6.14 had no networking feature; it consolidated "the various user mapped features into a concept called regions" — [6.14 pull, merge a312e1706ce6](https://github.com/torvalds/linux/commit/a312e1706ce6).
- Ring size caps are unchanged in 7.4-rc4: `IORING_MAX_ENTRIES 32768`, `IORING_MAX_CQ_ENTRIES (2 * IORING_MAX_ENTRIES)` = 65536 — [io_uring/io_uring.h](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.h).
- A buffer group holds at most 65536 buffer IDs (`MAX_BIDS_PER_BGID (1 << 16)`) — [io_uring/kbuf.c](https://github.com/torvalds/linux/blob/master/io_uring/kbuf.c).
- Fixed-file table: at most `1U << 20` entries and at most `rlimit(RLIMIT_NOFILE)` entries, else -EMFILE; registered buffers at most `1U << 14` — [io_uring/rsrc.c](https://github.com/torvalds/linux/blob/master/io_uring/rsrc.c).
- zcrx hardware requirements: header/data split, flow steering, and RSS, all configured out of band with ethtool; the ring must be created with SINGLE_ISSUER, DEFER_TASKRUN and CQE32 or CQE_MIXED — [kernel doc, io_uring zero copy Rx](https://docs.kernel.org/networking/iou-zcrx.html).
- zcrx driver support at merge time: Broadcom bnxt first; "Google gve should already support this, and Mellanox mlx5 support is WIP" — [zcrx v13 cover letter on LWN](https://lwn.net/Articles/1009502/).
- zcrx works "with any TCP socket"; steering rules are deliberately left out of the API — [Begunkov, "Evolution of io_uring Zero-Copy Receive", Netdev 0x1A 2026](https://netdevconf.info/0x1A/docs/netdev-0x1a-paper41-talk-paper.pdf).
- SEND_ZC semantics: first CQE "may likely contain IORING_CQE_F_MORE", a second CQE with IORING_CQE_F_NOTIF and res 0 follows; "Zerocopy execution is not guaranteed and may fall back to copying"; may fail with -EOPNOTSUPP; "Even errored requests may generate a notification" — [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Ring resize: only for DEFER_TASKRUN rings; "It is not legal to resize a CQ ring that is in an overflow condition"; pending entries are copied — [io_uring_resize_rings(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_resize_rings.3).
- 7.0 filters exist because "Due to its design, io_uring doesn't play well with the system call filtering done by system calls like seccomp"; filters are per task, inherited across fork, and can only be tightened — [kernelnewbies Linux 7.0](https://kernelnewbies.org/Linux_7.0).
- liburing uses NO_SQARRAY by default since liburing 2.6 — [liburing CHANGELOG](https://github.com/axboe/liburing/blob/master/CHANGELOG).

### Inferences
- The team's stated minimums are right: provided-buffer rings need 5.19 and the SINGLE_ISSUER | COOP_TASKRUN | DEFER_TASKRUN set needs 6.1. COOP_TASKRUN is redundant when DEFER_TASKRUN is set; proxy.c only sets COOP_TASKRUN when neither DEFER_TASKRUN nor SQPOLL is used (see section 2).
- A sensible tiering for a new library: baseline 6.1 (multishot accept/recv, pbuf rings, DEFER_TASKRUN, direct fds, SEND_ZC); tier 2 at 6.10–6.13 (send via provided buffers and bundles, incremental buffers, min-wait, absolute wait timer, ring resize, registered wait regions); tier 3 optional (zcrx 6.15+, mixed CQEs 6.18, filters 7.0). 6.12 is the practical "modern" floor because the enterprise and LTS distros of 2025 ship it (section 7).
- All features should be probed at runtime (IORING_REGISTER_PROBE, feature bits, or IORING_REGISTER_QUERY on 6.18+) rather than inferred from uname, because enterprise kernels backport selectively.

### Gaps
- IORING_SEND_ZC_REPORT_USAGE: defined in the uapi header, first-kernel version not confirmed in this session (believed 6.2).
- SIOCINQ/SIOCOUTQ version disagreement (6.6 pull request vs "6.7" in the man page) not resolved against a tagged tree.
- The 6.15 release date was not read reliably (May 2025). The exact 7.3 release date was not found on kernelnewbies; October 2026 is inferred.
- I did not verify per-driver zcrx support in 2026 beyond bnxt, gve and mlx5 mentioned in 2025–2026 sources.
- No 7.x feature specific to AF_UNIX sockets was found.

## 2. Canonical guidance: Axboe's 2023 document, later updates, and liburing examples/proxy.c

### Takeaway
Kernel-developer guidance has been stable since 2023: one ring per thread with SINGLE_ISSUER + DEFER_TASKRUN, a single submit-and-wait syscall per loop iteration, multishot accept, one multishot recv per socket fed by a ring-mapped provided-buffer group, direct descriptors plus a registered ring fd, and a CQ sized so it never overflows. The 2024 additions are: send through a per-connection provided-buffer ring with bundles (which removes the need to serialize sends), incremental buffer consumption, and min-wait batching. proxy.c is the reference implementation, but it is a thread-and-ring per connection, not a multiplexed loop.

### Cited Findings

Axboe, "io_uring and networking in 2023" (dated 2023-02-14):
- Swapping epoll for io_uring readiness notifications "does not lead to an outcome that fully takes advantage of what io_uring offers"; "a change to the IO event loop must be done" — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Batching: submit and wait in one syscall with `io_uring_submit_and_wait()`; process completions, prepare new SQEs, repeat — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Multishot: check IORING_CQE_F_MORE; "If this flag isn't set, the application must re-arm this request"; multishot accept since 5.19, multishot receive since 6.0 — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Provided buffers: picking a buffer at submit time "doesn't scale very well and leads to excessive memory consumption" for applications "handling hundreds of thousands of requests"; ring-mapped buffers (5.19) are "vastly more efficient" than the legacy type and "should be preferred" — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- ENOBUFS: a request fails with -ENOBUFS when the group is empty; suggested handling is multiple buffer groups used round-robin, replenish and re-arm — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Socket state: use IORING_CQE_F_SOCK_NONEMPTY and IORING_RECVSEND_POLL_FIRST to avoid pointless receive attempts on an empty socket — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Task work: COOP_TASKRUN avoids the IPI but task work still runs on every kernel transition; DEFER_TASKRUN runs it only when the application waits for completions and "has shown to yield very nice benefits in terms of efficiency"; "Not sharing a ring between threads is the recommended way to use rings in general" — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).
- Direct descriptors and zero-copy transmit were deferred to "a future installment" — [networking in 2023](https://github.com/axboe/liburing/wiki/io_uring-and-networking-in-2023).

Later updates by Axboe (the liburing wiki has only three pages as of November 2026: the 2023 document, 6.10, and 6.11/6.12 — [wiki Home](https://github.com/axboe/liburing/wiki)):
- 6.10: bundles reduce "the roundtrip through the networking stack from N per N buffers to just a single one"; on the send side they eliminate "the need to serialize sends on a single socket"; send zero-copy crossover "is now around 3000 byte packets" — [What's new in 6.10](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.10).
- 6.12 min-wait: wait for n events for at most t; if t elapses with at least one event, return; if none, keep waiting up to T; the transition "does not entail any context switches" — [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12).
- 6.12 incremental consumption: register large buffers and let each receive consume only what it needs; the same buffer ID is reported repeatedly with IORING_CQE_F_BUF_MORE until exhausted; must not be combined with IOSQE_ASYNC — [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12).
- 6.15: legacy (non-ring) provided buffers are being reduced in complexity; "For years, we've been pushing the ring provided buffers as the way to go" — [6.15 pull](https://github.com/torvalds/linux/commit/91928e0d3cc2).
- 6.13 motivation for ring resize: sizing the CQ for the busiest case "can be wasteful"; "start small and grow the ring, if needed" — [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c).

Begunkov, "io_uring meets network" (Kernel Recipes 2023 slides, as extracted by a page fetch; wording approximate):
- One ring per process with SINGLE_ISSUER and DEFER_TASKRUN; processes talk through MSG_RING; serve many sockets per ring to improve batching; one recv request per socket backed by a provided buffer pool; plain SEND/SENDMSG are usually fine and often complete inside the submit call — [Speaker Deck: On the way to io_uring networking](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- POLL_FIRST is useful for receives and "usually not useful for sends"; MSG_WAITALL makes io_uring retry short I/O only on stream sockets — [Speaker Deck](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- Multishot requests are terminated when the CQ overflows; resubmit after recoverable failures (out of buffers, full CQ, -ENOMEM); linked requests do not combine well with multishot — [Speaker Deck](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- IORING_OP_CLOSE does not tear down a connection that still has in-flight requests; cancel them or shut the socket down first — [Speaker Deck](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- Fixed files reduce per-request refcounting, suit sends, were "not recommended" for potentially long-running requests, and give no benefit to multishot requests — [Speaker Deck](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- The long-running-request problem with fixed files was a real kernel limitation until 6.13: resource nodes were serialized per ring, so "one file waiting on IO could hold up putting and freeing of other unrelated files. Now each node is handled separately" — [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c).

Dissection of liburing `examples/proxy.c` ((C) 2024 Jens Axboe; added in liburing 2.6 — [liburing CHANGELOG](https://github.com/axboe/liburing/blob/master/CHANGELOG)):
- Threading model: the main thread owns a ring with one multishot accept (direct variant when fixed files are on); every accepted connection gets its own pthread and its own ring (`struct conn` embeds `struct io_uring ring` and `pthread_t thread`; `MAX_CONNS 1024`). The accepted direct descriptor is handed to the connection's ring with `io_uring_prep_msg_ring_fd()` — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Ring setup: `SINGLE_ISSUER | CLAMP | CQSIZE` with `cq_entries = 1024`, default SQ size 128; DEFER_TASKRUN on by default; COOP_TASKRUN only "If neither DEFER_TASKRUN or SQPOLL is used"; optional NO_MMAP with huge pages — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Comment on DEFER_TASKRUN: "It's generally the preferred and recommended way to setup a ring" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Comment on CQ sizing: "it's very important to never overflow the CQ ring. Events will not be dropped if this happens, but it does slow the application down in dealing with overflown events" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Comment on SQ sizing: "The SQ ring size need not be larger than any batch of requests that need to be prepared before submit. Normally in a loop we'd only need a few, if any, particularly if multishot is used" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Fixed files and ring fd: a sparse file table is registered and the ring fd is registered; rationale is fget/fput overhead, "Particularly for threaded applications ... as the file table is shared"; the kernel-allocated direct slot "does not abide by the POSIX mandated 'lowest free must be returned'" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Buffers: two buffer rings per connection, `in_br` for receive and `out_br` for send, defaults `nr_bufs = 256`, `buf_size = 32` (deliberately tiny for benchmarking), optional IOU_PBUF_RING_INC and 2MB huge pages — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Receive: multishot recv (default on) with `IOSQE_BUFFER_SELECT`, NULL/0 address and length, optional `IORING_RECVSEND_BUNDLE`; exactly one recv pending per direction — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Relay without a userspace copy: a received buffer's address and length are added straight to the outgoing buffer ring (`send_append`); when the send completes the buffer is returned to the receive ring (`handle_send_ring`) — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Send: with the send ring, one send SQE with `IOSQE_BUFFER_SELECT`, NULL buffer, `MSG_WAITALL | MSG_NOSIGNAL`, optionally bundle; only one send in flight (`pending_send`). Comment: "If 'send_ring' is used and the kernel supports it, we can skip serializing sends as the data will be ordered regardless" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Without the send ring it serializes manually with two swapped iovec arrays: "we use the vec to serialize the sends to avoid reordering", flagging each send MSG_MORE except the last — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Backpressure: on -ENOBUFS it defers re-arming receive "until we've replenished half of the buffer pool by processing pending sends"; a send is submitted when the recv stops (no F_MORE) or when `nr_bufs / 2` buffers are queued — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Zero-copy mode: registers the receive buffers as fixed buffers and uses `send_zc` with IORING_RECVSEND_FIXED_BUF; comment: "Waiting on an ACK for each packet will slow us down tremendously, so do all of our sends and then wait for the ACKs to come in" before re-arming receive — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Teardown: `io_uring_prep_cancel_fd` (with IORING_ASYNC_CANCEL_FD_FIXED) for both sockets, then a shutdown SQE linked to a close SQE with `IOSQE_IO_LINK | IOSQE_CQE_SKIP_SUCCESS` on the shutdown; both SQEs are fetched up front because "links are not valid across separate submissions" — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Event loop: `io_uring_submit_and_wait_timeout(ring, &cqe, to_wait, ts, NULL)`, iterate with `io_uring_for_each_cqe`, then one `io_uring_cq_advance(ring, i)` ("more efficient to mark a batch as seen"); `wait_batch > 1` with DEFER_TASKRUN "can provide a substantial reduction in context switch rate"; example "-w8 -t250" for 8 events or 250 usec — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- NAPI busy poll is an opt-in flag (`io_uring_register_napi`), tolerated as unavailable on -EINVAL — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Throughput claim accompanying proxy.c and bundles (Axboe, "[PATCHSET v2 0/5] Send and receive bundles", 20 Apr 2024, retrieved through a search extract of the lore thread): proxy relaying 32-byte packets between three machines on a 10G link took about 3462 ms (1183 Mbit/s) with the send ring alone versus about 844 ms (4853 Mbit/s) with send ring plus bundles; bundles reached full link bandwidth at around 80-byte packets — [lore thread](https://lore.kernel.org/all/87cyqdzlb8.fsf@mailhost.krisman.be/T/).

Talks 2023–2026 found:
- Netdev 0x17 (2023), "Zero Copy Receive using io_uring", David Wei and Pavel Begunkov — [netdevconf 0x17](https://netdevconf.info/0x17/sessions/talk/zero-copy-receive-using-io_uring.html).
- Kernel Recipes 2024, "Efficient zero-copy networking using io_uring" — [kernel-recipes.org](https://kernel-recipes.org/en/2024/schedule/efficient-zero-copy-networking-using-io_uring/).
- Netdev 0x1A (13–16 July 2026, Rome), Pavel Begunkov, "io_uring ZCRX: Progress and Next Steps" — [netdevconf 0x1A](https://www.netdevconf.org/0x1A/sessions/talk/io_uring-zcrx-progress-and-next-steps.html).

Independent academic guidance (Jasny, El-Hindi, Ziegler, Leis, Binnig, "High-Performance DBMSs with io_uring: When and How to use it", arXiv Dec 2025, PVLDB 19):
- Use DEFER_TASKRUN with single issuer; use SQPOLL only when a dedicated core is justified; avoid io-wq fallback; ring per thread with computation and I/O in the same thread; "Treating io_uring as a drop-in replacement in a traditional I/O-worker design is inadequate" — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2).

### Inferences
- Recommended architecture for a single-threaded proxy ring, composed from the above: ring flags SINGLE_ISSUER | DEFER_TASKRUN (+ CQSIZE, CLAMP, NO_SQARRAY, and SUBMIT_ALL if the library wants per-SQE error CQEs rather than a short submit); one `io_uring_enter` per loop iteration that both submits and waits (EXT_ARG timeout; min-wait on 6.12+); one multishot accept per listener; one multishot recv per connection direction on a shared or per-class buffer ring; sends either strictly one in flight per socket with MSG_WAITALL (baseline) or a per-socket send buffer ring with bundles (6.10+); a sparse direct-descriptor table and registered ring fd; teardown as cancel-by-fd then close.
- proxy.c's per-connection buffer rings do not transfer directly to a ring multiplexing tens of thousands of connections: buffer group IDs are 16-bit and each group is a kernel object, and bundle sends need one out-ring per socket to keep per-socket ordering. A multiplexed proxy will more plausibly share one or a few receive rings across all connections and keep per-connection send rings only if bundles are used. This is my inference; I found no kernel-developer text addressing the many-connections-per-ring send-ring layout.
- proxy.c relays the same memory (recv buffer becomes send buffer). An L7 proxy that parses and rewrites heads cannot always do that, but for the TCP relay path the pattern (recv buffer goes directly into the send ring, returned to the recv ring at send completion) avoids every userspace copy.
- For a single-threaded process the fget/fput argument for direct descriptors and the registered ring fd is weaker than in proxy.c's threaded setup, because the cost described is contention on a shared file table. The measured gains quoted in section 3 were for threaded microbenchmarks.

### Gaps
- No single 2024–2026 "io_uring and networking" refresh by Axboe exists on the wiki; guidance after 2023 is scattered over the two "What's new" pages, pull requests, man pages and proxy.c.
- Kernel Recipes 2024 slides and the Kernel Recipes 2023 PDF could not be fetched directly (certificate error); the 2023 content above comes from the Speaker Deck transcript through a summarizing fetch, so quotes are approximate.
- I could not open the bundles cover letter itself; the 32-byte-packet numbers are second-hand from a search extract.
- proxy.c has no README; all claims are from source comments. No Axboe talk dedicated to proxy.c was found.

## 3. Measured benefits (who, what, where, when)

### Takeaway
Hard numbers exist mainly for micro-features on microbenchmarks (ring buffers, registered ring fd, MSG_RING), for bundles on tiny packets, for zero-copy send thresholds, and for zero-copy receive on 200–400G NICs. For the features a proxy uses most (DEFER_TASKRUN, multishot recv, provided buffers versus per-connection buffers at high idle counts, direct descriptors) published measurements are thin, contrived, or absent, and one independent 2025 study found several of them neutral or negative outside specific payload ranges.

### Cited Findings

| Feature | Result | Workload, hardware, kernel, date, who |
|---|---|---|
| DEFER_TASKRUN | "can reduce request latency by 50%" in "a contrived example" | netbench fork; client sends 2k and gets 2k back while the server makes extra syscalls; no hardware given; patch for 6.1, Aug 2022; Dylan Yudaken (Meta) — [commit c0e0d6ba25f1](https://github.com/torvalds/linux/commit/c0e0d6ba25f1) |
| Ring-mapped provided buffers vs legacy | NOPs/sec: no buffers ~30M; legacy provided 16M (replenish 32) and 10M (replenish 1); ring buffers ~27M either way | NOP benchmark, ring of 128, batches of 32; no hardware given; 5.19, Apr 2022; Jens Axboe — [commit c7fb19428d67](https://github.com/torvalds/linux/commit/c7fb19428d67) |
| Registered ring fd | +15% at 1 request per syscall, +13% at 2, +11% at 4 | NOP microbenchmark, threaded process; 5.18, Mar 2022; Jens Axboe — [commit e7a6c00dc77a](https://github.com/torvalds/linux/commit/e7a6c00dc77a) |
| Multishot recv | No number in the commit; stated benefits: next receive queued immediately, better batching when more data is pending, "Poll is only armed once and reused" | 6.0, Jun 2022; Dylan Yudaken — [commit b3fdea6ecb55](https://github.com/torvalds/linux/commit/b3fdea6ecb55) |
| Send/recv bundles | 32-byte packets: 1183 Mbit/s with send ring only vs 4853 Mbit/s with bundles (about 4.1x); full 10G at ~80-byte packets | liburing proxy between three machines, 10G link; pre-6.10, Apr 2024; Jens Axboe (second-hand extract) — [lore thread](https://lore.kernel.org/all/87cyqdzlb8.fsf@mailhost.krisman.be/T/) |
| SEND_ZC after coalescing | "crossover point for send zerocopy being faster is now around 3000 byte packets", also faster than sync MSG_ZEROCOPY | "local testing"; 6.10, May 2024; Jens Axboe — [6.10 pull](https://github.com/torvalds/linux/commit/9961a7859446) |
| Zero-copy send | Below about 1 KiB zero-copy send is slower than plain send; with registered buffers up to 3.5x fewer cycles per byte for large messages | ConnectX-7 400G cluster, Linux 6.17; Dec 2025; Jasny et al. (TU Darmstadt/TUM) — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| Zero-copy send (early prototype) | "more than 200% better" than MSG_ZEROCOPY | UDP over a dummy netdev, no real NIC; Dec 2021 patch set; Pavel Begunkov, reported by LWN — [LWN 879724](https://lwn.net/Articles/879724/) |
| Zero-copy receive (zcrx) | 116.2 Gbps vs epoll 82.2 Gbps (+41%) with app and softirq on different cores; 80.9 vs 62.6 Gbps (+29%) on the same core | AMD EPYC 9454, Broadcom BCM957508 200G, 4K MTU, single TCP flow, 6.11-based kernel; Feb 2025; David Wei (Meta) — [zcrx cover letter, LWN](https://lwn.net/Articles/1009502/) |
| zcrx | "saturate a 200G link with a single CPU core"; 188 Gbit on one core reported at netdev 0x19 | Axboe local setup; Jamal Hadi Salim's report; Mar 2025 — [6.15 zcrx pull](https://github.com/torvalds/linux/commit/ca0b04ba0b35) |
| zcrx large rx buffers | 32K buffers "can decrease CPU usage by ~30% compared to 4K" (pull text); paper: 40% CPU reduction, %sys 27.78 to 8.26; Mellanox test +12% bandwidth and 20% less CPU | 200G Broadcom NICs, 9000 MTU, HW GRO, single TCP stream; 7.0, 2026; Pavel Begunkov — [7.0 zcrx pull](https://github.com/torvalds/linux/commit/041c16acbafb); [Netdev 0x1A paper](https://netdevconf.info/0x1A/docs/netdev-0x1a-paper41-talk-paper.pdf) |
| zcrx CPU placement | App and softirq on one CPU: 20.7 GB/s; split across CPUs: 18.2 GB/s with more total CPU; throughput per CPU "up to twofold lower" | same setup; 2026; Pavel Begunkov — [Netdev 0x1A paper](https://netdevconf.info/0x1A/docs/netdev-0x1a-paper41-talk-paper.pdf) |
| zcrx in an application | up to 2.5x speedup of a distributed shuffle; with 4 KiB tuples and both zero-copy paths, 400 Gbit/s saturated with 16 workers per node | six nodes, ConnectX-7 400G, Linux 6.17; Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| NAPI busy poll | Round trip 57 us default; 47 us with client busy poll 100 us; 40 us with client and server busy poll | liburing napi client/server, two hosts in one rack, 1M round trips x 5; patch written Jun 2023, merged 6.9; Stefan Roesch (Meta) — [commit 8d0c12a80cde](https://github.com/torvalds/linux/commit/8d0c12a80cde) |
| NAPI + task-run mode | DEFER_TASKRUN with NAPI gives the best latency; SQPOLL with NAPI gets worse; remote-chiplet NIC queue costs +14% (UDP) and +21% (TCP) latency without NAPI, under 1% with it | 8-byte ping-pong; Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| RECVSEND_POLL_FIRST | up to 1.5x fewer CPU cycles in RPC-style traffic | Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| Multishot recv vs single-shot | Multishot most efficient for small messages; at about 13 KiB and above plain single-shot recv wins; zero-copy receive wins above about 1 KiB | Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| Provided buffer rings | "perform worse than user-supplied buffers and help only with multishot" | Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| Registered files and ring fd | "only marginal gains" on the network send path | Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| io_uring vs epoll, bulk transfer | Without zero-copy, epoll is "only marginally slower" when both move 1 MiB chunks | Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| Network stack tuning | 100 GiB bidirectional transfer: 6.3 s default vs 4.6 s with tuned qdisc and socket buffers (over 25%) | two machines, eight workers each; Dec 2025; Jasny et al. — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2) |
| MSG_RING data messages | ~700K/s to over 4M/s (about 5x) | two threads messaging each other; 6.11; Jens Axboe — [commit 0617bb500bfa](https://github.com/torvalds/linux/commit/0617bb500bfa) |
| Min-wait | No throughput number; motivation: a 50 usec wait timeout means "20K context switches per second even if nothing is happening" | 6.12; Jens Axboe — [commit 1100c4a2656d](https://github.com/torvalds/linux/commit/1100c4a2656d) |
| Syscall batching | Echo server, 1,000 requests: 4,001 io_uring_enter calls unbatched vs 79 when draining the CQ before submitting | strace counts, no throughput; Apr 2023; Donald Hunter (Red Hat) — [Red Hat Developer](https://developers.redhat.com/articles/2023/04/12/why-you-should-use-iouring-network-io) |

- The DBMS study's summary guideline: mechanisms such as zero-copy and multishot receive "are effective only above device-specific payload thresholds" — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2).
- Red Hat's 2023 assessment: network gains over epoll are expected to be "modest" because non-blocking APIs already exist; the main gain is fewer syscalls for many small operations — [Red Hat Developer](https://developers.redhat.com/articles/2023/04/12/why-you-should-use-iouring-network-io).

### Inferences
- For a proxy the zero-copy send break-even sits somewhere between about 1 KiB (measured with registered buffers on 400G hardware) and about 3000 bytes (Axboe's local test). Proxy payloads are frequently below that (HTTP heads, small bodies, QUIC packets of ~1.2–1.5 KB), so SEND_ZC should be size-gated and probably limited to large-body relay; it also costs a second CQE per send, which must be included in the CQ bound.
- The bundle result is a small-packet result (32 to 80 bytes). The mechanism (one trip through the network stack for many buffers) matters when many small buffers are pending; with 16–64 KB receive buffers the expected gain is small. The DBMS study's "single-shot beats multishot at 13 KiB and above" points the same way: per-operation overhead only dominates for small transfers.
- The only DEFER_TASKRUN number is explicitly contrived, and the main documented benefit is control over batching. The team already uses it; nothing found suggests changing that.
- The "provided buffer rings perform worse than user-supplied buffers" finding is a per-operation CPU result on a throughput benchmark. It does not measure the thing provided buffers are for (memory when most connections are idle), so it does not contradict Axboe's rationale; it does suggest keeping a fixed per-connection buffer on hot bulk-transfer paths if memory allows.

### Gaps
- No published measurement was found of memory use for provided buffers versus fixed per-connection buffers at high idle-connection counts. Axboe's statement that per-request buffers lead "to excessive memory consumption" is qualitative.
- No isolated measurement of direct descriptors on a networking workload was found (only the NOP registered-ring-fd numbers and the "marginal" verdict).
- No hardware or absolute throughput is given for the DEFER_TASKRUN and multishot recv patches. Meta, Cloudflare, ByteDance, ScyllaDB, TigerBeetle and Alibaba engineering write-ups with network-path numbers for these specific features were not located in this session.
- Incremental buffer consumption (6.12) and min-wait have no published numbers.
- The DBMS paper's CPU model for network tests is not stated; its results are for a 400G bulk-shuffle workload, not a many-connection proxy.

## 4. Semantics a library author must get right

### Takeaway
The documented contract is small: every SQE yields a final CQE, multishot liveness is signalled only by IORING_CQE_F_MORE, cancellation returns 0 / -ENOENT / -EALREADY and the target still posts its own final CQE, and ordering of bytes on a socket is the application's job unless sends go through a provided-buffer group. Several things people rely on are implementation behaviour only: the target's cancelled CQE is produced by task work (so under DEFER_TASKRUN it is not posted "by the time submission returns"), multishot terminates instead of overflowing the CQ, IORING_OP_SHUTDOWN always goes through an io-wq worker, and kernels 6.14 to 7.2 charged ring and buffer-ring memory to RLIMIT_MEMLOCK.

### Cited Findings

ASYNC_CANCEL
- Documented result codes: 0 on success (or the count of cancelled requests with _ALL/_ANY); -ENOENT if the request "could not be located", including because "it completed before the cancelation request was issued"; -EALREADY if execution "has progressed far enough that cancelation is no longer possible" — [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3).
- Documented: "the kernel side of the cancelation is always run synchronously. It is guaranteed that a CQE is always generated by the time the cancel request has been submitted. If the cancelation is successful, the completion for the request targeted for cancelation will have been posted by the time submission returns. For -EALREADY it may take a bit of time" — [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3).
- Documented for multishot: the cancel "generates its own CQE, and the multishot operation generates a final CQE (typically with -ECANCELED) without IORING_CQE_F_MORE set" — [io_uring_multishot(7)](https://github.com/axboe/liburing/blob/master/man/io_uring_multishot.7).
- Observed: `io_async_cancel()` runs inline and returns its result immediately; it tries io-wq work, then poll-armed requests, waitid, futex, then timeouts — [io_uring/cancel.c](https://github.com/torvalds/linux/blob/master/io_uring/cancel.c).
- Observed: for a poll-armed request (a pending recv, accept, or send waiting for readiness) cancel only marks it and queues task work: `io_poll_cancel_req()` is `io_poll_mark_cancelled(req); /* kick tw, which should complete the request */ io_poll_execute(req, 0, 0);` — [io_uring/poll.c](https://github.com/torvalds/linux/blob/master/io_uring/poll.c).
- Observed: cancelling a timeout also completes it through task work (`io_req_task_queue_fail(req, -ECANCELED)`) — [io_uring/timeout.c](https://github.com/torvalds/linux/blob/master/io_uring/timeout.c).
- Observed: with DEFER_TASKRUN, task work runs only in `io_uring_enter` with GETEVENTS (`if (ctx->flags & IORING_SETUP_DEFER_TASKRUN) (void)io_run_local_work_locked(ctx, min_complete);` and in the wait loop) — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c); [io_uring/wait.c](https://github.com/torvalds/linux/blob/master/io_uring/wait.c).
- Observed: -EALREADY comes from the io-wq path (request running on a worker); the code still falls through to try the other kinds: "Fall-through even for -EALREADY, as we may have poll armed that need unarming" — [io_uring/cancel.c](https://github.com/torvalds/linux/blob/master/io_uring/cancel.c).
- Cancel flags: _ALL, _FD, _ANY (5.19), _FD_FIXED (6.0), _USERDATA and _OP (6.6; opcode goes in sqe->len) — [io_uring_prep_cancel(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cancel.3).
- 7.4 fixes "lost wakeups and lost cancels as io-wq arms poll/timeouts" among a "big robustness pass over cancelation, io-wq, timeouts, and poll" — [7.4 pull](https://github.com/torvalds/linux/commit/fa899d500a0e).

CQE ordering
- Observed: per-request ordering is deliberately preserved. Before a multishot posts an auxiliary CQE the kernel flushes deferred completions: "If not, CQEs could get reordered" — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Observed: once anything is on the overflow list, new CQEs are forced onto it too: "Posting into the CQ when there are pending overflowed CQEs may break ordering guarantees, which will affect links, F_MORE users and more. Force overflow the completion" — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- 7.2 changed both task_work lists from LIFO llists (reversed on each run) to a lockless FIFO queue — [7.2 pull](https://github.com/torvalds/linux/commit/9b40ba14edcd).

Send ordering and short sends
- Documented: with provided buffers "the application can prevent any kind of reordering of the outgoing data which can otherwise occur if the application has more than one send request inflight for a single socket ... previously the app needed to manually serialize sends" — [io_uring_prep_send(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_send.3).
- Documented: using IOSQE_IO_LINK with sends "requires the setting of MSG_WAITALL ... as a short send isn't a considered an error condition without that being set" — [io_uring_prep_send(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_send.3).
- Documented: a send bundle currently requires len 0 ("otherwise the request will be errored with -EINVAL"); one CQE reports total bytes and the starting buffer ID, consumed buffers are contiguous from there; the application should keep its own cached ring head — [io_uring_prep_send(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_send.3).
- Observed: MSG_WAITALL retry applies only to stream and seqpacket sockets (`io_net_retry()`); on a short send the kernel advances buf/len, accumulates `done_io` and retries; a bundle send forces MSG_WAITALL; without it a short send completes with the partial count — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: the send path ORs MSG_NOSIGNAL into the flags (`sr->msg_flags = READ_ONCE(sqe->msg_flags) | MSG_NOSIGNAL;`) in 7.4-rc4 — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: bundles are rejected for SENDMSG and RECVMSG (-EINVAL), and a bundle send stops starting new bundles when the buffer list is empty or the operation had to go through poll — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- A 2022 list thread reports short sends on real links and stream corruption when another send was queued behind a short one — [lore: "Short sends returned in IORING"](https://lore.kernel.org/all/9c966ff9-ceb2-4fcd-ce0d-1639f2965b38@kernel.dk/T/) (seen through a search extract only).

Multishot termination and ENOBUFS
- Documented: "The application should check the flags of each CQE, regardless of its result. If a posted CQE does not have the IORING_CQE_F_MORE flag set, then the multishot receive is done and the application must issue a new request" — [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3).
- Documented: multishot receive "terminates when an error occurs, the connection closes, or the buffer ring is exhausted"; "If the buffer ring becomes empty, the multishot operation terminates with -ENOBUFS" — [io_uring_multishot(7)](https://github.com/axboe/liburing/blob/master/man/io_uring_multishot.7).
- Documented: multishot recv requires IOSQE_BUFFER_SELECT and rejects MSG_WAITALL; length 0 means no per-trigger limit, a positive length caps each trigger "to ensure fairness" — [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3).
- Observed: an auxiliary multishot CQE is posted with `io_req_post_cqe()`, which never uses the overflow list; if it cannot be posted the request finishes with a normal final CQE (no F_MORE) that carries the data — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c). A commit titled "io_uring: never overflow io_aux_cqe" is in the 6.6 pull shortlog — [6.6 pull](https://github.com/torvalds/linux/commit/c1b7fcf3f6d9).
- Observed: a multishot recv loops at most `MULTISHOT_MAX_RETRY 32` times on a non-empty socket before forcing a requeue through task work — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: recv bundles are opportunistic; a bundle is extended only when the stack reports more data and the previous transfer filled its buffers, and the man page notes "the initial receive may contain less buffers than what is available" — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [io_uring_prep_recv(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recv.3).
- Observed: multishot accept with a fixed slot must use IORING_FILE_INDEX_ALLOC (else -EINVAL) — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c). The allocated slot returns -ENFILE when the table is full — [uapi io_uring.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/io_uring.h).
- A January 2025 fix (Cc stable) for multishot with selected buffers was reported by security researchers at STAR Labs — [commit d63b0e8a628e](https://github.com/torvalds/linux/commit/d63b0e8a628e).

CQ overflow
- Documented: with IORING_FEAT_NODROP (5.5) "the kernel stores the event internally until such a time that the CQ ring has room"; a real drop "can only occur if the kernel runs out of memory" and shows as an increase of the cqring overflow counter; since 5.19 `io_uring_enter` then returns -EBADR — [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2).
- Documented: -EBUSY "will be returned if there were overflow entries, IORING_ENTER_GETEVENTS flag is set and not all of the overflow entries were able to be flushed"; without NODROP, -EBUSY means the application is overcommitting — [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Observed in 7.4-rc4: overflowed CQEs are kmalloc'd list entries; `IORING_SQ_CQ_OVERFLOW` is set in the SQ flags; if allocation fails the `cq_overflow` counter is incremented and the dropped bit set; in the wait loop, if the overflow list cannot be flushed because the CQ is full, the wait returns 0 immediately ("It takes the application to change that, so return to it") — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c); [io_uring/wait.c](https://github.com/torvalds/linux/blob/master/io_uring/wait.c).
- Observed: I found no -EBUSY return in `io_uring/io_uring.c` or `io_uring/wait.c` at 7.4-rc4 — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- 6.16 improved overflow handling, "getting rid of GFP_ATOMIC for allocating overflow entries where possible" — [6.16 pull](https://github.com/torvalds/linux/commit/49fffac983ac).
- Observed under DEFER_TASKRUN: completions are produced only when the task runs local work, in bounded batches (`max(IO_LOCAL_TW_DEFAULT_MAX, min_events)`) — [io_uring/wait.c](https://github.com/torvalds/linux/blob/master/io_uring/wait.c); documented: "it is the application's responsibility to periodically trigger work ... or else completions may not be delivered" — [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2).

What io_uring_enter returns on submit
- Documented: -EAGAIN means "The kernel was unable to allocate memory for the request, or otherwise ran out of resources to handle it. The application should wait for some completions and try again" — [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Observed: `io_submit_sqes()` returns the number of SQEs consumed; it returns -EAGAIN only when it "submitted nothing and can't allocate a req", in which case no SQE was consumed; a failing SQE is consumed and stops the batch unless IORING_SETUP_SUBMIT_ALL is set; the SQ head is committed for what was consumed; if fewer than `to_submit` were consumed the syscall returns without waiting — [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Documented: with SINGLE_ISSUER the kernel fails calls from another task with -EEXIST — [setup(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_setup.2).

Blocking versus non-blocking sockets, and io-wq
- Observed: every network op is first attempted non-blocking regardless of the socket's O_NONBLOCK flag (`if (issue_flags & IO_URING_F_NONBLOCK) flags |= MSG_DONTWAIT;`); on -EAGAIN the request arms internal poll; it is handed to io-wq only when poll cannot be armed (`IO_APOLL_ABORTED`) — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Observed: an explicit MSG_DONTWAIT in the SQE's msg_flags sets REQ_F_NOWAIT, which makes -EAGAIN the final CQE result — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Observed O_NONBLOCK special cases: connect on an O_NONBLOCK socket can complete with -EAGAIN "like connect(2) does"; multishot recvmsg adds MSG_DONTWAIT when the socket is O_NONBLOCK; a multishot request that reaches io-wq on a file that is neither O_NONBLOCK nor FMODE_NOWAIT is demoted to single-shot — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Observed: IORING_OP_SHUTDOWN sets `REQ_F_FORCE_ASYNC` at prep, so it is always executed by an io-wq worker; IORING_OP_BIND forces async only when the bind would create a filesystem object (AF_UNIX path) — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: IORING_OP_CLOSE runs inline unless the file has a flush method ("be safe and punt to async") — [io_uring/openclose.c](https://github.com/torvalds/linux/blob/master/io_uring/openclose.c).
- Documented: provided buffer rings (and incremental mode) "should not be used with IOSQE_ASYNC" — [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12).
- Independent guidance: "frequent fallback or a large number of active io_worker threads typically indicates suboptimal I/O patterns" — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2).

Limits and accounting
- 32768 SQ / 65536 CQ entries remain the cap (CLAMP clamps instead of failing) — [io_uring/io_uring.h](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.h); [io_uring/io_uring.c](https://github.com/torvalds/linux/blob/master/io_uring/io_uring.c).
- Fixed-file table size is checked against RLIMIT_NOFILE at registration (`if (nr_args > rlimit(RLIMIT_NOFILE)) return -EMFILE;`), sparse or not; documented as "a per user limit" unless CAP_SYS_RESOURCE; liburing's `io_uring_register_files()` "will set RLIMIT_NOFILE if necessary" — [io_uring/rsrc.c](https://github.com/torvalds/linux/blob/master/io_uring/rsrc.c); [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [liburing CHANGELOG](https://github.com/axboe/liburing/blob/master/CHANGELOG).
- Registered buffers are "locked in memory and charged against the user's RLIMIT_MEMLOCK" (not enforced with CAP_IPC_LOCK); the 1 GiB per-buffer limit was raised in 7.2 — [register(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_register.2); [7.2 pull](https://github.com/torvalds/linux/commit/9b40ba14edcd).
- SQ/CQ rings and provided buffer rings are not supposed to be charged to RLIMIT_MEMLOCK, but "The region API conversion started charging them"; fixed in 7.3 (October 2026) with Cc: stable; the buffer-ring fix names commit ef62de3c4ad5 (authored 2024-11-29, i.e. the 6.14 cycle) as the culprit — [7.3 fixes pull, merge b7c0316c1a06](https://github.com/torvalds/linux/commit/b7c0316c1a06); [commit cde56daf4b93](https://github.com/torvalds/linux/commit/cde56daf4b93); [commit ef62de3c4ad5](https://github.com/torvalds/linux/commit/ef62de3c4ad5).
- 6.10 moved ring and buffer-ring mappings to vm_insert_page so they no longer need physically contiguous memory, which had made big rings fail to allocate "when services are restarted, as memory can be very fragmented" — [6.10 pull](https://github.com/torvalds/linux/commit/9961a7859446).
- An unprivileged-reachable hang with DEFER_TASKRUN and R_DISABLED rings was fixed in 7.3 — [7.3 fixes pull](https://github.com/torvalds/linux/commit/b7c0316c1a06).

### Inferences
- Under DEFER_TASKRUN the man-page sentence "the completion for the request targeted for cancelation will have been posted by the time submission returns" does not hold for the common case of a poll-armed socket request: the cancel SQE's own CQE is posted at submit time and the target's -ECANCELED CQE appears only after local task work runs, so it arrives later in the same or the next wait. A library must drive lifetime from "final CQE of the target (no F_MORE)", never from the cancel CQE, and must tolerate the target completing with data, 0, or an error instead of -ECANCELED when it raced.
- "CQ overflow is impossible given a closed-form bound on in-flight ops" remains achievable with multishot, because in the current implementation (and by commit title since 6.6) auxiliary multishot CQEs never use the overflow list; a full CQ simply ends the multishot with one final CQE. The bound must count one final CQE per SQE including cancels and timeouts, two CQEs per SEND_ZC, and any MSG_RING posts. This relies on observed behaviour, not on a documented guarantee, and on kernels before 6.6 it should be re-verified.
- The safe baseline send discipline is one in-flight send per socket with MSG_WAITALL (so the kernel finishes a short send before completing), queueing the rest in userspace; the 6.10+ alternative is a per-socket send buffer ring. Two plain sends in flight on one TCP socket can interleave if the first hits -EAGAIN or completes short.
- Blocking sockets are the right default for an io_uring-only loop: O_NONBLOCK changes nothing on the fast path and only introduces the special cases listed above.
- Using IORING_OP_SHUTDOWN on every connection close costs an io-wq hop and keeps worker threads alive. A design that wants zero io-wq involvement should cancel-by-fd then close, and use shutdown only when a half-close is semantically required (or call shutdown(2) directly for non-direct descriptors).
- A deployment under a small RLIMIT_MEMLOCK (containers often default to 64 KiB or 8 MiB) can fail ring or buffer-ring creation with -ENOMEM on kernels 6.14 through 7.2 and on stable trees that have not yet picked up the October 2026 fix. The library should surface this distinctly, since a 65536-entry CQ plus buffer rings is megabytes.

### Gaps
- No documented guarantee was found for CQE ordering across different requests; only the per-request code comments above.
- I did not audit the cancel path of each kernel from 5.19 to 7.3; the "task work completes the target" observation is from 7.4-rc4. Older kernels may complete some cancels inline.
- The MSG_NOSIGNAL forcing was not dated; do not rely on it on old kernels.
- AF_UNIX-specific behaviours (SCM_RIGHTS over io_uring, bundles on unix stream sockets) were not investigated.
- For the access-log case (appending to a regular file), I did not establish in which kernels buffered appends complete inline versus through io-wq. The 7.0 notes mention a change that addressed "a lot of context switches from applications using io_uring to submit file writes" — [kernelnewbies Linux 7.0](https://kernelnewbies.org/Linux_7.0) — but I did not read the underlying commit.

## 5. Timers: one kernel timeout per connection versus one wait timeout and userspace timers

### Takeaway
The kernel side offers no cheap bulk timer facility: each IORING_OP_TIMEOUT is its own hrtimer plus an entry on a per-ring linked list that is searched linearly on update, removal, and cancel. Kernel developers steer applications toward a single wait timeout on the CQ (EXT_ARG, then absolute timers and min-wait in 6.12, registered wait regions in 6.13) and say per-request kernel timeouts carry a cost.

### Cited Findings
- Begunkov's networking slides: wait on the CQ with a timeout (`io_uring_wait_cqe_timeout()`); IORING_OP_LINK_TIMEOUT gives per-request timeouts "but has a cost"; the alternative is IORING_OP_TIMEOUT plus IORING_OP_ASYNC_CANCEL driven from userspace — [Speaker Deck (Kernel Recipes 2023)](https://speakerdeck.com/player/6efbb6b535dc462bbf0944945b909811).
- Observed: each IORING_OP_TIMEOUT is added to `ctx->timeout_list` and arms its own hrtimer (`hrtimer_setup(...); hrtimer_start(...)`) — [io_uring/timeout.c](https://github.com/torvalds/linux/blob/master/io_uring/timeout.c).
- Observed: lookup for TIMEOUT_REMOVE, TIMEOUT_UPDATE and ASYNC_CANCEL is a linear walk (`io_timeout_find()` uses `list_for_each_entry(timeout, &ctx->timeout_list, list)`) under `timeout_lock`, a raw spinlock taken with interrupts disabled — [io_uring/timeout.c](https://github.com/torvalds/linux/blob/master/io_uring/timeout.c).
- Observed: ASYNC_CANCEL by user_data falls through to `io_timeout_cancel()` whenever the target is not found among io-wq, poll, waitid, or futex requests (skipped only for cancel-by-fd) — [io_uring/cancel.c](https://github.com/torvalds/linux/blob/master/io_uring/cancel.c).
- Observed: expiry runs in hrtimer context, then queues task work to post the -ETIME CQE; a multishot timeout re-arms after posting a CQE with F_MORE — [io_uring/timeout.c](https://github.com/torvalds/linux/blob/master/io_uring/timeout.c).
- Documented results: a timeout completes with -ETIME on expiry, 0 if satisfied by a completion count, -ECANCELED if removed; LINK_TIMEOUT completes with -ETIME if it fired and tried to cancel the linked request, -ECANCELED if the linked request finished first — [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Multishot timeouts (6.4) cannot be combined with IORING_TIMEOUT_ABS; 7.1 lets the timeout value be placed in the SQE (IORING_TIMEOUT_IMMEDIATE_ARG) — [io_uring_prep_timeout(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_timeout.3); [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Wait-side timeout without any SQE: IORING_ENTER_EXT_ARG since 5.11 — [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Absolute wait timeouts (6.12) exist "mostly from an efficiency point of view as they would otherwise need to do extra time retrieving calls in the application ... retrieving the current time is not necessarily a super cheap (or free) operation"; clock is CLOCK_MONOTONIC or CLOCK_BOOTTIME via IORING_REGISTER_CLOCK — [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12).
- Min-wait (6.12) lets a short batching timeout coexist with a long overall timeout without extra context switches; on overall expiry with no events the wait returns -ETIME — [What's new in 6.11 and 6.12](https://github.com/axboe/liburing/wiki/What's-new-with-io_uring-in-6.11-and-6.12).
- Registered wait regions (6.13) avoid "needing to copy the same wait data tons of times for each wait operation" — [6.13 pull](https://github.com/torvalds/linux/commit/8350142a4b4c).
- 7.1 migrated internal timeout storage to ktime_t to "avoid copying of timespec data"; 7.4 carries "Timeout fixes for sequence handling and multishot updates" — [7.1 pull](https://github.com/torvalds/linux/commit/23acda7c221a); [7.4 pull](https://github.com/torvalds/linux/commit/fa899d500a0e).
- proxy.c uses no per-connection kernel timeouts; it passes a timespec to `io_uring_submit_and_wait_timeout()` — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).

### Inferences
- One IORING_OP_TIMEOUT per connection costs, per connection: one SQE and CQE at arm time, an hrtimer, a second SQE/CQE pair to cancel or update it when the deadline moves, and an O(number of armed timeouts) list walk with interrupts off for that cancel or update. With N connections each refreshing a deadline, that is O(N) per refresh and O(N squared) overall, plus two extra CQEs per connection that inflate the CQ bound. Cancels by user_data of non-timeout requests that miss also walk the whole timeout list.
- The design the kernel features point to is: a userspace timer structure (wheel or heap) on the loop thread, and each loop iteration passes the nearest deadline to the single `io_uring_enter` as the wait timeout (relative with EXT_ARG on 5.11+, absolute with ABS_TIMER on 6.12+ to skip a clock read, from a registered wait region on 6.13+). No timer SQEs, no timer CQEs, no cancels.
- A single multishot IORING_OP_TIMEOUT as a coarse tick is a possible middle ground, but it adds nothing over the wait timeout for a loop that already waits in `io_uring_enter`.

### Gaps
- I found no kernel-developer benchmark comparing per-connection IORING_OP_TIMEOUT with a wait timeout, and no explicit Axboe statement on the question; the recommendation rests on Begunkov's slide wording, the direction of the 6.12/6.13 features, and the implementation.
- hrtimer base costs (rb-tree insert/erase) were not measured or sourced here.

## 6. UDP and QUIC

### Takeaway
The io_uring building blocks for QUIC are multishot recvmsg with provided buffers (6.0), sendmsg with control messages for UDP GSO, and optionally SENDMSG_ZC (6.1); bundles and zero-copy receive do not apply to UDP datagram I/O. I found no published measurement of a QUIC stack on io_uring; the available evidence says the dominant win for QUIC packet I/O is GSO/GRO, which is independent of the I/O API.

### Cited Findings
- Multishot recvmsg (6.0) requires IOSQE_BUFFER_SELECT and no MSG_WAITALL; each provided buffer starts with a `struct io_uring_recvmsg_out` header followed by name, control and payload, laid out according to the msghdr given at submit — [io_uring_prep_recvmsg(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_recvmsg.3).
- `struct io_uring_recvmsg_out { __u32 namelen; __u32 controllen; __u32 payloadlen; __u32 flags; }` — [uapi io_uring.h](https://github.com/torvalds/linux/blob/master/include/uapi/linux/io_uring.h).
- proxy.c notes the per-buffer overhead: "multishot recvmsg puts a header in front of the data", so buffers must be sized for header plus name plus control plus payload — [proxy.c](https://github.com/axboe/liburing/blob/master/examples/proxy.c).
- Observed: control data is supported on both directions. The multishot recvmsg path points `msg_control_user` into the provided buffer; the sendmsg path saves and restores the user's `msg_control` ("save msg_control as sys_sendmsg() overwrites it"), and the zero-copy sendmsg path does the same — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: bundles are rejected with -EINVAL for IORING_OP_SENDMSG and IORING_OP_RECVMSG; MSG_WAITALL retry is limited to SOCK_STREAM and SOCK_SEQPACKET — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c).
- Observed: SEND_ZC/SENDMSG_ZC return -EOPNOTSUPP when the socket lacks SOCK_SUPPORT_ZC; documented: users should then "use copying sends instead" — [io_uring/net.c](https://github.com/torvalds/linux/blob/master/io_uring/net.c); [enter(2)](https://github.com/axboe/liburing/blob/master/man/io_uring_enter.2).
- Observed: SOCKET_URING_OP_SETSOCKOPT passes the caller's level through to `do_sock_setsockopt()`, while GETSOCKOPT is limited to SOL_SOCKET — [io_uring/cmd_net.c](https://github.com/torvalds/linux/blob/master/io_uring/cmd_net.c); [io_uring_prep_cmd_sock(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cmd_sock.3).
- TX timestamps (6.17) can be read as multishot CQEs (needs CQE32 or CQE_MIXED) instead of the error queue — [io_uring_prep_cmd_sock(3)](https://github.com/axboe/liburing/blob/master/man/io_uring_prep_cmd_sock.3).
- zcrx is described for TCP sockets and relies on TCP header/data split — [Netdev 0x1A paper](https://netdevconf.info/0x1A/docs/netdev-0x1a-paper41-talk-paper.pdf); [kernel doc](https://docs.kernel.org/networking/iou-zcrx.html).
- GSO/GRO effect on QUIC (not io_uring): MsQuic gains 1.7x from GSO+GRO and reaches 8.3 Gbit/s, comparable to its DPDK port (8.0 Gbit/s); picoquic gains 33% goodput from GSO; quiche keeps similar goodput with lower server CPU; LSQUIC without GSO/GRO needs DPDK to reach 10.8 Gbit/s. Setup: Debian 12, Linux 6.1, Xeon Gold 6421N, Intel E810 100G; NOMS 2026 — [Späth et al., "Kernel Bypass Surgery"](https://www.net.in.tum.de/fileadmin/bibtex/publications/papers/spaethj-noms2026.pdf).
- Same paper's conclusion: "GSO and GRO can offer similar performance, while being less intrusive and easier to integrate" than kernel bypass; both make traffic burstier — [Späth et al.](https://www.net.in.tum.de/fileadmin/bibtex/publications/papers/spaethj-noms2026.pdf).
- UDP latency with io_uring: in an 8-byte UDP ping-pong, DEFER_TASKRUN plus NAPI busy poll gave the best latency, and a NIC queue on a remote chiplet cost +14% without NAPI — [arXiv 2512.04859](https://arxiv.org/html/2512.04859v2).
- NAPI busy poll round-trip numbers (57 us to 40 us) were measured with a request/response client and server — [commit 8d0c12a80cde](https://github.com/torvalds/linux/commit/8d0c12a80cde). A November 2026 fix notes that with a single registered NAPI the busy poll ended early on need_resched() — [commit 39c7210e9702](https://github.com/torvalds/linux/commit/39c7210e9702).
- A forum-level claim, unmeasured: io_uring cannot batch several datagrams in one operation the way sendmmsg does; "GSO/GRO is the way to go" — [Hacker News comment](https://news.ycombinator.com/item?id=45388971).

### Inferences
- A QUIC datapath on io_uring follows directly from the code: one multishot recvmsg per UDP socket with a buffer group sized for 64 KB GRO super-datagrams plus header, name and a UDP_GRO cmsg; sends as IORING_OP_SENDMSG with a UDP_SEGMENT cmsg per super-datagram (or the socket-level option set once), many such SQEs batched into one `io_uring_enter`. That gives sendmmsg-style syscall batching on top of GSO. This is inferred from kernel code paths; I found no kernel-developer write-up of exactly this recipe.
- Datagram sends are atomic, so the stream-ordering discipline of section 4 does not apply to UDP; multiple sendmsg SQEs for one UDP socket may be in flight, with on-wire order following issue order only when they complete inline.
- SENDMSG_ZC is unlikely to pay for individual ~1.2 KB QUIC packets given the 1–3 KB break-even in section 3; it could pay for 64 KB GSO super-datagrams, but nobody has published that measurement.
- zcrx offers nothing for QUIC as of these sources.

### Gaps
- No measured results for QUIC or bulk UDP over io_uring (multishot recvmsg, GSO via io_uring, sendmsg_zc with UDP_SEGMENT) were found from msquic, quiche, quinn, s2n-quic or academic work.
- Truncation semantics when a GRO super-datagram exceeds the provided buffer in multishot recvmsg were not verified in this session.
- No QUIC-specific guidance from io_uring maintainers was found.
- Whether UDP_SEGMENT combined with MSG_ZEROCOPY is supported on all NIC paths was not checked.

## 7. Deployment reality: where io_uring cannot be used, and what kernels are actually out there

### Takeaway
io_uring is unavailable by default in most container deployments (Docker 25+, containerd 2.0+ and therefore Kubernetes RuntimeDefault and GKE Autopilot, gVisor) and on RHEL 9 and 10 hosts, so an io_uring-first proxy needs either an operator opt-in story (custom seccomp profile, sysctl) or a fallback backend. Where it is allowed, the kernels in the field as of late 2026 are 5.14 (RHEL 9, heavily backported), 6.1 (Debian 12, older Amazon Linux 2023), 6.8 (Ubuntu 24.04), 6.12 (RHEL 10, Debian 13, Amazon Linux 2023 current) and 7.0 (Ubuntu 26.04).

### Cited Findings

Kernel switch
- `kernel.io_uring_disabled`: 0 = all processes may create rings (default); 1 = `io_uring_setup()` fails with -EPERM for unprivileged processes not in `io_uring_group`; 2 = fails with -EPERM for everyone; existing rings keep working. With 1 and `io_uring_group = -1` (default) only CAP_SYS_ADMIN may create rings — [kernel sysctl documentation](https://github.com/torvalds/linux/blob/master/Documentation/admin-guide/sysctl/kernel.rst).
- The sysctl was written by a Google engineer and extended by Red Hat (io_uring_group), commit dated 2023-08-21 — [commit 76d3ccecfa18](https://github.com/torvalds/linux/commit/76d3ccecfa186af3120e206d62f03db1a94a535f).

Google's stance
- "60% of the submissions exploited the io_uring component of the Linux kernel (we paid out around 1 million USD for io_uring alone)"; "io_uring vulnerabilities were used in all the submissions which bypassed our mitigations" — [Google Security Blog, 14 Jun 2023](https://security.googleblog.com/2023/06/learnings-from-kctf-vrps-42-linux.html).
- "ChromeOS: We disabled io_uring"; "Android: Our seccomp-bpf filter ensures that io_uring is unreachable to apps"; "GKE AutoPilot: We are investigating disabling io_uring by default"; "It is disabled on production Google servers"; "we currently consider it safe only for use by trusted components" — [Google Security Blog](https://security.googleblog.com/2023/06/learnings-from-kctf-vrps-42-linux.html).

Container runtimes
- Docker's default seccomp profile blocks `io_uring_enter`, `io_uring_register`, `io_uring_setup`: "Blocked due to security vulnerabilities that can be exploited to break out of containers" — [Docker docs, seccomp](https://docs.docker.com/engine/security/seccomp/).
- The change is moby PR #46762, merged 2 Nov 2023, milestone 25.0.0, synced from containerd's profile — [moby/moby#46762](https://github.com/moby/moby/pull/46762).
- containerd v2.0.0 lists "Update RuntimeDefault seccomp profile to disallow io_uring related syscalls (#9320)" under highlights and breaking changes — [containerd v2.0.0 release notes](https://github.com/containerd/containerd/releases/tag/v2.0.0).
- GKE Autopilot "applies the containerd default seccomp profile to all workloads automatically"; GKE Standard does not — [GKE docs, About seccomp](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/seccomp-in-gke).
- gVisor: "io_uring is disabled by default"; when enabled it is "limited to basic I/O operations" — [gVisor compatibility guide](https://gvisor.dev/docs/user_guide/compatibility/).
- A reported symptom on Docker 25: io_uring calls fail with "operation not permitted" under the default profile — [moby/moby#47532](https://github.com/moby/moby/issues/47532).

Distributions
- RHEL kernels: RHEL 8 is 4.18.0, RHEL 9 is 5.14.0 (9.9 released Nov 2026), RHEL 10 is 6.12.0 (10.0 in May 2025, 10.3 in Nov 2026) — [Wikipedia, Red Hat Enterprise Linux](https://en.wikipedia.org/wiki/Red_Hat_Enterprise_Linux).
- RHEL 10 / CentOS Stream 10 carry a RHEL-only patch titled "mark io_uring tech preview and disable by default" (Jeff Moyer, 13 Nov 2024, Jira RHEL-65347) — [CentOS Stream 10 kernel MR !34](https://gitlab.com/redhat/centos-stream/src/kernel/centos-stream-10/-/merge_requests/34).
- RHEL 9: the 9.4 release notes list `io_uring_disabled` with 2 as the default, per a search extract — [RHEL 9.4 release notes, kernel parameters](https://docs.redhat.com/en/documentation/red_hat_enterprise_linux/9/html/9.4_release_notes/kernel_parameters_changes).
- RHEL 9.3 with kernel 5.14 lacked multishot accept and multishot receive according to Red Hat's own 2023 article — [Red Hat Developer](https://developers.redhat.com/articles/2023/04/12/why-you-should-use-iouring-network-io).
- Debian 12 uses Linux 6.1; Debian 13 (released 9 Aug 2025) uses 6.12; Debian 14 is expected in 2027 — [Wikipedia, Debian version history](https://en.wikipedia.org/wiki/Debian_version_history).
- Ubuntu 26.04 LTS "updates the default Linux kernel from version 6.8 to 7.0" (6.8 being 24.04's kernel) — [Ubuntu 26.04 release notes](https://documentation.ubuntu.com/release-notes/26.04/summary-for-lts-users/).
- Amazon Linux 2023 added kernel 6.12 in April 2025 alongside the original 6.1, and its October 2026 release notes have a "Default Kernel 6.12 AMI" section — [AL2023 kernel update docs](https://docs.aws.amazon.com/linux/al2023/ug/kernel-update.html); [AL2023 2023.12.20261021 release notes](https://docs.aws.amazon.com/linux/al2023/release-notes/relnotes-2023.12.20261021.html).

Security trend and kernel response
- 7.0 added cBPF filters and task-inherited restrictions precisely because io_uring bypasses seccomp-style syscall filtering — [kernelnewbies Linux 7.0](https://kernelnewbies.org/Linux_7.0).
- Bugs reachable by unprivileged users are still being fixed in late 2026 ("Don't spin on local work an exiting task can't run, reachable by an unprivileged user") — [7.4 pull](https://github.com/torvalds/linux/commit/fa899d500a0e).
- A 2024 refcount leak in registered ring fds was reported by Google's Jann Horn, exploitable only on 32-bit — [commit 12d908116f7e](https://github.com/torvalds/linux/commit/12d908116f7e).

What io_uring-capable servers do as a fallback
- Envoy: io_uring is "experimental", needs kernel 5.11 or later, applies to "all TCP listeners and connections", is opt-in through a bootstrap extension, and "If the kernel does not support io_uring, Envoy will fall back to the traditional socket API" — [Envoy docs](https://www.envoyproxy.io/docs/envoy/latest/configuration/other_features/io_uring).
- libuv uses io_uring only for file operations and for batching epoll_ctl, and its changelog shows a long list of per-kernel and per-architecture disable rules ("don't use io_uring on pre-5.10.186 kernels", "disable io_uring on ppc64 and ppc64le", "disable SQPOLL io_uring by default") — [libuv ChangeLog](https://github.com/libuv/libuv/blob/v1.x/ChangeLog).
- PostgreSQL's test suite needed a patch to skip io_uring tests when the kernel disables it (RHEL 9) — [pgsql-hackers thread](https://www.postgresql.org/message-id/CAN55FZ1NSJS2sksY7SeqPVDiqP0Vw5D7o4edW_jLTx4AY3uCew%40mail.gmail.com).

### Inferences
- Failure modes a library must distinguish at startup: `io_uring_setup` returning -EPERM (seccomp profile or sysctl, the two are indistinguishable from the errno alone), -ENOSYS (very old kernel or gVisor-style sandbox), -ENOMEM (RLIMIT_MEMLOCK on old kernels and on 6.14–7.2, or memcg limits), and -EINVAL (unsupported setup flags). Only the last is a reason to retry with fewer flags.
- For a self-hosted proxy on bare metal or VMs running Debian, Ubuntu, or Amazon Linux, io_uring is available with default settings. For anything deployed as a container under Docker 25+, containerd 2.0+, Kubernetes with RuntimeDefault, or GKE Autopilot, it requires a custom seccomp profile; on RHEL 9/10 hosts it additionally requires `kernel.io_uring_disabled` to be lowered. The seccomp profile applies to the container regardless of host distro.
- Realistic feature availability by fleet: Debian 12 and older AL2023 (6.1) get the 6.1 baseline but not bundles, incremental buffers, min-wait or NAPI registration; Ubuntu 24.04 (6.8) adds getsockopt/setsockopt commands and FIXED_FD_INSTALL but still no bundles or NAPI (6.9); Debian 13, RHEL 10 and current AL2023 (6.12) get everything through min-wait and incremental buffers but not ring resize or registered wait regions (6.13); Ubuntu 26.04 (7.0) gets all of it including zcrx and filters. RHEL 9's 5.14 cannot be reasoned about by version number.
- Kernels 6.14–7.2 with the RLIMIT_MEMLOCK regression are not shipped as defaults by the LTS distros listed (they jump from 6.12 to 7.0), except Ubuntu 26.04's 7.0 and HWE/rolling kernels; whether 7.0-based distro kernels have picked up the October 2026 stable fix needs checking per distro.
- Since no widely deployed proxy is io_uring-only, and the two reference points found (Envoy, libuv) both keep epoll as the default path, a pure io_uring-first library is a deliberate bet: it should fail fast with an actionable message, and the project should decide explicitly whether an epoll backend is in scope.

### Gaps
- No per-year count of io_uring CVEs was found; the trend evidence is the 2023 Google statistic plus continuing fixes in 2025–2026. A commenter's claim that severity dropped in 2024 is anecdotal and was not used.
- I could not read Red Hat's official RHEL 10 release notes (HTTP 403); RHEL 10's "Technology Preview, disabled by default" status rests on the CentOS Stream merge request title and a Jira extract. RHEL 9's default value comes from a search extract of the 9.4 notes.
- Not verified: whether containerd 1.7.x received the seccomp change by backport; Google Container-Optimized OS kernel versions and io_uring policy; SLES kernel versions; Ubuntu 22.04's kernel (believed 5.15) and Ubuntu/Debian sysctl defaults (believed 0, the upstream default); managed platforms such as AWS Fargate, Lambda, Cloud Run, Fly.io.
- Whether GKE Autopilot's applied profile blocks io_uring is implied (it applies containerd's default) but the GKE page does not mention io_uring.
- libuv's current default (opt-in versus opt-out for its io_uring file-ops backend) and Node.js's setting were not confirmed.
- No survey of io_uring-first network servers and their fallback strategies was found beyond Envoy.
