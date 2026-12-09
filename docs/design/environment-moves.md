# Moving environments between boxes

Status: built, 2026-11-30, in the order in [Decisions](#decisions): suspend-for-reboot, box preference with Auto, cordon and drain, move groups and address slots, cold and suspended moves, then live moves. [architecture.md](../architecture.md#moving-between-boxes) describes what was built; this document keeps the research and the reasoning. Disk change tracking isn't built: the pause at a live move's switch is the re-read and hash described under [Disks](#disks), measured by the two-box test (`e2e/moves/run.sh`). It answers two questions: can Foreman live-migrate an environment's VM from one box to another, and if not fully, how short can the interruption get? It also proposes the placement model that moves need: a box preference with an Auto option, draining a box, and moving environments back afterwards.

The facts about Cloud Hypervisor (CH) come from its docs, release notes and the v54.1 source. Links are under [Sources](#sources). Anything marked *estimate* or *untested* still needs the hands-on run in [Spike plan](#spike-plan).

## Summary

- **Live migration is possible, with work on our side.** CH migrates a running VM's memory and device state between hosts over TCP or a unix socket, with a downtime target of 300 ms by default. It does not copy disks: it expects the disk files to already be at the same paths on the destination. Foreman's disks are local files, so Foreman has to move them itself.
- **We can still get a short pause without changing CH.** The destination only opens the disks when it receives the last protocol message (`State`), and the source sends that message after it has paused the VM. If the agents relay the migration stream between the boxes, which they need to do anyway for encryption and checks, the relay can hold `State` back for a moment and sync the last disk changes while the VM is paused. The VM then resumes on the destination with matching memory and disk.
- **How long the pause is depends on finding the changed disk blocks.** Without change tracking, the relay has to re-read the allocated part of each disk during the pause to find what changed. That is a few seconds for a typical environment (*estimate*: 15 GB at a few GB/s). With block change tracking it drops to well under a second. Users see their SSH or VS Code session freeze and carry on, and processes keep running.
- **Both boxes have to match.** CH needs a compatible CPU, and in practice the same CH version, guest image, agent disk and host kernel. The team's four production boxes are identical (Threadripper 9980X, kernel 6.12, agent 0.8.11), so live moves work there. Between an Intel box and an AMD box, the only option is a cold move: stop the environment, copy the disk and boot it on the new box.
- **Rebooting a box doesn't need a move.** Suspending every environment, rebooting and resuming them keeps every process. That's cheap to build because suspend and resume already work and a start already resumes a suspended VM. Moves are for maintenance that takes the box away for longer, and for moving load around.
- **Placement becomes a preference.** "Box" on the new environment form becomes "Box preference", with Auto as one option. Each environment keeps its preferred box separately from the box it's running on, so the system can place or move it somewhere else when it has to, and show that it's away. An environment that the system moved goes back on its own. One that someone moved by hand stays until someone moves it back.
- **Moves go over the tailnet.** The boxes connect to each other over Tailscale, which encrypts the stream. That needs a tailnet grant between Foreman boxes on one port.

## What Cloud Hypervisor provides

| Feature | Version | Notes |
|---|---|---|
| `send-migration` / `receive-migration` over `unix:` | long-standing | One connection. |
| Over `tcp:` | v43 | |
| Parallel TCP connections (`connections=1..128`), `downtime_ms`, `timeout_s`, `timeout_strategy` | v52 | `timeout_strategy=cancel` leaves the VM running on the source. |
| Migrating a VM that was paused first | v52 | The destination stays paused (`CompletePaused`). |
| Mutual TLS (`tls_dir`) | v53 | Accepts any client certificate from the CA. Plain TCP has no authentication at all. |
| `cancel-migration`, compatibility guaranteed from the previous two major versions (forward only) | v54 | Before v54, snapshots weren't compatible across major versions. |
| Timeouts on dead peers, `TCP_NODELAY`, AMD CPUID checks, serial and fd overrides on receive | v55 (2026-11-19) | v54.1 can hang on a peer that stops responding. |

**What the protocol does.** It sends a 16-byte request header (command, length), and each request gets an OK or error reply:

1. `Start`.
2. `Config`: the VM config plus the source's CPUID. The receiver checks CPUID compatibility and creates the VM's memory, but no devices yet.
3. `Memory`, repeated: first all of RAM, then the pages that changed since the last pass, until the rest fits in `downtime_ms`.
4. The source pauses the VM, sends the last dirty pages and releases its disk locks.
5. `State`: vCPU and device state. **The receiver builds the devices here, so this is when it opens the disks and the tap.**
6. `Complete`: the receiver resumes the VM and replies OK. When the source VM was paused at the start, it gets `CompletePaused` instead and stays paused.

Checked in `vmm/src/lib.rs` at v54.1: `vm_receive_state` builds the VM from the received state, `Complete` calls `vm.resume()`, and `send_migration` releases the disk locks before it sends `State`.

**What it doesn't do:**

- **Disks.** There is no storage migration and no tracking of changed disk blocks. An upstream issue (#8006) plans a QEMU-style mirror, and the Cyberus fork has a write-blocking mirror to a local path. Neither is in a release.
- **Zero pages.** The first pass sends all of guest RAM, zeros included, for private memory like ours.
- **Pausing between the last pass and the resume.** The destination resumes on its own. That's why the relay has to hold `State` back.
- **Fencing.** If the OK to `Complete` is lost, upstream issue #9208 describes the VM running on both hosts and writing the same disk. Foreman has to fence the source itself.

**Our devices.** virtio-blk on raw files, virtio-net on a named tap, hybrid vsock, the balloon with free page reporting, a serial file, Landlock and seccomp can all be migrated. A fix for stale disk data during the memory passes landed in v54.0. The vsock connections from the box don't survive (the device resets them), so the agent reconnects, as it already does after a resume.

**CPU.** CH checks that the destination supports every CPUID feature the source exposed. It doesn't check the vendor, and the guest keeps the source's CPUID after the move. CPU profiles that would let a mixed fleet agree on a common feature set are experimental and arrived in v55. The guest's TSC rate also has to be one the destination can run. Intel to AMD is very unlikely to work. Moving between bare-metal and nested boxes is untested.

## What Foreman has to add

### Disks

Each VM has three disks:

- `root.raw`: the environment's writable copy of the guest system image.
- `data.raw`: Docker's data, the clone, Tailscale state and the guest agent's state.
- The agent disk: read-only, and the same file for every VM running that agent version.

The destination already has the agent disk and the pristine guest image when it runs the same agent version. (That was wrong as first built: each box made its own agent disk with `mkfs.ext4`, which gives every image a random filesystem id and hash seed, so the same version meant different bytes on each box. A VM moved live in 0.9.x ran on its new box's disk under the filesystem it had cached from the old one, and failed six days later once its cache was evicted. [architecture.md](../architecture.md#moving-between-boxes) describes the fix.) It needs `root.raw` and `data.raw` to match what the paused VM last wrote.

Proposed approach: copy before the switch, then sync whatever changed in the pause.

1. **Bulk copy while the VM runs.** Copy the allocated parts of each disk (skipping holes with `SEEK_DATA`/`SEEK_HOLE`) to the destination, in chunks (say 1 MiB), with a hash for each chunk. Send `root.raw` as the blocks that differ from the pristine guest image, which the destination already has. Rate-limit the copy so other environments on the source keep their I/O. A second pass while the VM still runs picks up most of what changed during the first.
2. **Final sync in the pause.** When the source sends `State`, the VM is paused and its disks are quiet. The relay holds `State`, re-reads and hashes the source's allocated chunks, sends the ones whose hash changed, waits for the destination to write them, and then forwards `State`. The destination opens the disks only after that.

The re-read in step 2 is the slow part, and it grows with the allocated size, not with how much changed. Three ways to shrink it, roughly in order of effort:

| Option | Pause | Cost |
|---|---|---|
| Re-read and hash (above) | about 1 s per few GB allocated (*estimate*) | None beyond the relay. Works on ext4 as the boxes are set up today. |
| `fstrim` in the guest before the move | shrinks what gets read | Nearly free. Discard already works (STO-7). |
| dm-era between CH and the disk file | well under 1 s | Root work in vmctl: a loop device plus a dm-era target for each disk, and CH opens `/dev/mapper/...` instead of the file. Changes the storage path every VM uses, so it needs its own benchmark. |
| A reflink checkpoint and FIEMAP comparison | well under 1 s | Unprivileged, but needs XFS. The production boxes use ext4, and reflinked disks had slow first writes there. |
| Upstream block mirror (#8006) | under 1 s | Not released. Worth watching. |

Recommendation: ship with re-read and hash, measure the pause, and add dm-era only if the pause is too long for the disks people actually have.

Post-copy (start on the destination right away and fetch unread blocks from the source with dm-clone over NBD or iSCSI, the way Fly.io moves volumes) gives the shortest pause. But until every block has been copied, the environment depends on both boxes, and if the source goes down during that time nobody has a complete disk. That's a poor trade when the goal is to take the source box down for maintenance. Not recommended.

### The relay and its security

Agents never talk to each other today, and boxes need no open ports. A move needs a direct connection between two boxes. Decided: it goes over the tailnet.

- **Over the tailnet.** WireGuard encrypts the stream and identifies the box at each end. Guests can't reach tailnet addresses (the box firewall rejects `100.64.0.0/10` from `fm-` taps), so no environment can connect to a move in progress. The LAN would be no better: guests reach the box LAN by default, and their traffic leaves the box from the box's own LAN address.
- **Boxes need a grant to reach each other.** Today a box can't see the other boxes on the tailnet. The policy needs a Foreman box tag (the Flatcar join already uses `tag:foreman-box`) and a grant from that tag to itself on the move port only. [docs/setup/tailscale.md](../setup/tailscale.md) would document it. A box that isn't on the tailnet can't move environments.
- **Don't expose CH's own listener.** Plain TCP lets anything that can reach the port push a VM into the receiver. CH's TLS accepts any certificate from the CA. And Foreman wants to read the stream anyway, to hold `State` and check `Config`.
- **Relay through the agents.** CH talks to a unix socket in its VM's directory on each box. The host agents carry the stream between them. The receiving agent listens on its tailnet address only, and only for the duration of the move. It accepts the connection only with a token the control plane made for that one move, so another tailnet device with access to the port can't push in a VM nobody asked for.
- **Check `Config` on the receiving side.** The receiver builds the VM from the config the source sends, Landlock rules and disk paths included. A VMM that a guest had broken out to could send anything. The receiving agent should run the same checks `VM.SnapshotConfig` runs before a restore, and drop the connection if they fail. The VM unit's sandbox (it only sees its own directory under `/srv/foreman`) is a second layer.
- **Guest memory leaves the box.** SEC-3 in [vm-environments.md](vm-environments.md) says snapshots are never copied off the box, because memory holds secrets. Decided: memory may go to another Foreman box over the tailnet, and nowhere else. The live path streams it straight into the destination VM, so it's never written to disk on either side. A suspended environment's move copies its snapshot file, which is deleted from the source once the move commits. SEC-3 needs rewriting to say this.
- **Drop zero pages in the relay.** CH sends all of RAM in the first pass. The relay can skip all-zero pages on the wire. On the receiving side, the agent can rebuild the range table without them, as long as that page was never written by an earlier pass: fresh memory reads as zero anyway. That cuts transfer time, and it also stops the destination VM from holding its full memory size from the start, which free page reporting wouldn't give back. *Untested.*
- **Throughput.**
  - Tailscale's own measurements: since v1.40 and v1.54, on bare-metal Linux 6.2 or later, it can carry more than 10 Gb/s.
  - The production boxes run Tailscale 1.104.7 on kernel 6.12. Each has one active 10 GbE link, because the bond is active-backup with a 1 GbE backup.
  - The tailnet's 1,280-byte MTU and WireGuard's headers leave about 87% of the wire for data, against about 94% for plain TCP at 1,500 bytes. Expect about 8.5 Gb/s (about 1.05 GB/s) through Tailscale against about 9.4 Gb/s directly, roughly 10% slower, if the CPUs keep up and the two boxes have a direct path.
  - A path through a DERP relay would be far slower, so a move should check that the peers are connected directly before it starts.
  - The relay in the agents also has to keep up. Measure whether the BEAM can move about 1 GB/s. If it can't, the relay could be a small native helper shipped with the agent release, like CH itself.

### Network identity

The root helper gives each VM a slot `n` on its own box: tap `fm-vm<n>`, a /30 from the pool, and a MAC derived from `n`. Two boxes will often give the same environment different slots, which means the received config names a tap that doesn't exist and the guest has the wrong address.

- **Allocate slots fleet-wide** (chosen). The control plane gives each environment a slot, unique across the boxes it can move between, and vmctl takes it as an argument. The tap name, addresses and MAC are then the same on every box, and nothing in the guest changes. This needs the same `--vm-subnet` pool on those boxes. 16,384 slots is plenty for a team. The alternative, re-addressing the guest over vsock after the move (done in the clone spike, PRE-11), takes more steps and leaves the network down until it runs.
- **Give the tap a fixed MAC.** `ip tuntap add` gives the box end of the tap a random MAC, so after the move the guest's ARP entry for its gateway points at a MAC the new tap drops. Until the entry expires (*estimate*: up to tens of seconds), the guest can't send. Set the tap's MAC from the slot. The same problem probably affects resume on the same box today, because vmctl recreates the tap. That's worth checking on its own.
- **Outbound connections through the box's NAT break.** The new box has no conntrack entries for them. Database connections, websockets and downloads in progress get reset and have to reconnect.
- **Tailscale should carry on.** The node's keys and connections are in guest memory and on the data disk, so it's the same node with the same tailnet address, and peers learn its new endpoint from its next packets. A phone switching networks paused TCP for 2 to 8 s in one Tailscale issue. The connection to its DERP relay goes through the old NAT and may hang for a couple of minutes without keepalives, which matters when there's no direct path. After a move, the guest agent can tell tailscaled to rebind. *Untested.* No new node is created and no auth key is used.

### Fencing

Once `State` has been forwarded, the destination is the environment's home, and the source must never run it again. The relay sees both directions, so the rules can be exact:

- **Before `State` is forwarded:** a failure cancels the migration. The source keeps running (or is resumed), and the destination's partial copy is deleted.
- **After `State`, with the OK to `Complete` seen:** the move is committed. The source stops its VMM unit and keeps its disks only until the control plane tells it to delete them.
- **After `State`, with no OK seen:** the source VMM is stopped either way. The control plane asks the destination whether its VM is running. If it is, the move is committed. If the destination confirms its VM is gone, the source can be restored from its disks, which are still intact. That has to be a cold boot unless the source took a snapshot. A box that doesn't answer leaves the environment in `error` for an admin, instead of risking two copies writing to two disks. Two copies of a Tailscale node also fight over the same identity.
- **A source box that comes back later** must not cold-boot the environment on its next sync. The agent keeps a marker for a moved-out environment, and the control plane's sync on join treats the environment as belonging to its new box.

### Compatibility

The agent reports what's needed to decide whether a live move is possible: CPU vendor, model and a hash of its CPUID feature flags, the host kernel, the CH version (fixed by the agent version), the guest image digest and the VM pool. The control plane groups boxes that match ("move groups").

| Between boxes that... | Move |
|---|---|
| Are in the same move group | Live, falling back to paused if memory doesn't converge |
| Differ only in agent version | Upgrade one first, or move cold (newer to older isn't supported) |
| Differ in CPU, kernel or tier (bare metal and nested) | Cold only, until a spike shows otherwise |

## Kinds of move

| Mode | When | What the user sees | Pause (*estimate*, 8 GB VM, 15 GB disk, 10 GbE) |
|---|---|---|---|
| **Live** | Running, same move group | Session freezes and carries on, processes keep running | a few seconds with re-read and hash; under 1 s with change tracking |
| **Paused** | Running, same move group, memory changing too fast to converge, or an admin chose it | Same, longer | 7 to 10 s (all of RAM is sent while paused, the disk re-read happens at the same time) |
| **Suspended** | Suspended environments | Nothing until they start it | none: copy the snapshot and disks, and it's suspended on the new box |
| **Cold** | Stopped environments, or boxes that don't match | Processes restart, like a stop and start | 2 s stop + final disk sync + about 3.5 s boot |

A stopped environment's move is just a disk copy with nobody waiting on it, which makes "move it back the next time it's stopped" free.

## Placement

### Box preference

- **On the environment:** `preferred_box_id` (nullable: null means Auto) is added next to the existing `box_id`, which keeps meaning "where it is now". A box is "away" when `box_id` isn't the preferred box.
- **New environment form:** "Box" becomes "Box preference". The options are **Auto** and each usable box. The default stays what `default_box/2` picks today, so nothing changes for people who don't touch it.
- **Repo and user defaults:** a later addition (for example, "my environments prefer box-a").
- **When the preferred box can't take the environment** (offline, draining, or refusing on capacity), the form says why and names the box Auto would pick. Decided: the environment is created there and marked away, and it goes home on its own later (see below).

### What Auto picks

The filters are the same as `admission/4` in the public API, which already tries boxes in order:

- The user can use the box.
- It's online and VM-ready.
- It isn't cordoned or draining.
- It passes `check_placement`.

For a running move, it must also be in the source's move group. Among the boxes left, Auto ranks by:

1. A ready prebuild for the repo, branch and config (creates only). This is the biggest difference in start time.
2. Memory left after placing it, using the committed size the capacity checks already use, then CPU contention.
3. The user's own boxes before shared ones.
4. Bare metal before nested.

The UI shows the reason ("most free memory", "has a ready prebuild"), so a pick never looks random.

One gap: drains need somewhere to send other people's environments. On the team's boxes, each developer has roughly one box, and `usable_by?` only allows the box's owner and the users it's shared with. Proposal: a box setting, "Can take environments moved from other boxes", that lets system moves use the box without sharing it for new environments.

### Moving back

Decided: what happens depends on who moved the environment away.

- **Moved by someone** (**Move to…**): it stays on the new box until someone clicks **Move back**. The move doesn't change the preference. The dialog can offer "Make box-b its preferred box" for people who want the new box to be home, unchecked by default.
- **Moved or placed by the system** (a drain, a create that couldn't go to its preferred box, any automatic move): it goes home on its own as soon as it can. That means once the preferred box is Active, online, VM-ready and has room.
  - Stopped and suspended environments go right away, since nobody is using them.
  - A running environment goes live, and the system waits for a quiet spell (the reclaimer's idle signal) for up to an hour so the short pause is less likely to land mid-keystroke.
  - If a live move isn't possible (the boxes are in different move groups), it goes at its next stop.
- **Recording it:** each environment records whether it should return on its own (`return_home`), set by the move or placement that took it away and cleared when it gets home or someone changes its preference.
- **Environment page:** an "Away from box-a" badge. **Move back** is always there when it's away, for people who don't want to wait.
- **Box page:** "N environments prefer this box and are elsewhere", with **Move them back**.
- **Auto environments** have no home, so they're never "away". Rebalancing them to even out load is possible with the same moves, but isn't proposed yet.

## Draining a box

A box gets a placement state: **Active**, **Cordoned** (no new environments or moves in) and **Draining**.

**Drain** (box page, admin or owner) asks what the maintenance is for:

- **A reboot.** Two choices:
  - Suspend the running environments here and resume them after the reboot. Processes survive. The environments are unavailable for the length of the reboot.
  - Move them to other boxes. They stay available, and they move back when the box returns.

  Stopped and suspended environments stay, since their disks survive a reboot.
- **Longer maintenance, or retiring the box.** Running environments move live. Suspended and stopped ones move too, so nothing is stuck on a box that's away for days.

The dialog lists each environment with the box Auto chose and the kind of move, and an admin can change a target. Moves run a few at a time, to limit network and disk load. The page shows progress, and then "No environments are running here. It's safe to reboot." The existing **Reboot now** action (and its confirm text, "Its environments stop, and come back up once it rejoins") gets the same two choices: suspend them, or move them first.

**Undrain** returns the box to Active. The environments the drain moved away then go home on their own, as above.

The suspend-for-reboot part can ship before any move exists:

1. Queue `suspend` for each running environment, keeping the desired state as running and recording why.
2. Reboot once they're all suspended.
3. On rejoin, the existing sync sends secrets and a start, and the start resumes the snapshot.

The snapshot stays valid as long as the reboot doesn't change the agent version or the guest image (`VM.snapshot_compatible?`). An agent update queued at the same time has to wait until after the resume.

## Control plane changes

- **Schema:**
  - `environments.preferred_box_id`, `environments.return_home` and `environments.net_slot`.
  - A `moves` table: environment, from box, to box, why (manual, drain, return), mode, state, bytes copied, pause length, error.
  - `boxes.placement_state` and the "can take moved environments" setting.
  - The compatibility fields the agent reports.
- **One move at a time per environment, run by its `Environments.Server`.** Other operations queue behind it, as they do behind any operation today. A move is two operations, `env.move_in` on the destination and `env.move_out` on the source, under one `moves` row:
  1. The destination reserves capacity under the box lock and starts its listener.
  2. The source connects and runs the move.
  3. When both report back, one transaction switches `environments.box_id`.
- **Code that keys on `env.box_id` or `op.box_id` mostly keeps working** because each move operation has its own box id, but each piece needs a check for the moment `box_id` changes:
  - `owns_op`
  - `active_for_box`
  - the Dispatch cron
  - Housekeeping
  - `observe` and the OOM records
  - ports
  - readiness
  - `EnvironmentConnection.hosted`
  - `Access.own_box`
  - the metrics join

  Secrets need nothing special: they're rebuilt from the database for whichever box the environment is on. `env.secrets.write` to the destination goes first, so the destination agent has them for its next boot.
- **Tailscale needs no change.** The node id stays the same, so `replaced_device/2` doesn't fire.

## Agent and vmctl changes

- **vmctl `receive ENV_ID SLOT CPUS MEMORY_MB GUEST_SHA256 AGENT_VERSION`:** sets up the tap for the slot (with its fixed MAC) and starts CH in the VM's usual unit and sandbox with only `--api-socket`, ready for `receive-migration` on a unix socket in the VM's directory. Landlock comes from the received config, which the agent has checked.
- **`start` and `restore` take the slot** instead of picking one.
- **The source agent:** `send-migration` to a unix socket it listens on, then the relay, the disk copy and the final sync. It also stops the VMM unit afterwards and keeps a moved-out marker.
- **The destination agent:** checks `Config`, receives the disks into the new VM directory, writes the agent disk and guest image if it lacks them, waits for the guest's hello, steps the guest clock, and asks the guest to rebind Tailscale.
- **The guest agent:** `fstrim` before a move, and the Tailscale rebind after.
- **Move to CH v55 before shipping live moves.** It has timeouts on dead peers, fixes for hangs and faster transfers.

## Estimates for the production boxes

These are four identical boxes (Threadripper 9980X, 125 GB, Debian 13 kernel 6.12 on bare metal, ext4 on LVM, 10 GbE bond, agent 0.8.11). They are *estimates* to check in the spike:

| Step | Time | VM running? |
|---|---|---|
| Disk bulk copy, 15 GB allocated, at about 1.05 GB/s over the tailnet | about 15 s, longer if rate-limited | yes |
| Memory first pass, 8 GB (less with zero pages dropped) | 2 to 8 s | yes |
| Memory passes until convergence | seconds | yes |
| Last memory pass | ≤ 0.3 s target | **paused** |
| Disk re-read and hash, 15 GB | about 3 to 5 s | **paused** |
| Changed blocks, `State`, building devices, resume | well under 1 s | **paused** |
| ARP, vsock reconnect, Tailscale path recovery | 0 to a few seconds | yes, network recovering |

The pause is about 4 to 6 s with re-read and hash, and roughly 0.5 s if dm-era tracking replaces the re-read. The whole move takes under a minute.

## Decisions

Nate decided these on 2026-11-30:

| Question | Decision |
|---|---|
| The preferred box can't take a new environment | Create it on the box Auto picks and mark it away |
| Moving back | Moved by someone: stays until someone clicks Move back. Moved or placed by the system: goes back on its own as soon as it can |
| Guest memory crossing boxes | Allowed, over the tailnet only |
| Order of work | Suspend-for-reboot first, then box preference with cordon, drain, and cold and suspended moves, then live moves, then disk change tracking if the pause needs it |

Chosen in the design, since nobody sees a difference: address slots are allocated by the control plane, so a moved VM keeps its address.

Still open:

- Rebalancing Auto environments when boxes get uneven: later, or never?
- Disk change tracking: ship with re-read and hash and measure (proposed), or build dm-era in from the start? The order of work above assumes measuring first.

## Spike plan

Each step needs a go-ahead before running anything on a shared box:

1. **One host:** the shared test box, in a scratch directory, unprivileged, no taps.
   - Two CH v54.1 processes (then v55) with the current guest image.
   - Migrate over unix sockets through a small relay that holds `State` while it hashes and syncs a copy of the disks.
   - Measure the pause and total time.
   - Check the guest's filesystems (`fsck`, plus a checksum workload writing during the move), vsock reconnect and the clock.
   - Try a paused move, cancel before `State`, and killing the relay after `State`.
2. **Two throwaway VMs on the testbench** (nested, with taps and the real firewall tables): the tap MAC, ARP recovery, NAT flows, and a Tailscale node's TCP connections across the move (with a test tailnet key).
3. **Two production boxes:** only with an explicit go-ahead and an environment made for the test. This needs the tailnet grant between boxes first. Measure throughput over the tailnet (a direct path, not DERP) with and without the BEAM relay, the disk re-read rate on their ext4 volumes, and the effect on the other environments.

## Sources

Cloud Hypervisor:

- [docs/live_migration.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/live_migration.md)
- Release notes: [v43](https://www.cloudhypervisor.org/blog/cloud-hypervisor-v43.0-released/), [v52](https://github.com/cloud-hypervisor/cloud-hypervisor/releases/tag/v52.0), [v53](https://github.com/cloud-hypervisor/cloud-hypervisor/releases/tag/v53.0), [v54](https://github.com/cloud-hypervisor/cloud-hypervisor/releases/tag/v54.0)
- [docs/releases.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/releases.md) (n-2 compatibility) and [docs/cpu.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/cpu.md) (profiles)
- Source at v54.1: `vmm/src/lib.rs` (`vm_receive_migration_step`, `vm_receive_state`, `send_migration`), `vmm/src/migration/transport.rs`, `vm-migration/src/protocol.rs`
- Issues and PRs:
  - [#7111](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/7111) (migration tracker)
  - [#8006](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/8006) (block storage migration)
  - [#9208](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/9208) (VM left running on both hosts)
  - [#9274](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/9274) and [#7068](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/7068) (CPU compatibility)
  - [#9447](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/9447) (TSC)
  - [#8899](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/8899) and [#8943](https://github.com/cloud-hypervisor/cloud-hypervisor/pull/8943) (downtime numbers)
  - [#9015](https://github.com/cloud-hypervisor/cloud-hypervisor/pull/9015) (block data during precopy)
  - [#7958](https://github.com/cloud-hypervisor/cloud-hypervisor/pull/7958) (vsock on restore)
- Cyberus fork [PR #175](https://github.com/cyberus-technology/cloud-hypervisor/pull/175) (disk mirror)

Moving disks:

- [Fly.io, Making Machines Move](https://fly.io/blog/machine-migrations/) (dm-clone over iSCSI)
- Kernel docs for [dm-clone](https://docs.kernel.org/admin-guide/device-mapper/dm-clone.html) and [dm-era](https://docs.kernel.org/admin-guide/device-mapper/era.html)
- [QEMU live block operations](https://www.qemu.org/docs/master/interop/live-block-operations.html)
- [LINBIT thin-send-recv](https://github.com/LINBIT/thin-send-recv)
- [bdsync](https://github.com/rolffokkens/bdsync)

Tailscale:

- [netmon.go](https://github.com/tailscale/tailscale/blob/main/net/netmon/netmon.go)
- [derpserver.go](https://github.com/tailscale/tailscale/blob/main/derp/derpserver/derpserver.go)
- Issues [#22337](https://github.com/tailscale/tailscale/issues/22337), [#15776](https://github.com/tailscale/tailscale/issues/15776) and [#17576](https://github.com/tailscale/tailscale/issues/17576)
- Throughput: [Surpassing 10Gb/s over Tailscale](https://tailscale.com/blog/more-throughput), [UDP throughput (v1.54)](https://tailscale.com/blog/quic-udp-throughput), [performance best practices](https://tailscale.com/kb/1320/performance-best-practices)
