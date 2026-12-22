#!/bin/sh
# Environments moving between two boxes, for real: the control plane
# release image, a git server for the fixture repo, and two boxes, each a
# privileged container booting systemd with this machine's KVM, with the
# agent installed by the served install script and environments in Cloud
# Hypervisor VMs. The boxes reach each other on a Docker network, which
# stands in for the tailnet (FOREMAN_MOVE_ADDRESS).
#
# Covers a suspended environment moving with its memory (its processes
# carry on), Move back, a running environment moving live (the same
# guest boot, and how long it paused), and a drain that moves an
# environment off a box and brings it back when the drain ends. Prints how long each move took,
# and with GITHUB_STEP_SUMMARY set, adds the table to the job's summary.
#
#   E2E_VM_THROWAWAY=1 e2e/moves/run.sh
#
# Like e2e/vm/run.sh it needs KVM, Docker, sudo, git, python3, openssl,
# zstd and Elixir, and only runs on a machine you'll throw away.
# E2E_GUEST_TAR, E2E_AGENT_TARBALL, E2E_AGENT_SIG and E2E_CP_IMAGE reuse
# what's built.
#
# The commands in single quotes run in the control plane.
# shellcheck disable=SC2016
set -eu

[ "${E2E_VM_THROWAWAY:-}" = 1 ] || {
  echo "e2e/moves/run.sh runs VMs on this machine; set E2E_VM_THROWAWAY=1 on one you'll throw away" >&2
  exit 64
}

cd "$(dirname "$0")/../.."
root=$(pwd)
work=$root/tmp/e2e-moves
mkdir -p "$work"
version=0.1.0
target=linux-amd64
project=${E2E_PROJECT:-foreman-moves}
net=$project-net
prefix=172.31.77
cp_ip=$prefix.4
git_ip=$prefix.5
cp_name=$project-cp
git_name=$project-git
box_image=$project-box
port=4100
url=http://127.0.0.1:$port

say() { printf '\n== %s\n' "$*"; }
fail() {
  printf '\nFAILED: %s\n' "$*" >&2
  logs
  exit 1
}

logs() {
  echo "== control plane" >&2
  docker logs --tail 80 "$cp_name" >&2 2>&1 || true
  echo "== boxes" >&2
  cp_eval 'E2EMoves.boxes()' | grep '^BOX' >&2 || true
  for n in 1 2; do
    echo "== box$n's KVM and VM helper" >&2
    docker exec "$project-box$n" sh -c 'ls -l /dev/kvm /dev/net/tun /dev/vhost-net; cat /sys/kernel/security/lsm; echo
      for verb in version landlock; do echo "vmctl $verb: $(/etc/foreman-agent/vmctl $verb 2>&1)"; done' >&2 2>&1 || true
    echo "== box$n agent" >&2
    # Without the stack traces, which fill it.
    docker exec "$project-box$n" journalctl --no-pager -n 1500 -u foreman-agent 2>&1 |
      grep -Ev ' {4}\(|Got value:|#Function<|Last message:|State: %' | tail -n 150 >&2 || true
    echo "== box$n VM units" >&2
    docker exec "$project-box$n" sh -c 'ls -la /srv/foreman/vms/ 2>&1
      journalctl --no-pager -n 80 -u "foreman-vm-*"' >&2 2>&1 || true
    docker exec "$project-box$n" sh -c 'for log in /srv/foreman/vms/*/serial.log /srv/foreman/vms/*/ch.log; do
      [ -e "$log" ] || continue; echo "== $log"; tail -n 40 "$log"; done' >&2 2>&1 || true
    if [ -s "$work/box$n/e2e/memory.log" ]; then
      echo "== box$n's VM memory, sampled through the suspend (MiB)" >&2
      tail -n 80 "$work/box$n/e2e/memory.log" >&2
    fi
  done
}

# Samples a VM unit's memory (MiB) until the unit is gone, into the box's
# e2e directory: what a suspend charges the VM, against its limit.
sample_memory() { # box number, env id
  docker exec -i "$project-box$1" sh -c 'cat > /var/lib/foreman-e2e/sample-memory && chmod +x /var/lib/foreman-e2e/sample-memory' <<'EOF'
#!/bin/sh
cg=/sys/fs/cgroup/foreman.slice/foreman-vm-$1.service
out=/var/lib/foreman-e2e/memory.log
: > "$out"
i=0
while [ -d "$cg" ] && [ $i -lt 3000 ]; do
  awk -v now="$(date +%s.%N)" -v cur="$(cat "$cg/memory.current")" -v max="$(cat "$cg/memory.max")" \
    -v oom="$(awk '$1 == "oom_kill" {print $2}' "$cg/memory.events")" '
    $1 ~ /^(anon|file|file_dirty|file_writeback|shmem)$/ { s = s " " $1 "=" int($2 / 1048576) }
    END { if (max != "max") max = int(max / 1048576)
      printf "%.1f current=%d max=%s oom_kill=%s%s\n", now, cur / 1048576, max, oom, s }' "$cg/memory.stat" >> "$out" 2>/dev/null || break
  i=$((i + 1))
  sleep 0.2
done
EOF
  docker exec -d "$project-box$1" /var/lib/foreman-e2e/sample-memory "$2"
}

# The highest a sampled field got, in MiB.
memory_peak() { # box number, field
  sed -n "s/.* $2=\([0-9]*\).*/\1/p" "$work/box$1/e2e/memory.log" | sort -n | tail -1
}

wait_for() { # description, seconds, command...
  desc=$1 timeout=$2
  shift 2
  i=0
  until "$@" >/dev/null 2>&1; do
    i=$((i + 2))
    [ $i -lt "$timeout" ] || fail "timed out waiting for: $desc"
    sleep 2
  done
  echo "ok: $desc"
}

if command -v mise >/dev/null 2>&1; then mix="mise x -- mix"; else mix=mix; fi

cp_eval() {
  docker exec "$cp_name" env -u PHX_SERVER /app/bin/foreman eval \
    "Code.eval_file(\"/e2e/linux/eval.exs\"); Code.eval_file(\"/e2e/moves/eval.exs\"); $1" 2>&1
}

lv_click() { # path, event, value-json
  if command -v node >/dev/null && node -e 'process.exit(typeof WebSocket === "function" ? 0 : 1)'; then
    node "$root/e2e/lv-click.mjs" "$url" "$cookie" "$@"
    return
  fi
  docker run --rm --network host -v "$root/e2e:/e2e:ro" public.ecr.aws/docker/library/node:22-alpine \
    node /e2e/lv-click.mjs "$url" "$cookie" "$@"
}

box_in() { # box number, command...
  number=$1
  shift
  docker exec "$project-box$number" "$@"
}

env_field() { # slug, field
  cp_eval "E2EMoves.env(\"$1\")" | sed -n "s/^ENV .* $2=\([^ ]*\).*/\1/p"
}

# A VM keeps its memory in a move only once its box has said which agent
# disk it booted with, which the box's inventory brings.
wait_disk() { # slug
  i=0
  until [ -n "$(env_field "$1" disk)" ]; do
    i=$((i + 3))
    [ "$i" -lt 120 ] || fail "$1's box never said which agent disk its VM booted with"
    sleep 3
  done
}

wait_env() { # slug, field, value, seconds
  i=0
  until [ "$(env_field "$1" "$2")" = "$3" ]; do
    if [ "$(env_field "$1" move)" = failed ] && [ "$2" != move ]; then
      cp_eval "E2EMoves.env(\"$1\")" >&2
      fail "the move of $1 failed waiting for $2=$3"
    fi
    if [ "$(env_field "$1" observed)" = error ]; then
      cp_eval "E2EMoves.env(\"$1\")" >&2
      cp_eval "E2E.log(\"$1\")" | tail -40 >&2
      fail "$1 errored waiting for $2=$3"
    fi
    i=$((i + 3))
    [ $i -lt "$4" ] || {
      cp_eval "E2EMoves.env(\"$1\")" >&2
      cp_eval "E2EMoves.ops(\"$1\")" | sed -n '/^OP /,$p' >&2
      fail "timed out waiting for $1 $2=$3"
    }
    sleep 3
  done
  echo "ok: $1 $2=$3"
}

# -- build -------------------------------------------------------------------
assets=$work/release-$version
mkdir -p "$assets"
tarball=$assets/foreman_agent-$version-$target.tar.gz

if [ -z "${E2E_GUEST_TAR:-}" ]; then
  say "build the guest image"
  guest/build.sh "$work/guest" >/dev/null
  E2E_GUEST_TAR=$work/guest/foreman-guest-linux-amd64.tar
fi
guest_sha=$(sha256sum "$E2E_GUEST_TAR" | cut -d' ' -f1)

say "release keys"
if [ ! -s "$work/release-keys.env" ]; then
  (cd apps/foreman_agent && $mix foreman_agent.sign --keygen | grep FOREMAN_) > "$work/release-keys.env.new"
  mv "$work/release-keys.env.new" "$work/release-keys.env"
fi
# shellcheck source=/dev/null
. "$work/release-keys.env"

say "build the images"
if [ -z "${E2E_CP_IMAGE:-}" ]; then
  E2E_CP_IMAGE=$project-cp
  docker build -q -f docker/control-plane.Dockerfile -t "$E2E_CP_IMAGE" . >/dev/null
fi
docker build -q -f docker/box.Dockerfile --target box -t "$box_image" . >/dev/null
if [ -n "${E2E_AGENT_TARBALL:-}" ]; then
  cp "$E2E_AGENT_TARBALL" "$tarball"
else
  docker build -q -f docker/box.Dockerfile --target agent-tarball \
    --build-arg "FOREMAN_AGENT_VERSION=$version" \
    --build-arg "FOREMAN_RELEASE_PUBLIC_KEY=$FOREMAN_RELEASE_PUBLIC_KEY" \
    -o "$work/agent" . >/dev/null
  cp "$work/agent/foreman_agent.tar.gz" "$tarball"
fi
if [ -n "${E2E_AGENT_SIG:-}" ]; then
  cp "$E2E_AGENT_SIG" "$tarball.sig"
else
  (cd apps/foreman_agent && FOREMAN_RELEASE_PRIVATE_KEY=$FOREMAN_RELEASE_PRIVATE_KEY $mix foreman_agent.sign "$version" "$target" "$tarball" | tail -1) > "$tarball.sig"
fi
echo "ok: built"

# What an earlier run left.
down() {
  for c in "$project-box1" "$project-box2" "$cp_name" "$git_name"; do docker rm -f "$c" >/dev/null 2>&1 || true; done
  docker network rm "$net" >/dev/null 2>&1 || true
  sudo rm -rf "$work/box1" "$work/box2"
}
down
[ "${1:-}" = --down ] && exit 0

# -- the fixture, the control plane and the git server -------------------------
say "the fixture repo, with a heartbeat"
# A sidecar that prints the guest's boot and clock every second: moving
# with its memory, the boot stays the same, and nothing runs again.
mkdir -p "$work/overlay/.devcontainer"
cp apps/foreman_agent/test/fixtures/repos/hello/.devcontainer/docker-compose.yml "$work/overlay/.devcontainer/docker-compose.yml"
cat >> "$work/overlay/.devcontainer/docker-compose.yml" <<'EOF'
  heartbeat:
    # The app's image again, like the sidecar: ECR Public rate-limits the
    # shared addresses CI runners pull from.
    image: mcr.microsoft.com/devcontainers/base:debian
    command: ["sh", "-c", "while :; do echo \"PROBE beat $$(cat /proc/sys/kernel/random/boot_id) $$(date +%s)\"; sleep 1; done"]
    stop_grace_period: 1s
  ballast:
    # Half the guest's memory in use, as in an environment that's been
    # working a while: saving it to disk has to fit in the VM's limit
    # however much of its memory the guest has touched.
    image: mcr.microsoft.com/devcontainers/base:debian
    shm_size: 1100m
    command: ["sh", "-c", "dd if=/dev/zero of=/dev/shm/fill bs=1M count=1024 status=none; echo \"PROBE ballast $$(du -m /dev/shm/fill | cut -f1)\"; exec sleep infinity"]
    stop_grace_period: 1s
EOF
rm -rf "$work/git"
mkdir -p "$work/git"
e2e/make-git-fixture.sh "$work/git" hello "$work/overlay" >/dev/null

docker network create --subnet "$prefix.0/24" "$net" >/dev/null
# ECR Public limits the shared addresses CI runners pull from; Google's
# Docker Hub mirror has the same image.
busybox=public.ecr.aws/docker/library/busybox:1.37
docker pull -q "$busybox" >/dev/null 2>&1 || {
  docker pull -q mirror.gcr.io/library/busybox:1.37 >/dev/null && docker tag mirror.gcr.io/library/busybox:1.37 "$busybox"
} || fail "couldn't pull busybox for the git server"
docker run -d --name "$git_name" --network "$net" --ip "$git_ip" -v "$work/git:/srv:ro" \
  "$busybox" httpd -f -p 8080 -h /srv >/dev/null

say "start the control plane"
docker volume rm -f "$project-cp-data" >/dev/null 2>&1 || true
docker create --name "$cp_name" --network "$net" --ip "$cp_ip" -p "127.0.0.1:$port:4000" \
  -e FOREMAN_ADMINS=e2e -e SECRET_KEY_BASE="$(openssl rand -base64 48 | tr -d '\n')" \
  -e FOREMAN_ENCRYPTION_KEY="$(openssl rand -base64 32)" \
  -e FOREMAN_AGENT_RELEASE_PUBLIC_KEY="$FOREMAN_RELEASE_PUBLIC_KEY" \
  -e PHX_HOST="$cp_ip" -e PORT=4000 -e FOREMAN_LISTEN_IP=0.0.0.0 \
  -e FOREMAN_BASE_URL="http://$cp_ip:4000" -e FOREMAN_FORCE_SSL=false -e FOREMAN_SECURE_COOKIES=false \
  -e FOREMAN_EXTRA_ORIGINS="$url" -e FOREMAN_GIT_BASE_URL="http://$git_ip:8080" \
  -v "$project-cp-data:/var/lib/foreman" "$E2E_CP_IMAGE" >/dev/null
docker cp e2e/. "$cp_name:/e2e"
docker start "$cp_name" >/dev/null
wait_for "control plane listening" 120 curl -fsS "$url/healthz"

tokens=""
for n in 1 2; do
  t=$(docker exec "$cp_name" env -u PHX_SERVER E2E_ADMIN=e2e E2E_BOX="box$n" /app/bin/foreman eval 'Code.eval_file("/e2e/seed.exs")' 2>/dev/null |
    sed -n 's/^E2E_JOIN_TOKEN=//p')
  [ -n "$t" ] || fail "no join token for box$n"
  tokens="$tokens $t"
done
PATH="$root/e2e/linux/bin:$PATH" E2E_RELEASE_ASSETS="$assets" FOREMAN_CONTAINER="$cp_name" \
  scripts/publish-agent-release.sh "$version" | grep -q "published agent $version for $target" ||
  fail "publish-agent-release.sh"
cookie=$(cp_eval 'E2E.session_cookie()' | sed -n 's/^COOKIE=//p')
[ -n "$cookie" ] || fail "no session cookie"

# -- the boxes -----------------------------------------------------------------
n=0
for token in $tokens; do
  n=$((n + 1))
  ip=$prefix.1$n
  name=$project-box$n
  say "box$n at $ip"
  mkdir -p "$work/box$n/srv" "$work/box$n/e2e"
  cp "$E2E_GUEST_TAR" "$work/box$n/e2e/guest.tar"
  # systemd as PID 1, with this machine's KVM and its own network
  # namespace; the disks on this machine's filesystem, since the
  # container's own can't take Cloud Hypervisor's direct I/O.
  docker run -d --name "$name" --hostname "box$n" --network "$net" --ip "$ip" \
    --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock \
    -v "$work/box$n/srv:/srv/foreman" -v "$work/box$n/e2e:/var/lib/foreman-e2e" \
    "$box_image" >/dev/null
  wait_for "box$n's systemd is up" 120 docker exec "$name" sh -c 'systemctl is-system-running --wait | grep -Eq "running|degraded"'
  # The box's Docker isn't needed, and Landlock's LSM list is read from
  # securityfs, which a container doesn't get by itself. A VM's unit runs
  # in the kvm group, which udev makes on a real box.
  docker exec "$name" sh -c 'systemctl disable --now docker.service docker.socket containerd.service >/dev/null 2>&1 || true
    mountpoint -q /sys/kernel/security || mount -t securityfs securityfs /sys/kernel/security
    getent group kvm >/dev/null || groupadd --system kvm
    mkdir -p /etc/systemd/system/foreman-agent.service.d'
  printf '[Service]\nEnvironment=FOREMAN_ALLOWED_GIT_HOSTS=%s FOREMAN_INSECURE_GIT_HOSTS=%s FOREMAN_GUEST_URL=file:///var/lib/foreman-e2e/guest.tar FOREMAN_GUEST_SHA256=%s FOREMAN_VM_CPUS=2 FOREMAN_VM_MEMORY_MB=2048 FOREMAN_VM_DISK_GB=10 FOREMAN_MOVE_ADDRESS=%s\n' \
    "$git_ip" "$git_ip" "$guest_sha" "$ip" | docker exec -i "$name" tee /etc/systemd/system/foreman-agent.service.d/e2e.conf >/dev/null
  # Its Docker is off, so it has no default bridge to keep off the tailnet.
  # The fixture repo's host is on the boxes' own network, which
  # environments only reach with --allow-lan.
  docker exec "$name" sh -c "curl -fsSL http://$cp_ip:4000/agent/install.sh | sh -s -- --token $token --default-bridge-reaches-tailnet --allow-lan" > "$work/install$n.log" 2>&1 ||
    { cat "$work/install$n.log" >&2; fail "install.sh failed on box$n"; }
  grep -q "foreman: enrolled" "$work/install$n.log" || { cat "$work/install$n.log" >&2; fail "box$n didn't enroll"; }
done

boxes_ready() { [ "$(cp_eval 'E2EMoves.boxes()' | grep -c 'joined=true ready=true')" = 2 ]; }
wait_for "both boxes can run VMs" 180 boxes_ready
cp_eval 'E2EMoves.boxes()' | grep '^BOX'
cp_eval 'E2EMoves.boxes()' | grep '^BOX box1' | grep -q "move=$prefix.11:7311" || fail "box1 doesn't say where it takes moves"
group1=$(cp_eval 'E2EMoves.boxes()' | sed -n 's/^BOX box1 .* group=\([0-9]*\) .*/\1/p')
group2=$(cp_eval 'E2EMoves.boxes()' | sed -n 's/^BOX box2 .* group=\([0-9]*\) .*/\1/p')
if [ -z "$group1" ] || [ "$group1" != "$group2" ]; then
  fail "the boxes aren't one move group ($group1, $group2)"
fi
echo "ok: both boxes are one move group"
box1_id=$(cp_eval 'E2EMoves.boxes()' | sed -n 's/^BOX box1 id=\([^ ]*\) .*/\1/p')
box2_id=$(cp_eval 'E2EMoves.boxes()' | sed -n 's/^BOX box2 id=\([^ ]*\) .*/\1/p')
repo_id=$(cp_eval 'E2E.repo_id()' | sed -n 's/^REPO_ID=//p')

# -- an environment on box1 ------------------------------------------------------
say "create an environment on box1"
lv_click /environments/new submit:create \
  "{\"environment\":{\"repo_id\":\"$repo_id\",\"box_id\":\"$box1_id\"}}" >/dev/null || fail "couldn't create the environment"
slug=hello-1
wait_env "$slug" observed running 900
env_id=$(env_field "$slug" id)

# The heartbeat's latest "<boot id> <clock>", from the environment's logs.
beat() {
  previous=$(cp_eval "E2E.last_logs(\"$slug\")" | sed -n 's/^LAST=//p')
  lv_click "/environments/$env_id" action '{"do":"logs"}' >/dev/null || fail "couldn't ask for the logs"
  cp_eval "E2E.await_logs(\"$slug\", \"$previous\")" > "$work/beat.log"
  sed -n 's/.*PROBE beat //p' "$work/beat.log" | tail -1
}
data_size() { # box number
  box_in "$1" sh -c "du -B1 /srv/foreman/vms/$env_id/data.raw 2>/dev/null | cut -f1"
}

# -- suspended, with its memory ----------------------------------------------------
say "a suspended environment moves with its memory"
read -r boot_before _ <<EOF
$(beat)
EOF
[ -n "$boot_before" ] || fail "no heartbeat"
grep -q "PROBE ballast 1024" "$work/beat.log" || fail "the guest's memory wasn't filled"
sample_memory 1 "$env_id"
lv_click "/environments/$env_id" action '{"do":"suspend"}' >/dev/null || fail "couldn't suspend"
wait_env "$slug" observed suspended 300
wait_disk "$slug"
echo "ok: suspended; the VM peaked at $(memory_peak 1 current) MiB of its $(memory_peak 1 max) MiB limit" \
  "($(memory_peak 1 anon) MiB its own, $(memory_peak 1 file) MiB page cache, $(memory_peak 1 file_dirty) MiB dirty)"
size=$(data_size 1)
lv_click "/environments/$env_id" move "{\"box\":\"$box2_id\"}" >/dev/null || fail "couldn't ask for the move"
wait_env "$slug" box box2 900
wait_env "$slug" move moved 60
[ "$(env_field "$slug" observed)" = suspended ] || fail "it didn't arrive suspended"
[ "$(env_field "$slug" mode)" = suspended ] || fail "it didn't move with its memory"
box_in 1 test ! -e "/srv/foreman/vms/$env_id" || {
  sleep 10
  box_in 1 test ! -e "/srv/foreman/vms/$env_id" || fail "box1 kept its copy"
}
echo "ok: on box2, suspended, and box1's copy is gone"
lv_click "/environments/$env_id" action '{"do":"start"}' >/dev/null || fail "couldn't start it on box2"
wait_env "$slug" observed running 300
cp_eval "E2E.log(\"$slug\", \"start\")" | grep -q "Couldn't resume" && fail "it was booted instead of resumed"
sleep 3
read -r boot_after _ <<EOF
$(beat)
EOF
[ "$boot_after" = "$boot_before" ] || fail "it booted again on box2 ($boot_before, then $boot_after)"
echo "ok: resumed on box2 on the same guest boot, $size bytes of data"
cp_eval "E2EMoves.env(\"$slug\")" | grep -q "preferred=box1" || fail "a move someone asked for changed its preferred box"

# -- Move back, stopped ------------------------------------------------------------
say "Move back, stopped"
lv_click "/environments/$env_id" action '{"do":"stop"}' >/dev/null || fail "couldn't stop it"
wait_env "$slug" observed stopped 300
lv_click "/environments/$env_id" move_back '{}' >/dev/null || fail "couldn't move it back"
wait_env "$slug" box box1 900
[ "$(env_field "$slug" mode)" = cold ] || fail "a stopped environment should move cold"
lv_click "/environments/$env_id" action '{"do":"start"}' >/dev/null || fail "couldn't start it on box1"
wait_env "$slug" observed running 600
echo "ok: back on box1, and it starts there"

# -- running, live -----------------------------------------------------------------
say "a running environment moves live, and keeps running"
wait_disk "$slug"
read -r boot_before _ <<EOF
$(beat)
EOF
lv_click "/environments/$env_id" move "{\"box\":\"$box2_id\"}" >/dev/null || fail "couldn't move it running"
# Its box changes when the move is done, in one transaction.
wait_env "$slug" box box2 900
wait_env "$slug" move moved 60
[ "$(env_field "$slug" mode)" = live ] || fail "a running environment in one move group should move live"
[ "$(env_field "$slug" observed)" = running ] || fail "it didn't arrive running"
sleep 3
read -r boot_after _ <<EOF
$(beat)
EOF
[ "$boot_after" = "$boot_before" ] || fail "it booted again on box2 ($boot_before, then $boot_after)"
pause=$(cp_eval "E2EMoves.bench(\"$slug\")" | sed -n 's/^BENCH //p' | tail -1 |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["result"]["out"].get("pause_ms"))')
echo "ok: running on box2 on the same guest boot; paused ${pause} ms at the switch"

# -- a drain ------------------------------------------------------------------------
say "draining box1 moves it off; ending the drain brings it back"
lv_click "/environments/$env_id" action '{"do":"stop"}' >/dev/null || fail "couldn't stop it"
wait_env "$slug" observed stopped 300
lv_click "/environments/$env_id" move_back '{}' >/dev/null || fail "couldn't move it back"
wait_env "$slug" box box1 900
lv_click "/boxes/$box1_id" drain '{}' >/dev/null || fail "couldn't drain box1"
wait_env "$slug" box box2 900
[ "$(env_field "$slug" return)" = true ] || fail "a drain should mark it to go back"
echo "ok: the drain moved it to box2"
lv_click "/boxes/$box1_id" undrain '{}' >/dev/null || fail "couldn't end the drain"
wait_env "$slug" box box1 900
[ "$(env_field "$slug" return)" = false ] || fail "it's home, but still marked to go back"
echo "ok: back on box1 by itself once the drain ended"

# -- benchmark ------------------------------------------------------------------------
say "how long the moves took"
cp_eval "E2EMoves.bench(\"$slug\")" | sed -n 's/^BENCH //p' > "$work/bench.jsonl"
cat "$work/bench.jsonl"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Moves between two boxes (nested KVM on a CI runner)"
    echo
    echo "Data disk: $size bytes allocated."
    echo
    echo "| Mode | Why | Whole move | Transfer | Paused at the switch | Final disk sync |"
    echo "|---|---|---|---|---|---|"
    python3 -c 'import json, sys
def s(ms):
    return "" if ms is None else "{:.2f} s".format(ms / 1000)
for line in sys.stdin:
    b = json.loads(line)
    out = (b.get("result") or {}).get("out") or {}
    print("| {} | {} | {} | {} | {} | {} |".format(b["mode"], b["reason"], s(b["total_ms"]), s(b.get("transfer_ms")), s(out.get("pause_ms")), s(out.get("final_sync_ms"))))' < "$work/bench.jsonl"
  } >> "$GITHUB_STEP_SUMMARY"
fi

say "PASSED"
