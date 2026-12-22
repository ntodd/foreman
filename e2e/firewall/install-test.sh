#!/bin/sh
# Checks the LAN policy install.sh gives a box: private networks blocked
# unless --allow-lan asks for them, on a new box and on one that's
# installed already, and what a re-run remembers. It runs the real script
# against a release made from this checkout, with stand-ins for systemd
# and the download, and reads the policy back from the rules in the
# kernel.
#
#   e2e/firewall/install-test.sh <install.sh> <foreman_agent/priv>
#
# It installs into /etc, /srv, /opt and /var/lib and loads nftables rules,
# so it only runs in a container made for it: CI's privileged docker:dind
# one, which has nftables and iproute2.
set -eu

installer=$(readlink -f "${1:?usage: install-test.sh <install.sh> <foreman_agent/priv>}")
priv=$(readlink -f "${2:?usage: install-test.sh <install.sh> <foreman_agent/priv>}")
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
[ -e /.dockerenv ] || { echo "this installs over the machine it runs on; run it in a throwaway container" >&2; exit 1; }
[ ! -e /etc/foreman-agent ] || { echo "this machine is a Foreman box already" >&2; exit 1; }

failures=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; failures=$((failures + 1)); }
check() { # description, command...
  what=$1
  shift
  if "$@"; then pass "$what"; else fail "$what"; fi
}
not() { ! "$@"; }

settings=/etc/foreman-agent/install.conf
info=/etc/foreman-agent/firewall.info
state=/var/lib/foreman-vmctl
work=$(mktemp -d)
cp /etc/resolv.conf "$work/resolv.conf"
cleanup() {
  cat "$work/resolv.conf" > /etc/resolv.conf
  for table in foreman foreman_guests; do nft delete table inet "$table" 2>/dev/null || true; done
  rm -rf "$work" /etc/foreman-agent /srv/foreman /opt/foreman-agent /var/lib/foreman-agent "$state"
}
trap cleanup EXIT

# -- a release, and stand-ins --------------------------------------------------
release=$work/release/lib/foreman_agent-1.2.3
mkdir -p "$release" "$work/bin"
cp -R "$priv" "$release/priv"
mkdir -p "$release/priv/devcontainer"
: > "$release/priv/devcontainer/updateUID.Dockerfile"
printf '#!/bin/sh\n' > "$release/priv/vm/vm-file"
chmod 0755 "$release/priv/vm/vm-file"
tar -czf "$work/agent.tar.gz" -C "$work/release" .

cat > "$work/bin/curl" <<STUB
#!/bin/sh
while [ \$# -gt 0 ]; do
  case "\$1" in
    -D) headers=\$2; shift 2 ;;
    -o) out=\$2; shift 2 ;;
    *) shift ;;
  esac
done
cp "$work/agent.tar.gz" "\$out"
printf 'x-foreman-version: 1.2.3\nx-foreman-sha256: %s\n' "\$(sha256sum < "\$out" | cut -d' ' -f1)" > "\$headers"
STUB
# Starting the firewall's unit loads the rules, and the agent's enrolls.
cat > "$work/bin/systemctl" <<'STUB'
#!/bin/sh
case "$*" in
  "is-active "*) exit 3 ;;
  "restart foreman-firewall") exec sh /etc/foreman-agent/firewall-load ;;
  "restart foreman-agent") [ -s /var/lib/foreman-agent/identity.json ] || echo '{}' > /var/lib/foreman-agent/identity.json ;;
esac
STUB
for tool in systemd-run systemd-tmpfiles mkfs.ext4; do printf '#!/bin/sh\n' > "$work/bin/$tool"; done
printf '#!/bin/sh\nexit 1\n' > "$work/bin/systemd-detect-virt"
chmod 0755 "$work"/bin/*
# Where the script writes its units, which a container without systemd lacks.
mkdir -p /etc/systemd/system /etc/tmpfiles.d /etc/sysctl.d
id foreman >/dev/null 2>&1 || useradd --system foreman 2>/dev/null || { addgroup -S foreman && adduser -S -G foreman foreman; }
# The box's own resolver is on its LAN, as at home or in an office.
printf 'nameserver 192.168.50.1\n' > /etc/resolv.conf

run() { # installer arguments...
  if ! PATH="$work/bin:$PATH" sh "$installer" --url http://foreman.invalid "$@" > "$work/log" 2>&1; then
    cat "$work/log" >&2
    echo "install.sh $* failed" >&2
    exit 1
  fi
}

# -- the policy in the kernel --------------------------------------------------
lan_chain() { nft list chain inet foreman_guests lan; }
rejects() { lan_chain | grep reject | grep -qF "$1"; }
blocks_lan() {
  for range in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do rejects "$range" || return 1; done
  grep -qx 'block_lan=1' "$info"
}
allows_lan() {
  for range in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do ! rejects "$range" || return 1; done
  grep -qx 'block_lan=0' "$info"
}
# What stays the same in either policy.
isolated() {
  rejects 169.254.0.0/16 && rejects 168.63.129.16 &&
    lan_chain | grep -q '@guest_dns udp dport 53 accept' &&
    lan_chain | grep -q '@guest_dns tcp dport 53 accept' &&
    nft list chain inet foreman_guests from_guest | grep -q '100.64.0.0/10.*reject' &&
    nft list chain inet foreman_guests from_guest | grep -q 'oifname "fm-vm\*".*drop' &&
    nft list chain inet foreman_guests from_guest_to_box | grep -q 'drop'
}
blocked() { check "$1" blocks_lan; check "$1: the rest of the isolation is there" isolated; }
allowed() { check "$1" allows_lan; check "$1: the rest of the isolation is there" isolated; }
says_opened_by_default() { grep -q -- '--allow-lan' "$work/log"; }

# -- a new box -----------------------------------------------------------------
run --token fj_test
blocked "a new box blocks the LAN"
check "a new box isn't told its policy changed" not says_opened_by_default
check "lets guests use the box's own resolver" sh -c \
  "nft list set inet foreman_guests guest_dns | grep -q '192.168.50.1'"
run
blocked "a re-run still blocks it"

# -- opting in -----------------------------------------------------------------
run --allow-lan
allowed "--allow-lan opens the LAN"
run
allowed "a re-run remembers --allow-lan"
run --block-lan
blocked "--block-lan closes it again"
run
blocked "a re-run doesn't go back to the earlier --allow-lan"
run --no-block-lan
allowed "--no-block-lan, the option's old name, still opens it"
run --allow-lan --block-lan
blocked "the last of two options counts"

# -- boxes installed when the LAN was open by default ----------------------------
# The old script wrote BLOCK_LAN=0 whether or not anyone had asked for it.
printf 'BLOCK_LAN=0\nVM_SUBNET=10.99\n' > "$settings"
run
blocked "a re-run on a box that had the old default blocks the LAN"
check "says so, and how to open it" says_opened_by_default
check "and keeps its VM subnet" grep -qx 'POOL=10.99' /etc/foreman-agent/vmctl.conf
run
check "says it once" not says_opened_by_default
printf 'BLOCK_LAN=0\nVM_SUBNET=10.99\n' > "$settings"
run --allow-lan
allowed "a box that had the old default can opt in on the same run"
printf 'BLOCK_LAN=1\nVM_SUBNET=10.250\n' > "$settings"
run
blocked "a re-run keeps an old --block-lan"
check "with nothing to say about it" not says_opened_by_default
rm "$settings"
run
blocked "a re-run on a box with no saved settings blocks the LAN"
for bad in 'ALLOW_LAN=yes' 'ALLOW_LAN=' 'ALLOW_LAN=1 ' 'ALLOW_LAN=1
ALLOW_LAN=0'; do
  printf '%s\nVM_SUBNET=10.250\n' "$bad" > "$settings"
  run
  blocked "settings it can't read ($(printf '%s' "$bad" | tr '\n' ' ')) block the LAN"
done
# An older control plane's script only reads BLOCK_LAN.
check "an older install script would block it too" grep -qx 'BLOCK_LAN=1' "$settings"

# -- the resolvers guests keep using ---------------------------------------------
printf '10.1.1.1,192.168.50.1\n' > "$state/guest-dns"
run
check "a re-run keeps the resolvers the box's VMs were started with" grep -qx '10.1.1.1,192.168.50.1' "$state/guest-dns"
check "and lets them through" sh -c "nft list set inet foreman_guests guest_dns | grep -q '10.1.1.1'"
# A box whose only VMs moved to it has started none, so it has no list.
rm "$state/guest-dns"
run
check "a box with no list gets its own resolvers" grep -qx '192.168.50.1' "$state/guest-dns"
check "and lets those through" sh -c "nft list set inet foreman_guests guest_dns | grep -q '192.168.50.1'"

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed" >&2; exit 1; }
echo "all checks passed"
