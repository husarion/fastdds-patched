# fastdds-patched

Fast DDS as the ROS 2 apt repository ships it, rebuilt from the same source package with four shared-memory transport fixes that upstream does not have yet (the fourth only on Jazzy's Fast DDS 2.14.7, the only version that has that bug), on Jazzy a fifth change, an opt-in `FASTDDS_HOST_ID` environment variable that pins the host id shared-memory locators carry, three discovery fixes (6 to 8) on every distro, fixes for four crashes on Humble (9 and 12 to 14), one for a deadlock on Jazzy and Lyrical (10), one for a gap in upstream's own fix of the first crash on every distro (11), a reader fix (16) on every distro and one for a crash on Lyrical (18). Each package is a drop-in replacement for `ros-<distro>-fastrtps` (Humble, Jazzy) or `ros-<distro>-fastdds` (Lyrical) at the exact version our images install, with `+husarion<N>` appended to the version: `+husarion1` in v1 (fix 1), `+husarion4` in v2 (fixes 1 to 3; `+husarion2` and `+husarion3` were unreleased test builds), `+husarion5` in v3 (fixes 1 to 3, with Jazzy moved to Fast DDS 2.14.7, the version the ROS repository ships since its sync of 2026-09-11), `+husarion6` in v4 (fixes 1 to 3 everywhere, fix 4 on Jazzy), `+husarion7` in v5 (adds fix 5, the `FASTDDS_HOST_ID` override, on Jazzy), `+husarion8` in v6 (Humble follows the ROS repository's rebuild of 2.6.12 of 2026-10-31; the patches do not change), `+husarion10` in v7 (adds fixes 6, 7 and 8 on Jazzy: three discovery bugs, in no transport, that keep living processes apart after a participant lease ran out between them; `+husarion9` was an unreleased build of 6 and 7 whose fix 7 held up discovery in any world of more than a few participants, see fix 7), `+husarion11` in v8 (fixes 6, 7 and 8 on Humble's 2.6.12 and Lyrical's 3.6.2 too; Jazzy's patches do not change), `+husarion14` in v8.1 (adds fix 16, a reader that lost its sample pool, on every distro; `+husarion12` and `+husarion13` were unreleased test builds), `+husarion15` in v9 (adds fixes 9 and 12 to 14 on Humble, fix 10 on Jazzy and Lyrical, fix 11 on all three and fix 18 on Lyrical, on the same Fast DDS versions as v8.1). The numbers 15 and 17 belong to patches that are not released.

The first three bugs hit a host whose ROS processes share one shared-memory world and one of them dies uncleanly (SIGKILL, OOM, a crash). The fourth needs no death: it cuts large messages short whenever a profile allows shared-memory messages above 64 KiB. Fixes 6 to 8 need no death either: a process that was stopped or starved for longer than the 20 s participant lease is enough. Fixes 9 and 11 are for a process with several participants that closes one of them, fix 10 for a participant whose peer deletes a writer, fix 12 for a process that closes a reader while a remote writer goes away, fix 13 for DDS security, fix 14 for a subscription whose publishers come and go. Fix 16 is needed wherever a reader gets samples whose source timestamps are out of order, for example several publishers on `/tf`. Fix 18 is for a participant that closes while others ask it about its types. Fixes 1 to 5 are inside private headers, fixes 6 to 8 inside four `.cpp` files and one new private header, fix 10 inside one private header and its `.cpp`, fixes 12 to 14 inside five `.cpp` files. Fix 16 is inside two `.cpp` files, fix 18 inside one `.cpp` file and two private headers. Fix 9 changes installed headers of the RTPS layer: no exported symbol goes away, but reader classes grow (section 9). The wire format and the shared-memory layout do not change, so patched and unpatched processes can share a world (each fix protects the processes that carry it).

## 1. A regenerated listener keeps its old slot (the closed world, v1)

When a process on a host notices that another Fast DDS participant died, it regenerates the shared-memory discovery port. `SharedMemManager::Listener::regenerate_port()` builds a new listener, which registers on the new port and stores its new slot number, then move-assigns it into the old one. The move assignment does not copy `listener_index_`, so every surviving process keeps writing its liveness into its old slot on the new port.

A participant that joins later and lands on such a slot can then die without anyone noticing, because a survivor keeps the slot's counter moving. Its registration is never removed, the port's 512-cell ring fills within a minute or two of normal traffic, and every later announcement on the port is dropped. Processes that were already running keep talking. Anything that starts afterwards sees only its own topics.

It takes two unclean deaths (SIGKILL, OOM, crash) after the last full reset of the host's ROS processes: the first arms the world, the second closes it. Every Fast DDS release since 2.0.0 has it, including 2.6.x (Humble), 2.14.x (Jazzy), 3.0 to 3.6 (Lyrical) and master as of 2026-10-03.

The fix is one line, in `patches/<upstream version>/`:

```diff
             global_port_ = other.global_port_;
             other.global_port_.reset();
+            listener_index_ = other.listener_index_;
             shared_mem_manager_ = other.shared_mem_manager_;
```

## 2. Several processes reset a dead owner's port mutex at once (the split world, v2)

Every open, regeneration and removal of a shared-memory port runs under the port's named mutex, a POSIX semaphore. A semaphore is not released when its owner dies, and Fast DDS's recovery is a 2 s timeout after which the waiter removes the name, creates a fresh semaphore and locks it. When a participant dies holding it (a process killed while it opens a port) and the port then needs regenerating, every survivor waits on it at once, times out within the same second and resets it for itself; several processes then open, remove and create the same port, and the discovery port ends as several segments, each still marked ok. A process left on an unlinked segment never hears anyone who joins later, and nothing heals it until the processes restart.

`0002` takes the port mutex through new `*_robust_named_mutex()` functions: every holder first holds a kernel `flock` on `<domain>_port<N>_mutex_holder` in the lock directory. The kernel releases a dead holder's flock, so the one process that then times out on the dead semaphore is the only one resetting it. The file is never removed, and it is opened without `O_CREAT` when it exists: in a sticky world-writable directory the kernel refuses `O_CREAT` on another user's file (`fs.protected_regular`), and robot worlds mix users (a root driver, a uid-10001 bridge).

## 3. A sender spins forever recovering a dead listener's buffers (the wedged sender, v2)

When a send finds a port marked not ok, `SharedMemManager::Port::try_push()` regenerates it, and for a zombie port (its listener's process is dead) it first runs `recover_blocked_processing()`, which calls `SharedMemGlobal::Port::get_and_remove_blocked_processing()` until no listener slot is marked as processing a buffer. That function holds the port's `empty_cv_mutex` and calls `listener_processing_stop()`, which locks the same non-recursive mutex again. The inner lock times out after 1 s, its exception is swallowed, the slot stays marked, the function returns true and the loop calls it again, forever.

A participant killed between taking a message and finishing it leaves exactly such a slot. The next process whose send to that port sees the port marked not ok (a port watchdog marks it at any moment, so a send under way is enough) spins in that loop on the sending thread, holding the participant's send lock: nothing it publishes reaches anyone, its discovery thread blocks as soon as it needs that lock (a new participant appears), and it stays on the old discovery segment when the other processes regenerate it. The process looks alive and never recovers. Only the first process that tests the dead port for a zombie can take this path (the test removes the port's lock file), so it strikes one process at a time.

`0003` clears the flag under the lock `get_and_remove_blocked_processing()` already holds, and bounds the loop in `recover_blocked_processing()` to one pass over the listener table:

```diff
                         buffer_descriptor = node_->listeners_status[i].descriptor;
-                        listener_processing_stop(i);
+                        node_->listeners_status[i].is_processing = false;
                         return true;
```

Present in 2.6.12, 2.14.6, 2.14.7, 3.6.2 and master as of 2026-10-04.

## 4. Large messages lose their last 60 bytes (the cut sample, v4, Jazzy only)

Fast DDS 2.14.x stamps network statistics into a 60-byte submessage (id 0x80) that `RTPSMessageGroup` appends to every RTPS message shorter than 65 511 bytes (a guard backported from eProsima/Fast-DDS#5742: an unfragmented DATA above 64 KiB must stay the last submessage). The shared-memory transport strips that submessage again before it copies the message into the segment, and `get_statistics_message_pos()` decides that the message carries one from a single byte: `send_buffer[size - 60] == 0x80`. A message of 65 511 bytes or more never carries the submessage, so that byte is payload, and when it is 0x80 the transport sends the message 60 bytes short.

Only a profile whose `maxMessageSize` is above 65 535 produces such messages; the UGV OS robot profile has 524 288. An unfragmented sample between about 64 KiB and `maxMessageSize` arrives 60 bytes short about once in 256 random samples (a DATA that large carries length 0, so the reader accepts the short payload, and reliable QoS never repairs it). A fragmented sample exposes every DATA_FRAG message: best effort loses about 6 % of 1 MiB random samples, reliable repairs random data, and a payload whose byte stays 0x80 there (a constant fill, such as an image of one colour) never arrives at all. Fast DDS 2.14.6 and 2.14.7 have it, and so does the 2.14.x branch as of 2026-10-15. 2.6.12 (Humble) has no guard and always appends the submessage, and 3.6.2 (Lyrical) strips it by buffer identity, so neither is affected and `patches/2.6.12/` and `patches/3.6.2/` carry no 0004.

`0004` makes `get_statistics_message_pos()` walk the submessage chain from the RTPS header, the way the receiver reads it, and accept the position only when a submessage starts exactly at `size - 60` with the 0x80 id and the 56-byte statistics length. A length test alone cannot decide it (with the submessage a message is 80 to 65 570 bytes long, without it 65 511 or more), a flag from the group to the transport would change the public transport interface and the ABI, and 3.x's buffer identity needs a send API that 2.14 does not have. The same function serves the UDP and TCP statistics stamping, which would write 56 bytes into the payload of such a message on a TCP transport with a large `maxMessageSize` (read from the code, not reproduced); the fix covers that path too. Every message that carries the submessage is stripped exactly as before.

The bug is in the sender: a stock publisher cuts its own messages, whatever its subscribers run.

## 5. The host id follows the IPv4 addresses a process saw at start (the address split, v5, Jazzy only)

Fast DDS computes a 16-bit host id once per process (`Host::Host()` in `src/cpp/utils/Host.hpp`): an MD5 fold of the IPv4 addresses of the running interfaces, loopback excluded. Every shared-memory locator carries it (`SHMLocator::create_locator()`), and discovery drops a remote shared-memory locator whose id is not this process's (`ProxyDataFilters`, `SHMLocator::is_shm_and_from_this_host()`); it is also bytes 2 and 3 of every GUID prefix (`GuidUtils`, through `SystemInfo::host_id()`). On a robot whose Ethernet gets carrier or a DHCP address while the ROS containers start, processes started before and after the change compute different ids, and a shared-memory-only world splits into islands that never see each other: reproduced on the UGV OS bench (an address added to eth0 and one container restarted, it sees only itself; removed and restarted, it sees all 28 nodes; the same with eth0 down at start). No process dies, and nothing heals it until the processes restart in one address set.

`0005` reads `FASTDDS_HOST_ID` in `Host::Host()`: when it parses with `strtoul` (base 0: decimal, `0x` hex, `0` octal) as 0 to 0xFFFF, that is the host id; unset, empty or unparsable (a warning in the log), the id is the address hash exactly as before. It is opt in and has no default on purpose: a fixed id everywhere would let shared-memory-plus-UDP participants on two different hosts accept each other's shared-memory locators. A deployment sets one value per host in every process that shares its `/dev/shm`. `Host::instance()` is the only source of the id for shared-memory locators and GUID prefixes; the one other computation, `RTPSDomain::createParticipant()`'s hash of the addresses plus `metatraffic_external_unicast_locators`, only renames the GUID prefix of a participant configured with external locators and stays as upstream has it. Humble and Lyrical have the same code but are not rebuilt with it yet: only Jazzy runs on the robots that need it.

## 6. A reader acknowledges the history of a writer it lost by lease (the blind node list, v7 on Jazzy, v8 on Humble and Lyrical)

A reader keeps, per remote writer, the highest sequence number it has notified. `matched_writer_remove()` erases that record when the writer leaves, but keeps it when the writer's participant was dropped because its lease ran out (`RTPSReader::may_remove_history_record()` returned `!removed_by_lease`). When the same writer is matched again, the new `WriterProxy` starts at that number, the reader's first ACKNACK acknowledges the writer's whole history, and a TRANSIENT_LOCAL writer sends nothing.

For ROS 2 that loses the graph. `rmw_fastrtps` removes a participant's nodes from its graph cache when the participant is dropped (`custom_participant_info.hpp`: `DROPPED_PARTICIPANT` calls `graph_cache.remove_participant()`), and only the participant's latched `ros_discovery_info` sample puts them back, the sample the reader has just declared seen. So after a lease expiry between two living processes, both come back with topics, services and data flowing and with the other's nodes missing from `get_node_names()` (`ros2 node list`, rosapi's `/nodes`), until the other side's graph changes or one of the two restarts. It is not a shared-memory bug: the same happens over UDP. Found on a Panther on 2026-11-25: three 25 s `podman pause` cycles of the rosbridge container left the bridge without `/controller_manager` in its node list for 8 minutes, until a watchdog restarted it.

`0006` erases the record on every removal, as it already was for a writer that left. The new `WriterProxy` starts at zero and sends a preemptive ACKNACK with base 0, which `ReaderProxy::acked_changes_set()` already answers for a TRANSIENT_LOCAL reader by putting the writer's history back in line, whether or not the writer's side had dropped the reader too. What an application sees: after a lease loss and rediscovery a TRANSIENT_LOCAL reader gets the writer's kept history again, as a late joiner does (one `/robot_description`, one `/tf_static`, one latched state). VOLATILE readers get nothing more, persistent readers keep their own rule.

## 7. A participant is rebuilt while its removal still runs (the pair that never meets again, v7 on Jazzy, v8 on Humble and Lyrical)

`PDP::remove_remote_participant()` takes the proxy out of the participant list under the PDP mutex and then tears it down without the mutex: it unmatches the builtin discovery endpoints by GUID and returns the proxy to the pool. A `DATA(p)` of the same participant handled in that window finds no proxy, builds a new one and matches its builtin endpoints, and the rest of the removal unmatches exactly those. What is left is a proxy without endpoint discovery whose lease every received message renews: the two participants never see each other's endpoints again (no topics, no services, no data in either direction) while any third participant sees both, and nothing ends it but a restart of one of them. Upstream has the same code on 2.14.x, 3.x and master (2026-11-27), and 2.6.12 has it too.

The window opens when a lease expiry and a `DATA(p)` of the same participant are processed at the same moment, which is what a process does when it runs again after more than the lease: its event thread fires the overdue lease timer while a listener thread reads the announcements that queued up. With three 25 s stops 1 s apart it split about one pair in six. Traced with prints around both: the two split runs of 22 traced show "remove begins, create begins, create assigned, remove ends" on the resumed side at the last resume; 19 of the 20 whole ones show every removal end before the next create begins (one whole run had the interleave somewhere and ended whole; its log was not kept, and an interleave at an earlier resume is undone by the next lease expiry).

`0007` adds `PDPRemovalGate` (a private header): `remove_remote_participant()` registers the participant in the critical section that takes the proxy out of the list and unregisters it when the tear-down is over, and `PDPListener`, at the point where it already holds no lock, waits until the participant is not being removed (bounded to 5 s, then as before). The removal also clears the participant's changes from the PDP reader's history before it makes the reader forget the writer, not after: a `DATA(p)` accepted between the two would have been taken from the waiting listener while the reader's record of its sequence number stayed, and every later `DATA(p)` carries the same number.

The removal releases the gate by a copy of the participant's GUID prefix taken before the tear-down. The first build (`+husarion9`, unreleased) released it by the `partGUID` argument, and the lease check passes the proxy's own `m_guid` there, which the tear-down clears: no participant removed by lease ever left the gate, and every later first `DATA(p)` of it held a listener thread for the full 5 s, with the receiver's lock. A pair lives with that (every pair run of v7 read it whole). A world does not: a resumed process that removed a dozen participants works through their announcements at one per 5 s, hears nothing else on that port meanwhile, the leases it had just renewed run out again, and its node list and topic list never settle. Found on a Panther on 2026-11-28 (5 rounds of three 25 s pauses of the rosbridge container with `+husarion9` in the driver and the bridge: 2 blind, with different partial node lists, 3 whole), reproduced with `repro/pause_wide.sh` and with the robot's rosbridge image in a world of 17 participants (the gdb reading is under v7's evidence). Not explained: the robot's three whole rounds; on amd64 that build never read whole (one `pause_wide.sh` run, one round with the rosbridge image).

## 8. A heartbeat that comes before the initial ACKNACK cancels it (the one-sided blind node list, v7 on Jazzy, v8 on Humble and Lyrical)

Fix 6 relies on the new `WriterProxy`'s initial ACKNACK (base 0) to make a writer that still holds the reader as up to date put its history back in line. `WriterProxy::perform_initial_ack_nack()` sends it from a 70 ms timer and only while no heartbeat has come. When a heartbeat of that writer arrives first, the reader answers it with a request for the sequence numbers it misses, the writer takes them as acknowledged (`ReaderProxy::requested_changes_set()` has no change for this reader at or below its low mark) and sends neither data nor GAP, on every later heartbeat too.

The pair runs did not get there (all came back whole). A world does: with twelve never-stopped processes and one stopped three times for 25 s, 1 to 9 of the twelve never listed the stopped process's node again (five runs with fixes 6 and 7 only; the stopped process listed all twelve every time). Traced on the readers: all twelve took a first heartbeat (first 11, last 11) on a proxy that started from zero and skipped the initial ACKNACK; the ones that ended blind stayed at sequence number 10, the others got number 11. Why the stopped process's writer kept some reader proxies and not others was not traced. By the code, its listener threads renew a lease from the messages that queued up before its event thread reaches that participant's overdue lease check, so it removes only some of the twelve (every one of them dropped it), and its writer sends heartbeats at once to the readers of the ones it did remove and has matched again.

`0008` sends the initial ACKNACK from `WriterProxy::process_heartbeat()` when the first heartbeat reaches a proxy that starts from zero on a reader that is not VOLATILE. The answer to the heartbeat leaves later from its own timer, so the writer reads the two in order. It works in the reader's process, with any writer. Not covered: two participants of one process. A stopped process with several participants (the robot's rosbridge has three) can come back with its own other nodes missing from its node list, on the stock package and on this one alike; not traced (by the code, the same-process path sends its initial ACKNACK with a fixed count of 1, which a writer that kept its proxy would ignore).

## 9. A writer keeps a raw pointer to a reader of another participant of its process (the freed local reader, v9, Humble only)

A process with more than one participant in a domain (rclpy or rclcpp with several contexts, ros2_airlock's half and its cross-check participant) delivers between them in-process: a writer calls the reader of the other participant directly, through a pointer `ReaderLocator::local_reader()` caches. On 2.6.12 that is a raw `RTPSReader*`, dropped only by `matched_reader_remove()`. For the builtin discovery readers of a participant that was deleted, that call comes when the surviving participant's receive thread handles the dead one's DATA(p) dispose, which travels over the transport, after the readers are freed. Until then every change the survivor adds to its SEDP writers (it creates or deletes an endpoint of its own) calls into freed memory: SIGSEGV in `StatefulWriter::intraprocess_delivery+153`, a load through the freed reader's vtable, or the same call from `deliver_sample_to_intraprocesses`, `intraprocess_gap` or the heartbeat.

Upstream fixed it in eProsima/Fast-DDS PR #5034 (Redmine 21293, 3.2.0) and backported it to 2.14.x in PR #5367 (2.14.4), so Jazzy's 2.14.7 and Lyrical's 3.6.2 carry it. 2.6.x has no backport (2.6.13 and the branch on 2026-12-23 still hold the raw pointer). `patches/2.6.12/0009-intraprocess-writer-holds-a-counted-local-reader.patch` is PR #5367 carried to 2.6.12 by hand: the reader owns a `LocalReaderPointer`, writers hold a `shared_ptr` to it and take an instance for each call, and deleting a reader first deactivates the pointer and waits for the calls in flight. Seven hunks of #5367 did not apply and were ported (include lists, 2.6's log macro and its `processGapMsg`/`processHeartbeatMsg` signatures, no statistics connection list in `StatelessWriter`). One deliberate difference: `RTPSReader::local_actions_on_reader_removed()` is not virtual here (nothing overrides it), so no vtable changes.

ABI: no exported symbol is removed and no vtable changes. Compared with the published v8, 7 of the 9,598 classes in the installed headers have another layout. `RTPSReader` gains one member, the last one (upstream has it in the middle), so all it had before stays in place and its inline accessors keep working in a program built against the old header. It grows by 16 bytes (568 to 584 on 64 bit), and the members of the classes derived from it move by as much, so `StatefulReader::getTimes()` and `getMatchedWritersSize()` compiled into an old program read the wrong place. `ReaderLocator` trades a raw pointer for a `shared_ptr`; it and `ReaderProxy` grow by 8 bytes, and `ReaderLocator::local_reader()` returns another type under the same symbol. A program that uses those has to be rebuilt. In the ROS 2 Humble repository we found none: of the packages that depend on this one, no binary imports a symbol of these classes and no header reaches theirs (`rmw_fastrtps_shared_cpp` includes `ReaderDiscoveryInfo.h` and `WriterDiscoveryInfo.h`, which do not contain them).

Fix 9 is never used without fix 11. On its own it would bring two gaps to 2.6.12, one of which the stock library does not have (section 11). `build.sh` refuses the one without the other, and no published version has 9 alone: `+husarion15` is the first with either.

The same kind of program could also die in `StatefulReader::matched_writer_remove` or `EDP::unpairWriterProxy`. That is another fault, and fix 12 repairs it.

## 10. A deleted writer can stop a participant's discovery and reception for good (the PDP mutex and the event thread's pass, v9, Jazzy and Lyrical)

When a remote writer goes (its DATA(w) dispose: a deleted publisher or service client, a node that ends), the receiving thread runs `PDP::removeWriterProxyData()`, which holds the PDP mutex down to `WriterProxy::stop()`. If the event thread is inside that proxy's ACKNACK callback at that moment (state `BUSY`), `stop()` calls `initial_acknack_->recreate_timer()`, and `ResourceEvent::unregister_timer()` waits until the event thread has ended its whole pass over the timers that are due. A later timer of that pass that needs the PDP mutex never gets it: `PDP::check_remote_participant_liveliness`, which re-arms itself once per remote participant and lease period. The receiving thread waits for the event thread and the event thread for the PDP mutex. The process goes on publishing to the readers it knew and receives nothing, matches nothing new and answers no service call until it is restarted.

Upstream knows it as eProsima/Fast-DDS issue 6502 (open on 2026-12-24, no pull request; reported on 2.11.2 and 3.6.2). The hang was measured on Jazzy (section v9). On Lyrical's 3.6.2 it is read, not measured: every part of the cycle is in that source, but no run here has shown it. 2.6.12's `stop()` only cancels the two timers and has no such wait, so Humble does not get this patch.

`0010-writerproxy-stop-waits-for-its-own-callback.patch` lets `stop()` wait only for the callback of its own proxy. It moves `BUSY` to a new state `STOPPING`; the callback in course finds it when it ends, sets `STOPPED` and returns false, so its timer is not armed again; `stop()` then cancels both timers as it always did when no callback ran. A callback starts only from `IDLE`. Private header only (`src/cpp/rtps/reader/WriterProxy.h`), no ABI change.

Not covered: the same wait in `TimedEvent::~TimedEvent()` under other mutexes (a participant removed while a timer callback needs a mutex its remover holds), and issue 6502's second capture through intra-process delivery, where the callback `stop()` waits for needs the mutex itself.

## 11. A reference to a local reader is counted after it was read (the smaller window of fix 9, v9, every distro)

Upstream's fix for the freed local reader (section 9) leaves two gaps, and 2.14.7 and 3.6.2 ship them. `RefCountedPointer::Instance` reads whether the reader is alive and takes the pointer, and only then counts itself. A thread that deletes the reader in between finds no reference to wait for, and the writer calls a freed reader. And `StatefulWriter::intraprocess_heartbeat()`, which a timer calls without the writer's mutex, looks the reader up through a `shared_ptr` that other threads change with that mutex held.

`0011` counts first and reads after it, both under the mutex the deleting thread takes, and takes the writer's mutex before the lookup. No member moves and no exported symbol changes. `repro/local_reader_pointer.sh` runs the pointer class alone. The second gap is read in the source, not measured.

## 12. A reader's listener pointer is read twice (the null listener, v9, Humble only)

When a remote writer goes away, discovery tells the local readers it was matched with. 2.6.12 checks a reader's listener pointer for null and then reads the pointer again to call it. A thread that closes the reader sets the pointer to null, and if that happens between the two reads, the process dies of SIGSEGV in `EDP::unpairWriterProxy()` or `StatefulReader::matched_writer_remove()`. One participant is enough. With DDS security on, the functions that finish a match after the key exchange do the same (`EDP::pairing_remote_writer_with_local_reader_after_security()`).

Upstream repaired it in three steps, eProsima/Fast-DDS PR #2857, #2898 and #6371, and 2.14.7 and 3.6.2 have them all. `0012-discovery-reads-the-listener-pointer-once.patch` brings them to 2.6.12 in the form of PR #6591, which upstream closed without merging because 2.6.x takes security fixes only. The pointer is copied once, and the copy is checked and called. No exported symbol, class layout or vtable changes.

Not covered: the listener pointers of writers, which 2.6.12 also reads twice in places. No crash there was seen in our runs.

## 13. A handshake erases past the end of a list (the shifted heap, v9, Humble only)

With DDS security on, the handshakes of a participant with all its peers keep their messages in one history. To send a message again, `WriterHistory::remove_change_and_reuse()` looks it up, lets go of the lock, and takes it again to erase it. If another handshake changes the history in between, the erase can start past the end of the list. Its length is then negative, and it moves the memory behind the list down by a few bytes until some thread dies of it, usually far from the cause.

Upstream repaired it with one lock around both steps, eProsima/Fast-DDS PR #5115, and 2.14.7 and 3.6.2 have it. `0013-writer-history-remove-and-reuse-under-one-lock.patch` is that change. No exported symbol, class layout or vtable changes. `repro/history_class.sh humble 0013` runs the class alone: without the patch it crashes within seconds, and AddressSanitizer names the negative length.

## 14. Two threads change a reader's list of writers (v9, Humble only)

A reader's history keeps a list of the writers that are alive. The receiving thread adds a writer with its first sample and holds the reader's mutex. When another writer goes away, `DataReaderHistory::writer_not_alive()` takes it out of the same list and held no lock. If the list grows at that moment, one thread writes into freed memory. It takes a topic with several publishers that come and go, and no DDS security.

Upstream added the lock in PR #6123, and 2.14.7 and 3.6.2 have it. `0014-datareader-history-writer-not-alive-locks.patch` is that line. No exported symbol, class layout or vtable changes. `repro/history_class.sh humble 0014` runs the class alone, which dies without the patch and passes with it. That shows the fault, not how often a robot meets it; no crash in our longer runs is known to come from it.

## 16. A reader loses its sample pool to discarded samples (the reader that stops, v8.1)

A KEEP_LAST reader whose instance is full discards a sample whose source timestamp is older than the oldest one it keeps. That is right, but `DataReaderHistory::received_change_keep_last()` returns `true` for it, and to the reader `true` means "stored". Nobody gives the change and its payload back to their pools, so every discarded sample takes one change with it for as long as the reader lives. (A reliable reader already gave back a discarded sample that came in fragments.)

With the default resource limits a reader has 5001 changes. When the discards have used them up, only the few samples in its history are left to work with. A reader that has not taken those samples yet gets nothing more. One that keeps up goes on until the next gap holds more samples than it has left; then it refuses samples and asks for them again and again. On a robot, a reliable depth-4 `/tf` reader reached that state about 17 minutes after it was opened, with 4997 of its 5001 changes orphaned. Best-effort readers lose their changes the same way.

`0016` makes `StatefulReader::change_received()` and `StatelessReader::change_received()` check that the change really is in the history. One that is not counts as received, so it is not asked for again, and goes back to the pools. The listener is not called for it. The fix works in the reader's process, with any writer.

Not covered: a topic with keys (`@key` in its interface definition) whose samples are large enough to be sent in fragments. That path has the same `return true` in a different function. Topics without keys do not use it.

## 18. A closing participant answers a question about its types (the null mutex, v9, Lyrical only)

Fast DDS 3 participants ask each other about types and answer from a thread of their own. When a participant closed, 3.6.2 deleted the endpoints of that service first and stopped the threads afterwards. A question answered in between used the history of a deleted writer, and the process died of SIGSEGV in the thread `dds.tls.requests`. Any program can meet it that closes a participant while other nodes start.

`0018-type-lookup-stops-its-threads-first.patch` stops both threads before anything is deleted. Upstream has the same order since 3.6.3 (commit `3b4966787`), so the patch goes away with that version. Private headers only, no ABI change. 2.6.12 and 2.14.7 do not have this service's threads. `repro/close_world.sh` closes participants while other nodes come and go; see section v9 for the numbers.

## Known in v9 and not repaired

Read in the source, the stock library has the same code for each of these.

- **A crash while a participant closes, on a machine under heavy load.** `SharedMemManager::Listener::close()` can lock a mutex in a shared-memory port that the receiving thread has just replaced. It needs a port that was marked broken, which takes a listener that stands still for more than a second.
- **A shared-memory port left half-made.** If a process dies between creating a port file and initialising it, every later process that opens this port can wait without a limit when it creates a participant. Deleting the file in `/dev/shm` ends it, once the waiting processes are gone. Seen once, on v8.
- **With DDS security on:** a process that opens and closes participants under load can still hang, and on Humble it can also crash. In one kind of hang, two threads of a handshake wait for each other: one for a reader's mutex, the other for the security manager's. All of this was seen on v8 as well, in upstream code.
- **Humble, without DDS security:** a process that opens and closes participants under load can hang. The thread that sends asynchronous samples removes another sample from its own queue and waits for a mutex it already holds. Seen on v8 and on v9, in upstream code that no patch here changes.
- **Slow closes under heavy load,** up to 23 s on the stock library in our runs.

## Evidence

`repro/closed_world.sh` on amd64, 2026-10-03, stock package against the patched one:

| Release | Package | Second death | Verdict |
|---|---|---|---|
| Humble | ros-humble-fastrtps 2.6.12 | not noticed | closed 100 s after the load |
| Humble | 2.6.12 `+husarion1` | noticed | open after 600 s |
| Jazzy | ros-jazzy-fastrtps 2.14.6 | not noticed | closed 134 s after the load |
| Jazzy | 2.14.6 `+husarion1` | noticed | open after 600 s |
| Lyrical | ros-lyrical-fastdds 3.6.2 | not noticed | closed 135 s after the load |
| Lyrical | 3.6.2 `+husarion1` | noticed | open after 600 s |

On a Lynx (UGV OS, arm64), the stock world closed 11 of 11 times under two SIGKILLs of one participant followed by a graceful restart.

v2, 2026-10-03 and 2026-10-04. `repro/split_world.sh` (fix 2: eighteen participants, a planted dead owner of the discovery port's semaphore, one participant SIGKILLed so every survivor regenerates the port; two publishers and a newcomer run as uid 10001; SPLIT when a process is left on an unlinked segment, BROKEN when a newcomer misses a publisher without one) and `repro/blocked_sender.sh` (fix 3: three publishers and a subscriber; the subscriber dies with its listeners marked processing, and gdb marks its ports not ok while the first publisher is inside a send to one of them; WEDGED when the restarted subscriber never hears a live publisher, and `wedge.py` shows that publisher holding the dead port's mutex with its own thread):

| Release | Architecture | Package | split_world.sh | blocked_sender.sh |
|---|---|---|---|---|
| Humble | amd64 | stock 2.6.12 | SPLIT 7 of 24 (runs of 8: 2, 5, 0) | WEDGED 6 of 6 |
| Humble | amd64 | `+husarion4` | WHOLE 0 of 16 | RECOVERED 0 of 6 |
| Jazzy | amd64 | stock 2.14.6 | SPLIT 6 of 24 (2, 1, 3; 4 of 8 on 2026-10-03) | WEDGED 4 of 4 |
| Jazzy | amd64 | `+husarion3` (fixes 1, 2) | WHOLE 0 of 8 | WEDGED 4 of 4 |
| Jazzy | amd64 | `+husarion4` (v2) | WHOLE 0 of 24 (a first run, beside a package build, read one uid-10001 newcomer at 9 of 10: BROKEN 1 of 8) | RECOVERED 0 of 6 |
| Lyrical | amd64 | stock 3.6.2 | SPLIT 6 of 24 (3, 1, 2) | WEDGED 6 of 6 |
| Lyrical | amd64 | `+husarion4` | WHOLE 0 of 16 | RECOVERED 0 of 6 |
| Humble | arm64 | stock | SPLIT 13 of 24 (4, 4, 5) | WEDGED 6 of 6 |
| Humble | arm64 | `+husarion4` | WHOLE 0 of 24 | RECOVERED 0 of 6 |
| Jazzy | arm64 | stock | SPLIT 6 of 24 (1, 2, 3) | WEDGED 6 of 6 |
| Jazzy | arm64 | `+husarion4` | WHOLE 0 of 24 | RECOVERED 0 of 6 |
| Lyrical | arm64 | stock | SPLIT 9 of 24 (3, 3, 3) | WEDGED 6 of 6 |
| Lyrical | arm64 | `+husarion4` | WHOLE 0 of 24 | RECOVERED 0 of 6 |

The split is a race: a stock round splits 6 to 13 times in 24 per cell (amd64 on the lab NUC, arm64 on a 10-core VM, 2026-10-04), and one 8-round stock run on Humble amd64 read WHOLE. A fixed 8-round stock run would therefore turn the release workflow red now and then on a step that says nothing about the fix. The stock run of `split_world.sh` stops at its first split and allows up to 48 rounds: at the lowest measured rate (6 of 24) it misses with a probability below 1e-5, and below 1 % even at 0.10, the 95 % lower bound of that rate. With the change, stock runs on amd64 split at round 4 (Humble), 1 (Jazzy) and 10 (Lyrical). The patched run stays strict: 8 rounds, no split and no broken round. The rates on GitHub's runners are not measured; `CASES` sets the round count of either run. `blocked_sender.sh` needs no such margin: the stock package wedged in all 34 of its rounds across the six cells (and in the 4 of `+husarion3`), and one wedged round of six is enough.

The controls of `blocked_sender.sh` recover on the stock package: the same in-send flip without the processing mark (`LEVER=flip`, 0 of 4) and a plain kill (`LEVER=none`, 0 of 4). `closed_world.sh` keeps reading OPEN on `+husarion4` (Humble, Jazzy, Lyrical amd64).

On the Lynx, every process of the robot's shared-memory world was hotpatched with each package. One process was SIGKILLed 3 s into its start, after being stopped and having its own ports' listener slots marked as processing (what a process killed mid-message leaves behind); the rest was left to the robot's timing. With `+husarion3` (fixes 1 and 2), a process was left wedged and stranded in 4 of 11 rounds. Each time, its event thread was waiting on the dead port's mutex, which it held itself. With `+husarion4`, this happened in 0 of 23 rounds. The plain kill without the mark split 3 of 10 rounds with `+husarion3` on 2026-10-03 and 0 of 10 on 2026-10-04.

The UGV OS release candidate of 2026-10-04 (every robot-world process on v1) split its world once more, after a graceful restart of the airlock's robot half: a second participant exec'd into the half's container died by SIGKILL with it, and two driver processes were left on unlinked segments of the discovery port with their listeners stuck in processing, their own ports removed by their peers. `repro/restart_world.sh` models that sequence in one container: root participants, a uid-10001 "half" restarted with SIGTERM, a side participant SIGKILLed 0.4 s later, and short-lived `ros2 topic echo` participants ended by SIGTERM or SIGKILL. With `LEVER=forced` (the side participant dies with its listeners marked processing, and the in-send flip of `blocked_sender.sh`), Jazzy amd64:

| Package | `restart_world.sh`, `LEVER=forced` |
|---|---|
| stock 2.14.6 | STRANDED 8 of 8: the publisher whose send was caught strands on the old discovery segments, keeps its own ports' locks after its peers removed the ports, and holds the dead port's mutex with its own thread |
| `+husarion1` (v1) | STRANDED 8 of 8, the same three marks |
| `+husarion4` (v2) | WHOLE 0 of 8 |

Without the flip, the world's own timing in the container strands no round on any package (stock 0 of 16, v1 0 of 16, `+husarion4` 0 of 158, 64 of them with `docker update --cpuset-cpus` bursts during the restart; with the processing mark alone 0 of 12 each); the lever stands in for the robot's timing, which caught the same path in 4 of 11 rounds without 0003. An earlier version of the model let the `ros2` daemon, which the CLI participants spawn, survive into the next round's world after its files were deleted; that version stranded idle participants on every package (4 of 100 rounds, none since in 226), so the model now kills the daemon every round and those rounds are no reading of the packages.

## v3: Jazzy on Fast DDS 2.14.7

The ROS repository synced Fast DDS 2.14.7 for Jazzy on 2026-09-11, after the newest `ros:jazzy-ros-base` image was built, so an image that runs `apt-get upgrade` installs 2.14.7 and can no longer take the v2 package (apt refuses the downgrade). v3 rebuilds the same three patches on 2.14.7, as `+husarion5`. Humble (2.6.12) and Lyrical (3.6.2) did not move in the repository and are rebuilt from the same sources and patches as v2.

What 2.14.7 changes, against the v2.14.6 tag: 80 source files, mostly security (the security manager, PKI-DH, the AES-GCM crypto plugin, permissions parsing), the TCP transport and its RTCP messages, a new `BaseReader.cpp`, participant and endpoint discovery, a length underflow guard in `MessageReceiver`, an IPv4 address length check, the data-sharing listener and reader pool, and Fast CDR 2.2.8. None of it touches the shared-memory transport: `src/cpp/rtps/transport/shared_mem/` and `src/cpp/utils/shared_memory/` are byte-identical between the two tags, and the ROS source package `ros-jazzy-fastrtps 2.14.7-1noble` carries them unchanged (no Debian patches). The only shared-memory-adjacent change is in the bundled Boost: `rbtree_best_fit::check_sanity()`, which `SharedMemGlobal` calls when it opens an existing port, now also rejects a free block of size zero and checks the free total as it goes. A healthy segment passes both versions; only an already corrupt one can read differently. So upstream fixed none of the three bugs, and `patches/2.14.7/` are the 2.14.6 patches byte for byte. They apply without fuzz.

The same identity answers whether a v3 process and a v2 one can share a robot world (some images still on 2.14.6 `+husarion4`, others built later on 2.14.7 `+husarion5`). The segment and port layout (`CURRENT_ABI_VERSION`, `PortNode`, the listener table), the segment, port and lock file names (`_el`, `_sl`, `sem.*_mutex`) and the flock holder file of fix 2 (`<domain>_port<N>_mutex_holder`, its lock order and its 2 s timeout) are all the same source in both. `repro/install.sh` can mix two builds in one world (`MIX_DEB`: the uid-10001 participants load the second package, together with the repository's rmw_fastrtps and typesupport rebuilt against it, and every round prints which library each participant mapped).

| Architecture | Package | closed_world.sh | split_world.sh | blocked_sender.sh |
|---|---|---|---|---|
| amd64 | stock 2.14.7 | CLOSED 134 s after the load | SPLIT at round 1 | WEDGED 6 of 6 |
| amd64 | 2.14.7 `+husarion5` | OPEN after 600 s | WHOLE 0 of 8 | RECOVERED 0 of 6 |
| arm64 | stock 2.14.7 | CLOSED 134 s after the load (2 of 3 runs, see below) | SPLIT at round 1 | WEDGED 6 of 6 |
| arm64 | 2.14.7 `+husarion5` | OPEN after 600 s | WHOLE 0 of 8 | RECOVERED 0 of 6 |

Mixed world, Jazzy amd64, 2026-10-06, root participants on 2.14.6 `+husarion4` and the uid-10001 participants (the airlock halves' role) on 2.14.7 `+husarion5`: `split_world.sh` WHOLE 0 of 24, with 16 participants on the v2 library and 2 on the v3 one in every round, and `restart_world.sh` with `LEVER=forced` WHOLE 0 of 8, with the restarted half and its side participant on v3. In the same sitting, v2 alone read WHOLE 0 of 24 and v3 alone 1 BROKEN of 24: every participant alive, one port file, no split, and the single uid-10001 newcomer saw 8 of 10 publishers. A root newcomer read as low as 6 of 10 in rounds of both controls that stayed whole, because a round turns BROKEN only when both root reads are short but on a single short uid-10001 read. This is the newcomer's 30 s listing missing publishers, the same as v2's single 9 of 10 read above, and it says nothing about the package. A first mixed model that loaded the 2.14.7 library under the base image's rmw_fastrtps (built against 2.14.6, a pairing no image has) read BROKEN 2 of 40. One of those rounds had all three newcomers at 0 of 10 and ran before the round recorded which processes were alive. It did not recur in the faithful model, so it is no reading of the packages, but it remains unexplained.

Verdict: a robot world whose processes run v2 (2.14.6 `+husarion4`) and v3 (2.14.7 `+husarion5`) side by side carries all three fixes in every process. The two share the same shared-memory code and lock protocol, and the mixed runs read as whole as either package alone.

On arm64 (the 10-core VM), the first stock run of `closed_world.sh` read OPEN: the second death went unnoticed as it should, but the discovery ring did not fill within 600 s. Two runs after it closed at 134 s (2.14.7, and 2.14.6 as a control). The release workflow's arm64 job can therefore turn red on that step now and then without saying anything about the fix. Humble and Lyrical built on arm64 with this tooling (`+husarion5`): Humble split stock at round 1 and stayed whole patched 0 of 8, and Lyrical's stock world closed at 135 s.

## v4: large messages on Jazzy

`repro/large_message.sh` (fix 4) runs an rclpy publisher and a raw rclpy subscriber of `sensor_msgs/msg/Image` under `repro/robot_shm_only.xml`, a byte-identical copy of the robot profile UGV OS ships (sha256 `b90b78e74075ddf2194996ea85247076bade4d62f2502b966208380fb3269555`, from ros2_airlock's `testbed/rig/quadlets/fastdds_shm_only.xml`; it differs from that repository's `profiles/robot_world/fastdds_shm_only.xml` by one comment line). Eight cases of 20 samples each: 70 000 B and 1 MiB of 0x80, reliable and best effort; 70 000 B of zeros with 0x80 at `data[N - 60]` (the message's byte at `size - 60`), reliable and best effort; and the same byte one position earlier and later. A sample is whole when it has its exact serialized length and every field and data byte equal to what was sent. The verdict is TRUNCATED only when the `data[N - 60]` case is cut by exactly 60 bytes and both neighbours arrive whole, which shows that the one byte causes the cut and the size does not. It is WHOLE when all eight cases are whole. `repro/strip_check.cpp` calls the stripping function directly on hand-built messages: it shows that a message that does carry the statistics submessage still loses exactly it, including messages of 65 536 and 65 552 bytes, where the length alone cannot tell.

Jazzy amd64, 2026-10-15:

| Package | large_message.sh | strip_check.cpp |
|---|---|---|
| stock 2.14.7 | TRUNCATED: 70 000 B of 0x80 every sample 60 short (both QoS), 1 MiB of 0x80 0 of 20 (both QoS), `data[N - 60]` every sample 60 short (both QoS), the neighbours whole | 7 of 13 cases FAIL |
| 2.14.7 `+husarion5` (v3) | TRUNCATED, the same eight readings | (the stock header: 0001 to 0003 do not touch it) |
| 2.14.7 `+husarion6` (v4) | WHOLE: 8 of 8 cases, 160 of 160 samples whole and byte-exact | 13 of 13 ok |
| Humble stock 2.6.12 | WHOLE, 8 of 8 (not affected) | |
| Lyrical stock 3.6.2 | WHOLE, 8 of 8 (not affected) | |

The earlier reproducers on `+husarion6` (Jazzy amd64, same sitting): `closed_world.sh` OPEN after 600 s, `blocked_sender.sh` RECOVERED 0 of 6, `restart_world.sh` with `LEVER=forced` WHOLE 0 of 4. `split_world.sh` split no round, but read BROKEN in 2 of 24 rounds on `+husarion6` and 1 of 16 on `+husarion5` run beside it as a control (8-round runs: `+husarion6` 1, 0, 1; `+husarion5` 0, 1). Every participant was alive and there was one port file each time. In one `+husarion6` round, the single uid-10001 newcomer saw 7 of 10 publishers. In the other `+husarion6` round and the `+husarion5` one, all three newcomers saw 0 of 10. 0004 touches nothing on that path, and both packages read the same, so v4 does not regress it. The 0-of-10 round is the one the mixed-world model above left unexplained. It recurs on v3 alone and on v4, so it is no artefact of mixing builds. It can turn the release workflow's strict 8-round patched step red without saying anything about the four fixes.

Arm64 was not run for v4: the arm64 VM was busy with timing-sensitive work, and a package build there is not light load. The probe that found the bug cut samples the same way on that VM with the v3 package (2.14.7 `+husarion5`), and kept them whole on Humble and Lyrical. The release workflow's arm64 job runs `large_message.sh` on stock and patched before it publishes anything.

## v6: Humble's rebuild of 2.6.12

The ROS repository's Humble sync of 2026-10-31 rebuilt Fast DDS 2.6.12 as `ros-humble-fastrtps 2.6.12-1jammy.20261031.123121`, together with its neighbours (`foonathan-memory-vendor`, `tinyxml*-vendor`, `fastrtps-cmake-module`; `rmw-fastrtps` moved to 6.2.11 on 2026-11-05). The source package is still `2.6.12-1jammy`, so nothing in Fast DDS changed, but the binary's build stamp sorts above v5's Humble package, which was built on the stamp the pinned base image carries (`2.6.12-1jammy.20260723.233918`). An image that upgrades its ROS packages before installing v5 therefore refused it as a downgrade, and the ros2_airlock Humble image stopped building. A new build stamp of an unchanged version forces a release just as a new version does.

No base image carried the new build yet (the newest `ros:humble-ros-base`, built 2026-11-12, still has the 2026-07-23 one), so `distros.env` pins Humble's source version `2.6.12-1jammy`, as v3 did for Jazzy: the build installs the repository's newest build of it and patches that. `patches/2.6.12/` is unchanged; the three patches apply without fuzz (0003's hunk at a one-line offset, as before). The new package is `2.6.12-1jammy.20261031.123121+husarion8` on amd64 (`dpkg --compare-versions` puts it above the repository's build); on arm64 the stamp in front of `+husarion8` is the arm64 build's own (the repository's is `2.6.12-1jammy.20261027.203845`). v6 was built and run locally on amd64 only; the release workflow builds arm64 on its native runners and runs every reproducer there before it publishes. Jazzy (`2.14.7-1noble`) and Lyrical (`3.6.2-1resolute`) did not move in the repository and are rebuilt from the same sources and patches as v5, with the new suffix, since every release takes one N for every distro.

The reproducers had to follow: with a pin, `repro/install.sh` installed the repository's build only when the base image carried no build of the pinned version at all, so the stock runs kept testing the image's 2026-07-23 binary. It now installs the repository's newest build of the pinned version, the one `build.sh` patches.

Humble amd64, 2026-11-19, stock `2.6.12-1jammy.20261031.123121` against `+husarion8`:

| Package | closed_world.sh | split_world.sh | blocked_sender.sh | large_message.sh | host_id.sh |
|---|---|---|---|---|---|
| stock | CLOSED 101 s after the load | SPLIT at round 2 | WEDGED 6 of 6 | WHOLE 8 of 8 (not affected) | SPLIT (no 0005 on Humble) |
| `+husarion8` | OPEN after 600 s | WHOLE 0 of 8 | RECOVERED 0 of 6 | WHOLE 8 of 8 | SPLIT, as expected without 0005 |

The v8 release run met the split check's known newcomer listing miss on Jazzy arm64 twice in a row (`split_world.sh` with the package: one round of eight read the uid-10001 newcomer at 9 of 10 publishers, both root reads at 10, nothing stranded, every participant alive, one port file). Jazzy's sources and patches are the same as v7's. Since v8 the check reads a short uid-10001 newcomer a second time, as it always read the root newcomer twice, and calls the round broken only when that read is short again.

## v7: after a lease ran out between two living processes

Found on a Panther (UGV OS v1.29.0, `+husarion7`) on 2026-11-25: three 25 s `podman pause` cycles of the rosbridge container, and the bridge answered its health check with a node list that had lost the driver. Reproduced on amd64 with two containers sharing an IPC namespace under `robot_shm_only.xml` and `FASTDDS_HOST_ID`, a "driver" node and a "bridge" node, the bridge container paused with `docker pause` (the same cgroup freezer). 2.14.7, 2026-11-27:

| Build | runs | whole | blind node list, data flowing | split, no endpoints |
|---|---|---|---|---|
| `+husarion8`, 3 x 25 s | 12 | 0 | 8 | 4 |
| `+husarion8` and 0006, 3 x 25 s | 12 | 11 | 0 | 1 |
| 0006 and 0007, 3 x 25 s | 36 | 36 | 0 | 0 |
| 0006 and 0007, 1 x 25 s | 12 | 12 | 0 | 0 |

A 15 s pause (under the lease) loses nothing on stock 2.14.6 or `+husarion8`, and neither does a 25 s pause with a 60 s lease in the profile; the same blind node list appears on stock 2.14.6 over UDP with no profile at all. In the blind state topics, publisher counts and service calls work, and a third participant that joins sees both nodes. In the split state a third participant also sees both and both see it, but the two never match an endpoint again. `repro/pause_world.sh` runs eight such pairs in one container with SIGSTOP: `+husarion8` 7 blind and 1 split of 8, stock Humble 2.6.12 and stock Lyrical 3.6.2 8 blind of 8 each, `+husarion9` 8 whole of 8. On `+husarion9`, `host_id.sh`, `split_world.sh` (WHOLE, 0 of 8 rounds), `large_message.sh` (8 of 8) and `closed_world.sh` (OPEN after 600 s) still pass, and `pause_world.sh` read WHOLE 4 times of 4. Mixed pairs, 8 runs each way: with only the bridge on the fixes the bridge is whole and the unpatched driver's node list stays blind, and the reverse with only the driver patched. arm64 was not run.

The pairs missed two things a world shows, found on 2026-11-28 after a bench round on the Panther with `+husarion9` (fixes 6 and 7 as first built) in the driver and the rosbridge containers only: 2 of 5 rounds blind, with partial node lists that differed between the rounds. `repro/pause_wide.sh` runs one world, twelve driver processes and a bridge process, stops the bridge three times for 25 s and reads every node list once a second from 30 s to 90 s after the last resume. The same was run with the robot's rosbridge image (three participants in one process, frozen with `docker pause`, its node list read through `/rosapi/nodes` 30 s after the last unpause as on the robot) in a world of 17 participants in six containers sharing an IPC namespace: 20 synthetic nodes in 14 processes, the driver's six on the package under test, the eight of the other four containers on `+husarion8`. amd64, 2.14.7:

| Build | `pause_wide.sh`: the bridge lists / list the bridge, of 12 | rosbridge image: rounds with all 20 nodes at 30 s |
|---|---|---|
| stock 2.14.7 | 1 / 0 (1 run) | |
| `+husarion8` everywhere | 0 / 0 (1 run) | 0 of 6 (0 or 1 node listed) |
| `+husarion9` (6, first 7) in driver and bridge | 5 / 5 at 30 s, 4 / 7 at 90 s, never whole (1 run) | 0 of 1: nodes and topics come and go for the 180 s watched |
| 6, corrected 7 in driver and bridge | 12 / 11, 9, 3, 10, 9 (5 runs) | 8 of 8; the bridge's node missing on up to 9 of the 14 others |
| `+husarion10` (6, 7, 8) in driver and bridge | 12 / 12, whole from 1 to 3 s on (4 runs of 4; arm64 2 of 2) | 10 of 10 (5 chained after a restart of both; 5 more stopped at their first whole read 2 s after the last unpause, which can be a list from before the bridge ran its lease checks); all 14 others list the bridge |
| `+husarion10` everywhere | | 8 of 8 |
| `+husarion10` in the bridge only | | 5 of 5 |

A wider world with a slow bridge (eight more containers on `+husarion8`, 32 nodes, the bridge held to 0.3 CPU, `+husarion10` in driver and bridge) read whole at its first read 3 s after the last unpause in 9 rounds of 9 (a read that early can be a list from before the bridge ran its lease checks; the reads at 5, 10, 20, 30 and 60 s are in the next paragraph); there the 16 unpatched processes did not list the bridge's node again and the 6 patched ones did (read per process in 3 of the rounds). Stock Humble 2.6.12 and Lyrical 3.6.2 read 0 / 0 on `pause_wide.sh`. On `+husarion10`, `pause_world.sh` (8 whole of 8, twice on amd64 and once on arm64), `host_id.sh`, `large_message.sh` (8 of 8), `split_world.sh` (0 of 8 rounds), `closed_world.sh` (OPEN after 600 s) and `blocked_sender.sh` (0 of 6 rounds) still pass. The arm64 package was built natively and ran `pause_wide.sh` and `pause_world.sh` only.

What `+husarion9` did, read from the bridge with gdb while its lists came and went: six listener threads in a timed condition wait directly under `PDPListener::onNewCacheChangeAdded()` (the frame between is not symbolised in the stripped library; the gate's wait is the only one there), all three event threads idle (no removal running), and a user thread waiting on a condition in `MessageReceiver::removeEndpoint()`.

On the Panther (2026-11-28, arm64 `+husarion10` library bind-mounted into the driver and the rosbridge containers, everything else on `+husarion8`): the shipped build went blind again on its baseline round (30 s after three 25 s pauses the bridge listed only six nodes, the driver's not among them), and with `+husarion10` the bridge listed `/controller_manager` at every read 5, 10, 20, 30 and 60 s after the last unpause in 5 rounds of 5. The list was 26 of 26 in round 1; in rounds 2 to 5 `/joy_node` was missing (the teleop's joystick node, alive the whole time in the patched driver process; not explained), and in round 4 the bridge's own two sibling nodes too, the residual described above.

The missing `/joy_node` did not come back on amd64. The same world with the stock `joy_linux_node` (the source `resilient_joy_linux` is vendored from; no joystick) and a node that does nothing after start added to the patched driver container, read 5, 10, 20, 30 and 60 s after the last unpause: 27 rounds of 27 whole with the bridge held to 0.15 CPU among eight more containers (gaps of 0.3, 0.6, 1, 2 and 3 s between the pauses), 10 of 10 with the bridge subscribed to `/joy`, `/diagnostics` and `/rosout`, and 9 of 9 with every participant removal in the bridge slowed by 150 ms (a test build; its removal gate never ran out its 5 s). So what kept one node of a patched process out of the robot's list is not known, nor whether the bridge still had that process's endpoints (the robot run read node lists only). One thing in fix 7 is open by the code and was not seen in any run: the gate's 5 s bound is a point on the clock, so a process stopped while a listener waits in the gate finds the bound passed when it runs again and builds the proxy during the removal, as before the fix.

A second robot run the same afternoon (six rounds, reads at 5, 30 and 60 s, stopping at the first missing node other than the bridge's own) never lost `/joy_node` or any other node: only the bridge's own `/husarion_rosbridge` or `/husarion_rosbridge_ffi_exec` was missing, which is the sibling residual and happens on `+husarion8` too. The earlier `/joy_node` gap is not reproduced on the robot or on amd64.

How a process gets stopped for 20 s outside a test: nothing in UGV OS pauses a container (no `podman pause`, no freezer, no SIGSTOP in the image or in the Cockpit agent), so on a robot's shared-memory world it takes a debugger, a `podman pause` by hand or a process starved that long. Fix 6 also covers the common case that needs no stop: two hosts on a link that was down for longer than the lease.

## v8: the discovery fixes on Humble and Lyrical

v7 left Humble and Lyrical on fixes 1 to 3, and both lose the node list the same way: `pause_world.sh` and `pause_wide.sh` read their stock packages blind, and ros2_airlock's fleet half on Humble and on Lyrical never listed a peer again after a lease loss. v8 carries 0006, 0007 and 0008 to `patches/2.6.12/` and `patches/3.6.2/` under the same numbers (a patch file's number is its fix number, so both directories go from 0003 to 0006; fix 4 is a 2.14.x bug and fix 5 stays a Jazzy change). Every package becomes `+husarion11`; `patches/2.14.7/` does not change.

The three bugs, read in each source package:

| Fix | Humble, Fast DDS 2.6.12 | Lyrical, Fast DDS 3.6.2 |
|---|---|---|
| 6 | `RTPSReader::may_remove_history_record()` returns `!removed_by_lease`, `StatefulReader::matched_writer_add()` starts the new proxy at `get_last_notified()`: the same code as 2.14.7 | the same rule, moved to `BaseReader::may_remove_history_record()` (`src/cpp/rtps/reader/BaseReader.cpp`) |
| 7 | `PDP::remove_remote_participant()` erases the proxy under the PDP mutex and runs `actions_on_remote_participant_removed()` without it; `PDPListener` builds a proxy for a `DATA(p)` that finds none; the PDP reader's history is cleared after `removeRemoteEndpoints()`; the lease check passes `remote_participant->m_guid` | the same four, with the proxy's GUID named `guid` and `typelookup_manager_` in place of `tlm_` |
| 8 | `perform_initial_ack_nack()` sends only while `0 == last_heartbeat_count_`, and `process_heartbeat()` answers a first heartbeat from its own timer; the writer's side (`ReaderProxy::acked_changes_set()` with its "after losing lease duration" case, `requested_changes_set()`) is the same | the same in both functions, with the `state_` check 2.14.7 has |

What the port changed: nothing on Humble (Jazzy's hunks apply at other line numbers; one include block is laid out differently). On Lyrical 0006 patches `BaseReader.cpp`, the removal gate's header sits in `namespace eprosima::fastdds::rtps`, and the gate is released by a copy of `pdata->guid.guidPrefix`. Both keep the released fix 7: the gate is released by a GUID prefix copied before the tear-down, never by `partGUID`. The patches apply to the pristine source package without fuzz, and each `Subject:` line is Jazzy's, since the reproducers and ros2_airlock's e2e 250 read the package changelog for them ("a writer lost by lease is forgotten").

amd64, 2026-11-29, on a 16-thread x86 worker with no build beside the runs; two reproducers ran side by side most of the time (a pause run beside one of the older reproducers or beside another pause run, and Humble's first ones beside e2e 250). Stock is `2.6.12-1jammy.20261031.123121` and `3.6.2-1resolute.20260728.174239`, the builds the packages are made from:

| Release | Package | pause_world.sh | pause_wide.sh: the bridge lists / list the bridge, of 12 |
|---|---|---|---|
| Humble | stock 2.6.12 | BLIND in 7 runs of 7: 52 pairs blind, 4 split, of 56 | 0 / 0 at 30 s and at 90 s (1 run) |
| Humble | 0006 and 0007 only (a test build) | WHOLE: 8 of 8 (2 runs of 2) | 12 / 11 for the whole 60 s in 2 runs of 4, 12 / 12 in the other 2 |
| Humble | `+husarion11` | WHOLE in 8 runs of 8: 64 pairs of 64 | 12 / 12, whole from 1 s on (4 runs of 4) |
| Lyrical | stock 3.6.2 | BLIND in 7 runs of 7: 54 pairs blind, 2 split, of 56 | 0 / 0 at 30 s and at 90 s (1 run) |
| Lyrical | 0006 and 0007 only (a test build) | WHOLE: 8 of 8 (2 runs of 2) | 12 / 11 for the whole 60 s in 2 runs of 6, 12 / 12 in the other 4 |
| Lyrical | `+husarion11` | WHOLE in 8 runs of 8: 64 pairs of 64 | 12 / 12, whole from 1 s on (4 runs of 4) |

Without 0008 one driver of the twelve stayed blind to the bridge in 4 runs of 10 (Jazzy lost 1 to 9 of twelve in each of five runs), and in none of 8 with it. Stock pairs split on both releases (Humble 4 of 56, Lyrical 2 of 56; Jazzy's `+husarion8` read 1 of 8), so fix 7's window is open on 2.6.12 and 3.6.2 too, and no pair of 64 split with the fixes on either. That is a rate against a rate (at Lyrical's stock rate 64 pairs stay whole by chance about one time in ten), not a trace: the interleave was traced on 2.14.7 only. No build without 0006 or without 0007 was made.

Mixed pairs, one side on the base image's stock library and the other on `+husarion11` (a scratch copy of `pause_inner.sh`; each process's mapped library was read from `/proc/<pid>/maps`):

| Release | Stock side | patched side whole, stock side blind | split |
|---|---|---|---|
| Humble | the driver (never stopped) | 30 of 32 | 2 (in one the patched bridge still had the driver's node and publisher) |
| Humble | the bridge (stopped) | 30 of 32 | 2 |
| Lyrical | the driver | 24 of 24 | 0 |
| Lyrical | the bridge | 24 of 24 | 0 |

So fixes 6 and 8 work in the process that carries them, with a stock peer on either side. A pair with one stock process can still split, at about the stock rate on Humble (4 of 64 mixed, 4 of 56 stock). Two of those four had the stock process as the driver, which is never stopped and by the description of fix 7 has no removal racing an announcement; what split them was not traced. A patched process facing a stock peer gets its node list back; it is not protected from the split until the peer carries the fixes too.

The older reproducers on `+husarion11`, same sitting:

| Release | closed_world.sh | split_world.sh | blocked_sender.sh | large_message.sh | host_id.sh |
|---|---|---|---|---|---|
| Humble | OPEN after 600 s | WHOLE 0 of 8 | RECOVERED 0 of 6 | WHOLE 8 of 8 | SPLIT, as expected without 0005 |
| Lyrical | OPEN after 600 s | WHOLE 0 of 8 | RECOVERED 0 of 6 | WHOLE 8 of 8 | SPLIT, as expected without 0005 |

ros2_airlock's `testbed/e2e/250_fleet_lease_loss_heals.sh` (main `ae87bc8d`: one fleet half over Fast DDS, its only peer stopped three times for 25 s, the half's node list must hold the peer again within 30 s of the last resume, with the half's participant rebuild off) in that commit's image, built on `husarion/ros:<distro>-ros-base-20261128`, which carries `+husarion10`, and in the same image with `+husarion11` installed over it:

| Release | `+husarion10` (the test's skip taken out) | `+husarion11` |
|---|---|---|
| Humble | FAIL 2 of 2: `foreign_nodes` 0, `foreign_endpoints` 3 | PASS 2 of 2 |
| Lyrical | FAIL 2 of 2: `foreign_nodes` 0, `foreign_endpoints` 3 | PASS 2 of 2 |

With `+husarion11` the test switches itself on by the changelog line, so its entries in `expected_skips.humble` and `expected_skips.lyrical` are stale and the suite's runner counts the passing test as a failure until they are removed.

Not run for v8: arm64 (the release workflow builds and runs every reproducer on its native runners), Jazzy (same sources and patches as v7, new suffix), `restart_world.sh`, and a robot. `archive.ubuntu.com` did not answer on 2026-11-29, so the build and reproducer containers reached Ubuntu's archive through a mirror under the same host name; the ROS repository, the source packages and apt's signature checks were as always.

## v8.1: the reader's sample pool

`repro/reader_pool.sh` fills a reader that does not take, sends it more old samples than its pool holds, then new ones, and looks whether the new ones arrive. It has five cases (reliable at depth 4 and depth 1 with a pool of 50, reliable with the default limits, best effort, and two endpoints of one process) and three controls that must work on every package.

| Release | Stock | `+husarion11` | `+husarion14` |
| -- | -- | -- | -- |
| Humble 2.6.12 | LEAKED, 5 of 5 | LEAKED, 5 of 5 | RETURNED, 5 of 5 |
| Jazzy 2.14.7 | LEAKED, 5 of 5 | LEAKED, 5 of 5 | RETURNED, 5 of 5 |
| Lyrical 3.6.2 | LEAKED, 5 of 5 | LEAKED, 5 of 5 | RETURNED, 5 of 5 |

Every package ran it once on amd64 and once on arm64, some twice, always with the same result; two runs that another test on the same network had disturbed are not counted. The stream test below ran on arm64 with the two repaired readers preloaded over `+husarion11`. In a lossy stream on Jazzy (the pool cut to 60, the reader stopped for 950 ms every 3 s, 28 stops, one run each) the reader without the fix had an empty pool after about 40 s, took samples up to 6 s old and lost 1925. With the fix it lost none and its oldest sample was 952 ms old.

The exported symbols are the same as in v8 on all six packages. The release workflow runs the new test on both architectures. The patched package has to pass; the stock result is only reported and does not stop a release.

v8 as tagged cannot be built again, because the ROS repository has moved on to newer Fast DDS versions. From v8.1 on, the build and the reproducers read dated mirrors.

## v9: crashes and a deadlock in one process

The first four rows were measured on test builds (`+husarion13`) of the published v8 plus fixes 9 to 14, against v8 on the same machines. `+husarion15` carries the same patch files.

| What | v8 | v9 |
| -- | -- | -- |
| Jazzy, a process that creates and deletes participants under overload (fix 10) | 6 hangs in 547,155 deletions | 0 in 554,219 |
| Humble, the same churn, no security (fixes 9, 11 and 12) | 345 crashes and 3 hangs in 976 process runs, 58,117 closes | 1 in 537 runs, 43,609 closes: the shared-memory close above |
| Humble, the same churn with DDS security | 8 SIGSEGV, 3 aborts and 2 causes of hangs in 1,096 process runs, 107,033 closes | no SIGSEGV, 3 aborts and 1 hang in 951 runs, 100,610 closes (12 more runs, disturbed by another test, are left out; 3 of them hung) |
| The pointer class of fix 11 alone, 60 s (`repro/local_reader_pointer.sh`), rounds that used a deleted reader | Humble 14,520 of 43,682, Jazzy 9,837 of 29,660, Lyrical 10,918 of 31,825 | 0 on all three |

The packages of the release itself (`+husarion15`), beside v8.1 (2026-12-26):

| What | v8.1 | v9 |
| -- | -- | -- |
| Jazzy amd64, deletions under overload, 3 h, two worlds each | 5 hangs in 341,039 | 0 in 313,929 |
| Humble amd64, participants opened and closed without pause, no security | 60 crashes in 165 runs, 11,033 closes | no crash, 1 hang in 133 runs, 11,531 closes |
| The same with DDS security | 6 crashes and 1 hang in 550 runs | 5 crashes and 1 hang in 551 |
| Lyrical amd64, participants closing among nodes that come and go (fix 18) | 23 crashes in 8,636 rounds | 0 in 8,766 |
| `repro/close_world.sh` on Lyrical, 15 minutes | not run | no crash in 2,213 rounds on amd64 and 2,346 on arm64 |
| Humble amd64 with AddressSanitizer, no security: 90 cases of the reader pool and 69 process runs | not run | no report |
| Jazzy arm64, an airlock half for 4 h | no hang, crash or missed probe; 151.0 MB at the end after 14,164 rounds | the same; 160.9 MB after 15,952 rounds |
| Jazzy arm64 under load, a new process that has not seen a running topic after 3 s, first test | 70 of 3,000 (2.3 %) | 99 of 3,000 (3.3 %) |
| The same, separate repeat | 199 of 6,000 (3.3 %) | 190 of 6,000 (3.2 %) |

The last two rows are two tests of the same kind and are not pooled. In the first, 30 pairs of worlds, v9 was worse (one-sided p = 0.023). We then ran 60 new pairs as a repeat, and there v9 was not worse (p = 0.68, 95 % upper bound of the difference 0.45 points). The rest of the machine was quieter during the repeat, so a difference that shows only on a busier machine is not excluded. In 30 further pairs a package without 0010 ran beside one without 0011, and neither patch stood out. The median time to the topic was 93 to 94 ms in both tests and on both versions. Every process of the probe saw the topic in the end, the slowest after 3.8 s on v8.1 and 4.2 s on v9. An earlier test of `+husarion13` against v8 had shown 3.6 % against 3.3 %, within chance. The memory of the airlock half grew by 5.3 kB a round on both.

All six hangs on Jazzy in the first table, and the five in the second, show the cycle fix 10 removes. The second row of the first table is a test that closes participants as fast as it can; an ordinary node closes far fewer. On Humble the stock package crashed in 52 of 162 runs of the same test, so v8 did not bring this.

Since v8.1 the reproducers read the topic list of a new process to its end (`repro/newcomer.sh`). Before, they piped it into `grep -q`, which could close the pipe while `ros2` still wrote, and a healthy world then read as closed.

## Every process needs it

A single unpatched process in the shared-memory world keeps writing into its stale slot (fix 1), resets a dead owner's port mutex without the file lock (fix 2), can spin in the recovery loop (fix 3) or cuts its own large messages short (fix 4), so the world stays exposed. Fixes 6, 7 and 8 work in the process that carries them: a patched process gets its own node list and its own endpoint discovery back after a lease loss, an unpatched peer of it does not. So do fixes 9 to 14, 16 and 18: an unpatched process can still crash or stop, whatever its peers carry. Install the package in every image whose processes share the robot's `/dev/shm` world: the driver, rosbridge, cameras, the airlock halves and anything else, including the `ros2` CLI that runs inside those containers.

## Using the packages

Each release `v<N>` carries one package per distro and architecture under a stable name, `<package>-<distro>-<arch>.deb` (`fastrtps-jazzy-arm64.deb`, `fastrtps-humble-amd64.deb`, `fastdds-lyrical-amd64.deb`), plus `SHA256SUMS` and `VERSIONS` (the full package version of each file). An image pins the release and the checksum, so a rebuilt release can never slip in unnoticed:

```dockerfile
# The Fast DDS shared-memory fixes (husarion/fastdds-patched). Every image whose
# processes share the robot's /dev/shm ROS world needs it. The last three
# checks prove it at build time: the patched package is installed, its files
# are intact, and no other copy of the library exists for a process to load.
ARG FASTDDS_PATCHED=v4
ARG FASTDDS_SHA256_AMD64=<sha256 of fastrtps-jazzy-amd64.deb from SHA256SUMS>
ARG FASTDDS_SHA256_ARM64=<sha256 of fastrtps-jazzy-arm64.deb from SHA256SUMS>
RUN set -eu; arch=$(dpkg --print-architecture); \
    case "$arch" in amd64) sum=$FASTDDS_SHA256_AMD64 ;; arm64) sum=$FASTDDS_SHA256_ARM64 ;; *) exit 1 ;; esac; \
    curl -fsSL -o /tmp/fastdds.deb \
      "https://github.com/husarion/fastdds-patched/releases/download/${FASTDDS_PATCHED}/fastrtps-${ROS_DISTRO}-${arch}.deb"; \
    echo "${sum}  /tmp/fastdds.deb" | sha256sum -c -; \
    apt-get update && apt-get install -y --no-install-recommends /tmp/fastdds.deb; \
    pkg=$(dpkg-deb -f /tmp/fastdds.deb Package); apt-mark hold "$pkg"; rm -f /tmp/fastdds.deb; \
    dpkg-query -W -f='${Version}' "$pkg" | grep -q '+husarion' ; \
    dpkg --verify "$pkg"; \
    test "$(find / -xdev \( -name 'libfastrtps.so*' -o -name 'libfastdds.so*' \) -type f -not -path "/opt/ros/${ROS_DISTRO}/lib/*" | wc -l)" = 0; \
    rm -rf /var/lib/apt/lists/*
```

Lyrical's package is `fastdds` (`fastdds-lyrical-<arch>.deb`). `apt-get install` takes no extra packages: the patched package declares exactly the stock package's dependencies, which every image with the stock package already has. If the image already carries a newer Fast DDS than the patched package (the ROS repository synced a new version), apt refuses the downgrade and the build fails: build a new release for that version rather than ship the stock library. The hold keeps a later `apt-get upgrade` from replacing it.

For a private repository, the download needs a read token passed as a BuildKit secret (`RUN --mount=type=secret,id=gh_token`) and the API's asset URL with `Accept: application/octet-stream`; with a public repository the plain URL above works from any build host.

## Building and testing locally

```bash
./build.sh jazzy                                   # out/jazzy/ros-jazzy-fastrtps_<ver>+husarion15_<arch>.deb
repro/closed_world.sh jazzy                        # stock: the world must close (exit 0)
repro/closed_world.sh jazzy out/jazzy/*.deb        # patched: it must stay open (exit 0)
repro/split_world.sh jazzy                         # stock: the world must split within 48 rounds (exit 0)
repro/split_world.sh jazzy out/jazzy/*.deb         # patched: it must stay whole for 8 (exit 0)
repro/blocked_sender.sh jazzy                      # stock: a sender must wedge (exit 0)
repro/blocked_sender.sh jazzy out/jazzy/*.deb      # patched: it must recover (exit 0)
LEVER=forced CASES=4 repro/restart_world.sh jazzy                  # stock: the restart sequence strands a sender (exit 0)
LEVER=forced CASES=4 repro/restart_world.sh jazzy out/jazzy/*.deb  # patched: the world stays whole (exit 0)
repro/large_message.sh jazzy                       # stock: large samples are cut 60 bytes short (exit 0; Humble and Lyrical stock: whole)
repro/large_message.sh jazzy out/jazzy/*.deb       # patched: every sample whole and byte-exact (exit 0)
repro/host_id.sh jazzy                             # stock: an address change splits the world, FASTDDS_HOST_ID or not (exit 0)
repro/host_id.sh jazzy out/jazzy/*.deb             # patched: with FASTDDS_HOST_ID it stays whole (exit 0; still split without it)
repro/pause_world.sh jazzy                         # stock: a process stopped past the lease leaves node lists blind or the pair split (exit 0)
repro/pause_world.sh jazzy out/jazzy/*.deb         # patched: all eight pairs whole (exit 0)
repro/pause_wide.sh jazzy                          # stock: one world of thirteen, the stopped process and the others stay blind to each other (exit 0)
repro/pause_wide.sh jazzy out/jazzy/*.deb          # patched: every node list whole from 30 s to 90 s after the last stop (exit 0)
repro/reader_pool.sh jazzy                         # stock: a reader's pool leaks until it takes nothing more (exit 0)
repro/reader_pool.sh jazzy out/jazzy/*.deb         # patched: the pool gets every discarded sample back (exit 0)
repro/local_reader_pointer.sh jazzy                # fix 11 on its class, without and with it (exit 0)
repro/history_class.sh humble 0013                 # fix 13 on its class, without and with it; 0014 the same (exit 0)
repro/close_world.sh lyrical out/lyrical/*.deb     # patched: a participant closes for 15 minutes among nodes that come and go (exit 0)
PLATFORM=linux/arm64 ./build.sh jazzy out/arm64    # the arm64 package on an amd64 host, through qemu (hours)
```

The build writes the licence texts of the third-party code it compiles in into the package's `copyright` file and a list of the changed source files into its changelog. It reads the compiler's own list of files and stops when one belongs to a component that `licenses/components` does not name.

Each reproducer reads the expected verdict from the package changelog (the subject of every patch is written into it), so a package with an older patch set is expected to fail the newer reproducers. `blocked_sender.sh` installs gdb in its container (network for apt) and needs `SYS_PTRACE`; `locks.py`, `plant.py` and `wedge.py` read and plant the port state the reproducers use and work on a live host too.

`distros.env` pins each release's base image by digest and, optionally, the stock source package version to patch (such as `2.14.7-1noble`; the binary adds a build stamp that differs per architecture). Without a version, the build patches the version the base image carries.

`repro/snapshots.env` pins the rest. Every apt install in the build and in the reproducers comes from two dated mirrors, snapshots.ros.org and snapshot.ubuntu.com, at the dates of the shared ROS base image these packages go into. packages.ros.org keeps only the newest version of a package, and the build of v8 stopped working the day Jazzy moved to 2.14.8. The dated ROS mirror has no source packages, so the source is the Debian tag of the bloom release repository (github.com/ros2-gbp/fastdds-release), checked by its commit. The mirror's index is checked by its sha256 and not by its signature, because the signing key expires on 2027-06-01. A build still needs four servers to be up: Docker Hub, the two mirrors and GitHub.

To move to a new Fast DDS version, change both files and add `patches/<new version>/` in the same commit. The release workflow builds on amd64 and arm64 and publishes only when, on both, the stock package fails the reproducers and the patched one passes them (`large_message.sh` expects the stock package to fail only on a version whose `patches/<version>/` carries 0004, and reads WHOLE on the others; the stock result of `reader_pool.sh` is only reported).

## When to drop this

When upstream ships the fix and it reaches the ROS apt repository for a distro, stop installing the package for that distro and remove its row from `distros.env`. The upstream reports: not filed yet (drafts in `upstream/`). Fast DDS 2.14.7 does not fix any of the four, and has no host id override. Fixes 6 to 8 are not reported either; the code they change is the same on upstream's 2.14.x, 3.2.x and master branches as of 2026-11-27. Fix 9 is upstream's own from 2.14.4 and 3.2.0 on, and fix 11 closes a gap in it that is not reported there yet. Fixes 12 to 14 are upstream's too, in 2.14.7 and 3.6.2. Fix 18 is the order upstream has since 3.6.3. Fix 10 answers upstream's open issue 6502 and has not been offered there.
