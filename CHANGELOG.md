# Changelog

What's new and what's fixed in each Foreman release. Each version's GitHub release starts with its entry here, followed by the protocol it speaks and the migrations it runs. [Upgrading](docs/setup/upgrading.md) covers how to upgrade.

## 0.9.5 (2026-12-21)

### New

- **Rebuilds pull the newest images.** Rebuild and Pull and rebuild now pull the newest version of every image the environment uses, and the base images its Dockerfiles build from, before they recreate its containers. An environment on a tag like `:latest` gets whatever that tag points to now. Start, stop, restart and create keep the images they have. If a pull fails, the agent logs it and the rebuild carries on with the images the environment already has. (#524)

### Fixed

- An environment that moved live or suspended could hang in `stopping` days later, with `EXT4-fs error (device vdc) ... checksumming directory block` in its VM's log. The VM still had the agent disk from the box it left cached, but each box built its own agent disk, so the new box's disk didn't match. Every box now builds the same agent disk for the same release, and an environment only moves with its memory when the other box's agent disk matches the one its VM booted with. Otherwise it moves without its memory. (#517)
- Updated phoenix to 1.8.18, phoenix_live_view to 1.2.18, postgrex to 0.23.1, mint to 1.12.1, hpax to 1.1.1, decimal to 3.2.1 and oban_web to 2.13.4 for security advisories, including a cross-site scripting bug in phoenix_live_view (EEF-CVE-2026-144442). (#518, #520, #524)

### Upgrading

- Protocol 14 (0.9.4 spoke 13). Upgrade the control plane before the boxes. Once boxes run 0.9.5 agents, the control plane can't go back to an older release.
- One migration runs on boot. Back up first.
- Upgrade when no environment is moving with its memory.
- Until a box runs the 0.9.5 agent, environments move on and off it without their memory. A VM that started before its box got the 0.9.5 agent also moves without its memory until it's stopped and started once.
- Stop and start any environment that has moved live or suspended since 0.9.0 and hasn't been stopped since. It's still running with the old box's agent disk cached, which is what causes the hang above.
- Moving with memory needs e2fsprogs 1.47.1 or later and the same `foreman` user and group ids on both boxes. A box on e2fsprogs 1.47.0 builds a different agent disk every time, so its environments always move without their memory.
- A rebuild only pulls once the VM runs the 0.9.5 agent. A plain Rebuild on an updated box restarts the VM on the new agent first, so it pulls. Pull and rebuild on a VM that started before the update doesn't pull until you Rebuild or stop and start it.

## 0.9.4 (2026-12-03)

### New

- **Secrets have their own tab.** An environment's page is split into Overview and Secrets tabs, and Activity comes first on the overview, so a long list of secrets no longer pushes the log to the bottom of the page. The Secrets tab shows the environment's own secrets next to the ones it inherits and marks an inherited secret as "Overridden" when the environment sets its own. The tab is in the URL (`?tab=secrets`), so you can link to it. (#503)
- **Buttons show they're working as soon as you click.** Start, Stop and Retry change to "Starting…", "Stopping…" and "Retrying…" right away, other buttons show a spinner, and an action picked from the Actions menu shows a spinner on the menu's button once the menu closes. An action waiting for its box shows next to the environment's state on its page and on the dashboard, and its button stays disabled until the action finishes, fails or is cancelled. Forms do the same, and clicking twice no longer sends the request twice. (#502)

### Fixed

- The "Secrets changed" warning listed every changed secret, which took several lines with many of them, and long names ran past the edge of the box on a phone. It names the first three now, with "and N more" to show the rest. (#503)
- Panel titles sat at the top of their header instead of lining up with the header's buttons, for example on Resources, Box operations and Deployment. (#503)

### Upgrading

- Protocol 13, the same as 0.9.1. No migrations. Only the control plane changed, so boxes don't need to update.

## 0.9.3 (2026-12-02)

### Fixed

- Starting or restarting an environment whose VM booted on a release before 0.9.0 failed with `invalid command: [{"net_slot", "is not allowed"}]`. Once 0.9.1 gave such an environment its address slot, the box passed the slot on to the agent inside the VM, which is too old to know it. The box keeps the slot to itself now. To fix an environment that's already in error, stop it and start it.

### Upgrading

- Protocol 13, the same as 0.9.1. No migrations. The fix is in the box's agent, so it takes effect once boxes update to 0.9.3.

## 0.9.2 (2026-12-02)

### Fixed

- On Postgres, 0.9.1 crashed a box's connection every time the box reported its inventory, so boxes went offline and online every second, and environments' servers crashed when they started. Saving an environment's address slot used a savepoint, which Postgres refuses outside a transaction. It only uses one inside a transaction now.

### Upgrading

- Protocol 13, the same as 0.9.1. No migrations.

## 0.9.1 (2026-12-02)

### Fixed

- Moving an environment with its memory failed with "address slot 0 is another environment's" when its VM had started before 0.9.0, or when the box it was going to had another VM on that slot. Boxes now say which address slot each VM holds, and Foreman goes by that: an environment keeps the slot its VM has when no other environment has it, and a move only takes the memory along when that slot is free on the other box. Otherwise it moves without its memory, and Move to… says why. An environment gets a slot of its own the next time it's stopped and started.

### Upgrading

- Protocol 13 (0.9.0 spoke 12). Upgrade the control plane before the agents. Once boxes run 0.9.1 agents, the control plane can't go back to an older release.
- One migration runs on boot. Back up first.
- Until both boxes run the 0.9.1 agent, a move between them leaves the memory behind.

## 0.9.0 (2026-12-02)

### New

- **Move environments between boxes.** Move to… on an environment's page lists the boxes it can go to and how it would get there. A stopped environment moves its data disk. A suspended one keeps its memory when it moves to a box in the same move group (same CPU, kernel, guest image and address pool), and arrives stopped anywhere else. A running one moves live within a move group, paused for well under a second in testing, and stops and starts again anywhere else. An environment someone moved stays where it is until someone clicks Move back. (#478, #479, #480)
- **Drain a box.** Drain on a box's page moves its environments to the boxes that suit them, two at a time, and says what it couldn't move and why. End the drain and they come back. Anything Foreman moved by itself goes back once its box can take it again. (#479)
- **Cordon a box.** A cordoned box gets nothing new, but what's already on it keeps running. A new box setting, "Take environments moved off other boxes", lets drains and moves use a box for anyone's environments without sharing it for new ones. (#477)
- **Box preference, with Auto.** The new environment form asks which box you'd prefer, or Auto, which picks a box and says why. When the preferred box can't take it, the environment goes elsewhere, shows as away, and goes back by itself later. The API's `box_id` is now a preference too. Existing environments prefer the box they're on. (#475)
- **Suspend before a reboot.** Reboot on a box's page can suspend the box's running environments first and resume them, processes and all, once it's back. It waits up to 15 minutes for the suspends, and you can reboot straight away or call it off while it waits. (#474)
- **Why an environment is partly running.** Its page lists each container that's stopped, restarting or failing its health check, with the exit code, an out-of-memory kill, Docker's error or the health check's last output, and a Logs button for that service. When the box can't see inside the VM, the page says why. (#487)
- The same details are in the API (`containers` and `inventory_error` on an environment, with `environments:read`) and at the end of `foreman env show`. (#488)
- A box's page shows the address it takes moves on and which boxes it can move environments to with their memory. (#478)

### Fixed

- Suspending a VM that had used most of its memory could get it killed for running out of memory while it was being saved, losing what was in memory. A VM now gets extra room while it's saved. If it does run out, the error says so instead of `%Req.TransportError{reason: :closed}`. Needs vmctl 6. (#490)
- A VM killed for running out of memory and restarted within seconds never showed the kill on its page. (#482)
- A box's link to a VM crashed instead of reconnecting when a connection to it failed. (#482)
- A re-created network tap got a new random MAC address, so a resumed VM couldn't reach its gateway until its ARP entry expired. Needs vmctl 5. (#478)
- Release builds failed now and then when GitHub refused the Cloud Hypervisor download. The build now retries it. (#486)

### Upgrading

- Protocol 12 (0.8.12 spoke 10). Upgrade the control plane before the agents. Once boxes run 0.9.0 agents, the control plane can't go back to an older release.
- Five migrations run on boot. Back up first.
- Run the install script again on each box to get vmctl 6. Boxes keep working without it, but can't keep an environment's address when it moves or give a VM more room while it's saved.
- Moves between boxes need a tailnet grant that lets boxes reach each other on TCP 7311 (see `docs/setup/tailscale.md`), and `conntrack` installed on each box.
- Container details come from the agent inside each VM, which only updates when the VM cold-boots. Stop and start a running environment after its box updates to get them.
