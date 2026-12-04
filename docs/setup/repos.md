# Making a repo work with Foreman

Foreman runs any repo with a **compose-based** devcontainer
(`dockerComposeFile` and `service` in `devcontainer.json`, at
`.devcontainer/devcontainer.json`, `.devcontainer.json` or
`.devcontainer/<name>/devcontainer.json`). Codespaces compatibility isn't
a goal, so repos can change to fit.

## What Foreman adds

You don't add any of this to the repo; the agent layers it on:

- a compose overlay that strips every published port, turns off restart
  policies (the agent starts environments after a reboot, once secrets
  are back), labels the services, and mounts `/run/foreman` read-only
  into the devcontainer service
- the Foreman feature (Tailscale and Tailscale SSH, the secrets hook,
  git identity, the GitHub credential helper and `gh` wrapper)
- `COMPOSE_PROJECT_NAME` set to the environment's name, so every named
  volume is per copy

`initializeCommand` runs outside the containers, which is the
environment's own VM.

## What an environment can do

Each environment runs in a VM of its own, with its own kernel and its
own Docker, and nothing checks what the repo's config asks for. A repo
can use whatever Docker allows: privileged containers, the docker-in-docker feature,
capabilities, host namespaces, devices, `seccomp=unconfined` (the
official Go and Rust features ask for it, for debuggers), the Docker
socket, and bind mounts of any path. The "host" in all of these is the
environment's VM, which holds that environment and nothing else, so none
of it reaches the box or other environments.

What still applies:

- Published ports are stripped. Reach the environment over the tailnet
  instead; nothing outside the box could reach a VM's ports anyway.
- Foreman chooses CPU and memory independently. Each uses the environment
  override, then the repo default, then the box default (normally 4 vCPUs
  and 8 GiB). To resize an existing VM, open **Resources → Edit** on its
  environment page. For example, enter `8` for CPUs and `8` for memory in
  GiB. Clearing either field restores inheritance for that resource.
  Save, then **Stop** and **Start** to boot with the new size. A suspended
  VM resumes with its saved size. The data disk defaults to 64 GB.
- The VM is the only limit. Foreman sets no CPU or memory limit on the
  containers inside it, so a CPU limit with a fraction gives a VM with the
  next whole number of vCPUs, all of them usable. The repo's own Compose
  files can still limit a service.
- A container made by Foreman 0.8.3 or earlier keeps the limit it was made
  with. If its VM is later made smaller than that limit, starting it fails
  with Docker's `range of CPUs` error. **Rebuild** once to clear it.
- The network: the internet, and the box's LAN unless the box blocks it.
  Not the box itself, not other environments, and not the tailnet except
  through the environment's own node.
- Bind mounts of host paths outside the workspace bind the VM's paths,
  which hold none of your files.

Boxes before environment VMs refused most of the list above, with a
compose policy a box could loosen with `FOREMAN_POLICY`. That's gone.

## Docker inside an environment

The docker-in-docker feature works, and so does a `docker:dind`
sidecar with `privileged: true`. Either runs a daemon of its own inside
the environment's VM, with its images on the environment's data disk.

Often a daemon isn't needed, and leaving it out saves the second
daemon's memory and disk:

| What dind was for | Without it |
|---|---|
| Databases, caches, search, Selenium and other services | Add them to the compose file as sidecars. They get their own volumes per copy, and pick up secrets through `${NAME}`. |
| Building and deploying images | A remote builder or CI. `fly deploy` builds remotely by default; with plain Docker, point `docker buildx` at a remote builder or build in a workflow. |
| Pulling, retagging or pushing images | `crane` or `skopeo`, which need no daemon. |

## GPUs

Environments can't use a box's GPUs. A VM gets none of the box's
devices, Foreman doesn't pass GPUs through, and it never reserves one
for a `hostRequirements.gpu`. A compose service that reserves a
GPU fails to start. Before environment VMs, a box could let
environments share its NVIDIA GPUs (`FOREMAN_POLICY=gpu=allow`); that
went with shared Docker.

## Postgres 18 and its data volume

The `postgres:18` images keep data in a version-named directory under
`/var/lib/postgresql`, and refuse to start if something is mounted at the
old `/var/lib/postgresql/data`. A compose file written for 17 or earlier
then leaves the environment partly running, with the database exiting on
every start. Mount the volume one level up:

```yaml
services:
  db:
    image: postgres:18-alpine
    volumes:
      - postgres-data:/var/lib/postgresql   # not /var/lib/postgresql/data
```

Or pin the image to `postgres:17` until you're ready to move.

## Builds and caching

Every environment builds with the Docker in its own VM, so nothing is
shared between environments: a second copy of a repo pulls its images
and builds from scratch, as the first did. Within an environment, a
rebuild reuses that environment's cache and rebuilds from the first
layer whose files changed. It recreates the containers but doesn't
refetch a base image tag that has moved, so pin base images rather than
relying on `:latest`.

The cache lives on the environment's data disk and grows until it's
pruned. **Prune** on the box's page prunes Docker in every running
environment's VM (build cache unused for a week, dangling images and
unused anonymous volumes) and removes guest images and agent disks no VM uses any
more. Stopped environments aren't pruned. Nothing runs it on a
schedule.

### Recovering work after a failed first build

Retry and Rebuild use a fresh clone so they can pick up a fix pushed to the
branch. If the failed build left a workspace, the agent saves the entire
checkout, including its Git history. The operation log gives the path under
`/mnt/foreman-recovery/` inside the devcontainer. Each attempt has its own
read-only directory. Copy the files you need back into the active checkout.
These directories live on the environment disk until the environment is destroyed.

## Prebuilds

A prebuild saves the cold start. An admin builds one from the repo's
page, per box: the box makes an environment of the repo's default branch
in a VM of its own, keeps its disk (the clone, the pulled images, the
build cache), and throws the VM away. A new environment of that branch
on that box then starts from a copy of the disk (a reflink on XFS, so
instant) and its `devcontainer up` builds from the cache instead of
pulling and building from nothing. Environments of other branches, and
on other boxes, build as before.

What runs where:

- The prebuild runs `initializeCommand`, `onCreateCommand`,
  `updateContentCommand` and `postCreateCommand`, so whatever they
  install or download is on the disk. The environment made from it gets
  containers of its own, and the CLI runs those hooks again in them,
  then `postStartCommand`; hooks that skip work already done are fast.
- Named volumes and containers aren't kept: the environment's are its
  own, under its own name. A database a hook seeded is seeded again.
- The clone is brought up to the branch's tip when the environment is
  made, with that user's own token, so a prebuild a few days old gives
  today's code (and rebuilds whatever layers changed). Files the hooks
  made in the tree, like `node_modules`, stay. Only the files the branch
  changed since the prebuild are written, so the rest keep their
  timestamps and a build tool like Mix only recompiles what changed.
- Features get the versions the prebuild installed. A feature on a tag
  that moves (`:1`, `:latest`) would otherwise be installed again from
  scratch whenever the tag moved after the prebuild was built. A
  `devcontainer-lock.json` committed in the repo still decides when
  there is one. Features added to the config since the prebuild, and
  each person's own features, resolve as usual, and so does a rebuild
  of the environment.
- The prebuild clones with a GitHub token that can only read the repo
  (and its extra repos). By default it gets no secrets at all: no user,
  repo, owner or environment secrets, and no Tailscale key. A hook that
  needs a secret fails in the prebuild, so either keep those hooks in
  `postStartCommand`, have them skip when the secret is missing, or
  turn on **Use repo and owner secrets** (below).
- Everyone whose GitHub token reads the repo and its extra repos gets
  what's on the disk; anyone else's environment builds from nothing.
  Don't have a hook write anything there you wouldn't commit.
- A box needs 64 GB of free disk to start a prebuild
  (`FOREMAN_PREBUILD_MIN_FREE_DISK_GB` changes it). A build on a box with
  less says how much it has.

### Automatic rebuilds

Once a repo has a ready prebuild on a box, Foreman builds it again there
on its own, so new environments don't start from an old one:

- When the default branch changes something the build depends on. A few
  minutes after each repo sync (every 15 minutes), Foreman asks GitHub
  what changed since the prebuild's commit. The devcontainer config and
  everything in its folder count, and so do dependency lock files
  (`mix.lock`, `package-lock.json`, `yarn.lock`, `Gemfile.lock`, `go.sum`
  and the like), tool version files and Dockerfiles anywhere in the
  repo. Changes to source files alone don't: an environment fetches and
  compiles those itself. When GitHub can't say what changed (the compare
  fails or lists 300 files, or the box's agent is older and didn't
  report the prebuild's commit), it builds again, but no more than every
  6 hours. A branch rewritten since the prebuild builds again too.
- Every night, from 08:00 UTC (`FOREMAN_PREBUILD_REBUILD_HOUR`), to pick
  up feature tags and base images that moved without a commit. Without
  the GitHub App, this is the only automatic rebuild.

Only one automatic build runs on a box at a time, and none starts on a
box that's offline, cordoned, low on disk or hasn't reported its free
disk yet. While one runs, a build by hand on that box has to wait for
it. The current prebuild stays in use until the new one is ready,
then it's deleted. After an automatic build fails, the repo waits for the
next night on that box; building one by hand works as before.

### Repo and owner secrets in prebuilds

Some repos can't do much setup without a secret. An Elixir repo with
private Hex packages, for example, can't run `mix deps.get` without its
Hex key, so a prebuild without secrets skips the slowest part of the
setup. For those, an admin can turn on **Use repo and owner secrets** in
the repo's Prebuilds card. It's off by default, and it applies from the
next build.

With it on, the prebuild gets the repo's secrets and the owner secrets
for the repo's owner, the same way an environment does: in
`/run/foreman/secrets.env` for hooks, and for compose to interpolate. A
repo secret overrides an owner secret with the same name. User and
environment secrets are never included. The secrets live on the build
VM's tmpfs and are gone when it shuts down, and they're hidden in the
build log.

Whatever the hooks write with those secrets, though, stays on the disk.
Private packages a hook downloads, or a config file it writes a key
into, end up in every environment that starts from the prebuild. With
the GitHub App configured, only people whose GitHub token can read the
repo start from it, and their environments get the same repo and owner
secrets anyway. Still, check what your hooks write before turning this
on.

A box whose agent is older than this feature gets the secrets in
`secrets.env` only, so hooks have them but compose doesn't. Update the
box's agent to get both.

Build again after the devcontainer or its base images change: a
prebuild isn't refreshed on its own, and an environment from a stale one
still works, rebuilding the layers that changed. A new build replaces
the old one once it's ready; **Delete** frees its disk. The page shows
the prebuild new environments start from and, when it's another, the
latest attempt; one built for a default branch or devcontainer config the
repo no longer uses says it won't be used. **Prune** on the box's page
also deletes any prebuild disk the control plane no longer knows about.

## What to remove

- **Repo-level Tailscale:** install scripts, `tailscale-up.sh`, `TS_*`
  settings, the auth key mount, and `cap_add` or `devices` added only for
  Tailscale. The feature does all of it.
- **`env_file` entries pointing at gitignored files:** move those values
  into Foreman secrets. Login shells load them from
  `/run/foreman/secrets.env`; compose files can still use `${NAME}`.
- **Dotfiles, git identity and SSH `authorized_keys` setup** in
  `postCreateCommand`: set dotfiles and identity in Foreman's Settings
  (overridable per repo).
- **The `sshd` feature and any published SSH port:** Tailscale SSH
  replaces them.
- **Bind mounts to host paths** outside the repo: the host is the
  environment's VM, which has none of your files.
- **`ports:`** can stay; the overlay strips them.

## What trips a port up

Each of these broke a real repo moving onto Foreman. None of them shows
up as an error from Foreman.

- **The remote user doesn't run as the uid you set.** The agent changes
  the remote user's uid and gid to those of the user it runs as (the
  devcontainer spec's `updateRemoteUserUID`),
  which is the guest agent's own user in the VM (`foreman`, UID and GID
  1000 on new disks). Disks initialized by 0.6.0 or 0.6.1 keep their
  original 997:993 ownership so existing workspaces and volumes remain
  accessible. If a container system account occupies UID 997 and the
  initial build failed on one of those disks, create a fresh environment
  with the updated guest image. A Dockerfile's `useradd -u 1000` or common-utils'
  `userUid` doesn't survive that. HOME is fine (the CLI re-owns it), but
  anything else the image chowns to the user, `/usr/local/bundle` or a
  browser cache like `/ms-playwright`, isn't writable at runtime. Make
  those directories writable by any uid (`chmod -R a+rwX`) instead of
  chowning them.
- **A named volume for HOME keeps stale state.** Mounting a volume at the
  user's home keeps sign-ins (`~/.claude`, `~/.codex`, gh) through a
  rebuild, which is worth having. It also keeps lock files, sockets and
  pid files that the old container's processes left, and a new container
  can take those for a runtime that's still running. Clear them at start
  when nothing is running, as the Orca feature's `orca-serve` does.
- **A committed `devcontainer-lock.json` pins features.** The agent uses it
  when the repo has one, so a feature's new version never installs until
  the lockfile moves: run `devcontainer upgrade --workspace-folder .` and
  commit it. Without a lockfile the agent passes `--no-lockfile`.
- **Only the devcontainer service is on the tailnet.** Bind dev servers to
  `0.0.0.0`. A sidecar a laptop needs to reach (a database console, a CDN
  stand-in, Selenium's VNC) needs a relay from the devcontainer, such as
  `setsid nohup socat TCP-LISTEN:<port>,fork,reuseaddr TCP:<service>:<port>
  >/dev/null 2>&1 </dev/null &` in `postStartCommand`. URLs a laptop opens
  should default to the environment's name, which is also
  `COMPOSE_PROJECT_NAME`: `${APP_DEV_HOST:-${COMPOSE_PROJECT_NAME:-localhost}}`
  in compose, plus whatever the framework needs to accept that host (Rails'
  `config.hosts`, say).
- **Reaching the tailnet from inside goes through a proxy.** The feature's
  Tailscale runs in userspace, so the container's own outbound traffic
  doesn't go over the tailnet. Tailnet hosts are reachable through its
  SOCKS proxy: `curl --proxy socks5h://127.0.0.2:1055 http://<host>:<port>/`.
- **Lifecycle commands in object form run in parallel, and their output is
  held until each finishes.** Two entries that write the same file (two
  `bundle config` calls, an `npm install` next to a `mix assets.setup` that
  runs `npm ci`) race. A slow entry shows nothing in the environment's log
  until it ends, so it looks like a hang. Put anything that downloads under
  a `timeout`, let it print, and don't install `@latest` of tools whose
  dependencies you've baked into the image at a fixed version.
- **The login shell is whatever `/etc/passwd` says.** Tailscale SSH and
  `docker exec` use it, not VS Code's terminal setting. With common-utils,
  `installZsh` isn't enough: set `configureZshAsDefaultShell` too.
- **Prepend to PATH, don't replace it.** `"remoteEnv": { "PATH":
  "/home/<user>/.local/bin:${containerEnv:PATH}" }`. Replacing it drops
  directories features added (nvm's, say).
- **The dotfiles install command takes no arguments.** The CLI runs it as a
  file, so `script/setup --force` fails with exit 126. Point it at a script
  in the dotfiles repo that runs the real one with its flags.
- **Dotfiles are cloned to `~/dotfiles`.** If they expect another path
  (`~/.dotfiles`, say), set "Clone to" next to them in Settings.
- **With HOME in a named volume, dotfiles install once.** The CLI skips
  them while `~/.devcontainer/.dotfilesMarker` exists, and the volume
  keeps it across rebuilds. To reinstall, delete it and rebuild.

## Secrets: which kind

| Where the value is read | How it reaches it | After a change |
|---|---|---|
| A login shell, a dev server you start | `/run/foreman/secrets.env` | New shells immediately; **Restart all** for running processes |
| A compose file (`${DATABASE_URL}`) | Compose interpolation at start | **Restart affected** recreates the services that use it |
| git and `gh` | `/run/foreman/github-token`. `gh` uses it when neither `GH_TOKEN` nor `GITHUB_TOKEN` is set, so a secret by either name takes its place for `gh`. `FOREMAN_GH_TOKEN=off` leaves it out, for a `gh auth login` of your own ([attachments.md](attachments.md#using-your-own-gh-login)). | Nothing; read on every use |
| `gh --attach` | The control plane uploads the file, using a token that stays there ([attachments.md](attachments.md)) | Nothing |

Secrets are set in the browser, or from a shell with `foreman secrets`
([api-clients.md](api-clients.md#secrets-with-the-installed-cli)).

## Coming from Codespaces

- **`workspaceFolder`:** `/workspaces/${localWorkspaceFolderBasename}`
  with a `..:/workspaces` mount only works in Codespaces. Elsewhere the
  repo root is mounted at `/workspaces`, so that folder doesn't exist.
  Use `"workspaceFolder": "/workspaces"`, or mount `../..:/workspaces`.
- **Codespaces secrets:** shared ones become repo secrets in Foreman;
  per-developer ones become each developer's own secrets.
- **Private images or features on GHCR:** add a registry credential, see
  [ghcr-machine-user.md](ghcr-machine-user.md).
- **`customizations.codespaces`** can go. The `secrets` declarations in
  `devcontainer.json` are worth keeping as documentation.
- **Sidecars configured through compose interpolation** pick up changed
  secrets with **Restart affected**. **Stop** stops them gracefully, so
  shutdown hooks (deleting a temporary database branch, say) still run.
