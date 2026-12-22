#!/bin/sh
# Checks the box firewall against a fake tailnet on a throwaway Linux
# host (CI, or a privileged container): a peer in its own network
# namespace, reached over an interface named tailscale0 the way a box on
# the tailnet reaches its peers.
#
#   sudo e2e/firewall/test.sh apps/foreman_agent/priv/firewall/foreman.nft [guest-forward]
#
# Environment VMs are stood in for by network namespaces on veth pairs
# named like their taps (fm-vm<n>), routed and with a /30 each, the way
# foreman-vmctl sets them up. With guest-forward (priv/vm/guest-forward),
# their traffic goes through Docker's FORWARD policy the way the install
# script lets it.
#
# It changes the host's network (an interface, routes, an nftables table
# and Docker networks), so don't run it on a real box or a shared one:
# CI runs it in a privileged docker:dind container.
set -eu

rules=${1:?usage: test.sh <rules.nft> [guest-forward]}
guest_forward=${2:-}
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

box=100.64.0.1    # the box's own tailnet address
peer=100.64.0.2   # another tailnet machine
subnet=10.213.0.2 # behind a subnet route the box accepts
# Statically linked, so its nc also runs on the host.
image=${FWTEST_IMAGE:-busybox:1.37-musl}

failures=0
pass() { echo "ok   $1"; }
fail() { echo "FAIL $1" >&2; failures=$((failures + 1)); }

work=$(mktemp -d)
cleanup() {
  for pid in "$work"/*.pid; do
    [ -e "$pid" ] && kill "$(cat "$pid")" 2>/dev/null
  done
  docker rm -f fwtest-published fwtest-boxsvc >/dev/null 2>&1 || true
  docker network rm fwtest-env fwtest-other >/dev/null 2>&1 || true
  nft delete table inet foreman 2>/dev/null || true
  nft delete table inet foreman_guests 2>/dev/null || true
  for n in 0 1; do
    ip link del "fm-vm$n" 2>/dev/null || true
    ip netns del "fwtest-guest$n" 2>/dev/null || true
  done
  ip link del fwtest-lan0 2>/dev/null || true
  ip netns del fwtest-lan 2>/dev/null || true
  ip link del tailscale0 2>/dev/null || true
  ip netns del fwtest-peer 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
cleanup
work=$(mktemp -d)

# -- the fake tailnet ----------------------------------------------------
ip netns add fwtest-peer
ip link add tailscale0 type veth peer name fwtest-peer0
ip link set fwtest-peer0 netns fwtest-peer
ip addr add "$box/32" dev tailscale0
ip link set tailscale0 up
ip route add 100.64.0.0/10 dev tailscale0 src "$box"
ip route add 10.213.0.0/24 dev tailscale0 src "$box"

peer_ns() { ip netns exec fwtest-peer "$@"; }
peer_ns ip link set lo up
peer_ns ip link set fwtest-peer0 up
peer_ns ip addr add "$peer/32" dev fwtest-peer0
peer_ns ip addr add 100.100.100.100/32 dev fwtest-peer0
peer_ns ip addr add "$subnet/32" dev fwtest-peer0
peer_ns ip route add "$box/32" dev fwtest-peer0

docker pull -q "$image" >/dev/null
nc_bin="$work/busybox"
docker create --name fwtest-bb "$image" >/dev/null
docker cp fwtest-bb:/bin/busybox "$nc_bin" >/dev/null
docker rm fwtest-bb >/dev/null

listen() { # name, netns-or-empty, address, port
  if [ -n "$2" ]; then
    ip netns exec "$2" "$nc_bin" nc -lk -s "$3" -p "$4" -e /bin/true >/dev/null 2>&1 &
  else
    "$nc_bin" nc -lk -s "$3" -p "$4" -e /bin/true >/dev/null 2>&1 &
  fi
  echo $! > "$work/$1.pid"
}
listen peer fwtest-peer "$peer" 8080
listen subnet fwtest-peer "$subnet" 8080
listen dns fwtest-peer 100.100.100.100 53
listen box "" "$box" 8081

# -- the networks ----------------------------------------------------------
docker network create -o com.docker.network.bridge.name=fm-fwtest0001 fwtest-env >/dev/null
docker network create fwtest-other >/dev/null
# Another container's port, published on the box's tailnet address.
docker run -d --name fwtest-published --network fwtest-other -p "$box:8082:8080" "$image" \
  nc -lk -p 8080 -e /bin/true >/dev/null
sleep 1

reach() { # network, address, port
  docker run --rm --network "$1" "$image" nc -z -w 3 "$2" "$3" >/dev/null 2>&1
}

# A Dockerfile's RUN step, on Docker's own builder.
build_reaches() { # address, port
  printf 'FROM %s\nRUN nc -z -w 3 %s %s\n' "$image" "$1" "$2" |
    docker build --no-cache -q - >/dev/null 2>&1
}

expect() { # open|shut, description, command...
  want=$1 what=$2
  shift 2
  if "$@"; then got=open; else got=shut; fi
  if [ "$got" = "$want" ]; then pass "$what"; else fail "$what (got $got)"; fi
}

# Without the rules every path is open: the test can see the hole.
expect open "without the firewall, an environment reaches a tailnet peer" reach fwtest-env "$peer" 8080
expect open "without the firewall, an environment reaches the box's tailnet address" reach fwtest-env "$box" 8081
expect open "without the firewall, an environment reaches a port published there" reach fwtest-env "$box" 8082
expect open "without the firewall, the default bridge reaches a tailnet peer" reach bridge "$peer" 8080
expect open "without the firewall, a build reaches a tailnet peer" build_reaches "$peer" 8080

nft -f "$rules"
nft -f "$rules" # loading again replaces the table

expect shut "an environment can't reach a tailnet peer" reach fwtest-env "$peer" 8080
expect shut "an environment can't reach a subnet route over tailscale0" reach fwtest-env "$subnet" 8080
expect shut "an environment can't reach the box's own tailnet address" reach fwtest-env "$box" 8081
expect shut "an environment can't reach a port published on it" reach fwtest-env "$box" 8082
expect shut "the default bridge can't reach a tailnet peer" reach bridge "$peer" 8080
expect shut "a build can't reach a tailnet peer" build_reaches "$peer" 8080
expect open "an environment can still use MagicDNS" reach fwtest-env 100.100.100.100 53
expect open "other containers on the box still reach the tailnet" reach fwtest-other "$peer" 8080
expect open "other containers still reach the box's tailnet address" reach fwtest-other "$box" 8081
internet() { reach fwtest-env 1.1.1.1 443 || reach fwtest-env 8.8.8.8 443; }
expect open "an environment still reaches the internet" internet
expect open "the default bridge still reaches the internet" sh -c "docker run --rm $image nc -z -w 3 1.1.1.1 443 || docker run --rm $image nc -z -w 3 8.8.8.8 443"

tables() { [ "$(nft list tables | grep -cx 'table inet foreman')" -eq 1 ]; }
expect open "loading the rules again leaves one foreman table" tables

# A box that opts out of filtering the default bridge (the install
# script's --default-bridge-reaches-tailnet) loads the rules without the
# lines marked for it.
sed '/# default-bridge$/d' "$rules" > "$work/opted-out.nft"
nft -f "$work/opted-out.nft"
expect open "opted out, the default bridge reaches a tailnet peer" reach bridge "$peer" 8080
expect shut "opted out, an environment still can't" reach fwtest-env "$peer" 8080

# -- environment VMs ------------------------------------------------------
if [ -n "$guest_forward" ]; then
  command -v bash >/dev/null || { echo "guest firewall checks require bash" >&2; exit 1; }
  # Back to the full rules, and no table for VMs yet: the holes first.
  nft delete table inet foreman_guests
  nft -f "$rules"
  nft delete table inet foreman_guests

  # Two guests, each on a /30 of its own behind a "tap", as foreman-vmctl
  # makes them: guest n is 10.250.0.(4n+2), the box's end 10.250.0.(4n+1).
  for n in 0 1; do
    ns=fwtest-guest$n
    ip netns add "$ns"
    ip link add "fm-vm$n" type veth peer name eth0 netns "$ns"
    ip addr add "10.250.0.$((4 * n + 1))/30" dev "fm-vm$n"
    ip link set "fm-vm$n" up
    ip netns exec "$ns" ip link set lo up
    ip netns exec "$ns" ip addr add "10.250.0.$((4 * n + 2))/30" dev eth0
    ip netns exec "$ns" ip link set eth0 up
    ip netns exec "$ns" ip route add default via "10.250.0.$((4 * n + 1))"
  done
  g0() { ip netns exec fwtest-guest0 "$@"; }
  g0_reach() { g0 "$nc_bin" nc -z -w 3 "$1" "$2" >/dev/null 2>&1; }

  # The box's LAN: a machine on 192.168.77.0/24, in a namespace of its own.
  ip netns add fwtest-lan
  ip link add fwtest-lan0 type veth peer name lan0 netns fwtest-lan
  ip addr add 192.168.77.1/24 dev fwtest-lan0
  ip link set fwtest-lan0 up
  ip netns exec fwtest-lan ip link set lo up
  ip netns exec fwtest-lan ip addr add 192.168.77.2/24 dev lan0
  ip netns exec fwtest-lan ip link set lan0 up
  lan_ip=192.168.77.2
  listen lan fwtest-lan "$lan_ip" 8086
  # Private networks behind a router on the LAN, one in each RFC 1918
  # range, and an address just outside them.
  routed="10.77.0.2 172.16.77.2 172.31.77.2 192.168.88.2"
  outside=172.32.77.2
  for address in $routed $outside; do
    ip netns exec fwtest-lan ip addr add "$address/32" dev lan0
    ip route add "$address/32" via "$lan_ip" dev fwtest-lan0
    listen "routed-$address" fwtest-lan "$address" 8086
  done
  # A resolver on the LAN: DNS over TCP and UDP, and the same server on
  # another UDP port.
  listen landns fwtest-lan "$lan_ip" 53
  echo "fwtest.example 192.0.2.1" > "$work/dnsd.conf"
  for port in 53 5354; do
    ip netns exec fwtest-lan "$nc_bin" dnsd -c "$work/dnsd.conf" -i "$lan_ip" -p "$port" >/dev/null 2>&1 &
    echo $! > "$work/dnsd$port.pid"
  done
  g0_resolves() { # server[:port]
    g0 timeout 5 "$nc_bin" nslookup -type=a fwtest.example "$1" 2>/dev/null | grep -q 192.0.2.1
  }

  # A synthetic link-local service behind the test LAN peer.
  link_local=169.254.77.2
  ip netns exec fwtest-lan ip addr add "$link_local/32" dev lan0
  ip route add "$link_local/32" via "$lan_ip" dev fwtest-lan0
  listen linklocal fwtest-lan "$link_local" 8086
  listen linkdns fwtest-lan "$link_local" 53

  # What the box listens on: the tap's gateway, its other address, and
  # guest 1's server.
  box_ip=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  listen gateway "" 10.250.0.1 8083
  listen boxip "" "$box_ip" 8085
  listen guest1 fwtest-guest1 10.250.0.6 8084
  # A tailnet peer that knows a route to the guests, to try connecting in.
  peer_ns ip route add 10.250.0.0/16 dev fwtest-peer0
  sleep 1

  sh "$guest_forward"
  sh "$guest_forward" # running it again doesn't add the rules twice
  expect open "guest-forward adds its rules once" \
    sh -c "[ \"\$(iptables -S FORWARD | grep -c 'fm-vm+')\" -eq 2 ]"
  expect open "without the VM table, a guest reaches the box on its tap" g0_reach 10.250.0.1 8083
  expect open "without the VM table, a guest reaches another guest" g0_reach 10.250.0.6 8084

  # What a guest is kept from whatever the box's LAN policy is.
  check_isolation() { # policy
    expect shut "$1: a guest can't reach the box on its tap" g0_reach 10.250.0.1 8083
    expect shut "$1: a guest can't reach the box's other addresses" g0_reach "$box_ip" 8085
    expect shut "$1: a guest can't reach the box's own LAN address" g0_reach 192.168.77.1 8088
    expect shut "$1: a guest can't reach another guest" g0_reach 10.250.0.6 8084
    expect shut "$1: a guest can't reach a tailnet peer" g0_reach "$peer" 8080
    expect shut "$1: a guest can't reach a subnet route over tailscale0" g0_reach "$subnet" 8080
    expect shut "$1: a guest can't reach the box's tailnet address" g0_reach "$box" 8081
    expect shut "$1: a guest can't use the box's MagicDNS" g0_reach 100.100.100.100 53
    expect shut "$1: a guest can't reach a link-local service" g0_reach "$link_local" 8086
    expect shut "$1: a guest can't use an unconfigured link-local DNS server" g0_reach "$link_local" 53
    nft add element inet foreman_guests guest_dns "{ $link_local }"
    expect open "$1: a guest can query its link-local resolver" g0_reach "$link_local" 53
    expect shut "$1: DNS permission leaves the resolver's other ports blocked" g0_reach "$link_local" 8086
    nft delete element inet foreman_guests guest_dns "{ $link_local }"
    expect open "$1: a guest reaches the internet" guest_internet
    expect open "$1: a guest reaches an address outside the private ranges" g0_reach "$outside" 8086
    expect open "$1: the box reaches a guest" "$nc_bin" nc -z -w 3 10.250.0.6 8084
    expect shut "$1: a tailnet peer can't connect into a guest" \
      peer_ns "$nc_bin" nc -z -w 3 10.250.0.6 8084
    expect shut "$1: a machine on the LAN can't connect into a guest" \
      ip netns exec fwtest-lan "$nc_bin" nc -z -w 3 10.250.0.6 8084
  }
  guest_internet() { g0_reach 1.1.1.1 443 || g0_reach 8.8.8.8 443; }
  listen boxlan "" 192.168.77.1 8088
  ip netns exec fwtest-lan ip route add 10.250.0.0/16 via 192.168.77.1
  sleep 1
  expect open "without the VM table, a guest reaches the box's LAN address" g0_reach 192.168.77.1 8088
  expect open "the link-local test service is listening" "$nc_bin" nc -z -w 3 "$link_local" 8086
  expect open "the LAN machine is listening" "$nc_bin" nc -z -w 3 "$lan_ip" 8086
  for address in $routed; do
    expect open "the routed private peer $address is listening" "$nc_bin" nc -z -w 3 "$address" 8086
  done

  # With install.sh --allow-lan: the lines for the block left out.
  sed '/# block-lan$/d' "$rules" > "$work/allow-lan.nft"

  # As the install script loads them by default: every line.
  nft -f "$rules"
  check_isolation "by default"
  expect shut "by default, a guest can't reach the box's LAN" g0_reach "$lan_ip" 8086
  for address in $routed; do
    expect shut "by default, a guest can't reach the routed private peer $address" g0_reach "$address" 8086
  done
  expect shut "by default, a guest can't use a LAN resolver it wasn't given (TCP)" g0_reach "$lan_ip" 53
  expect shut "by default, a guest can't use a LAN resolver it wasn't given (UDP)" g0_resolves "$lan_ip"
  nft add element inet foreman_guests guest_dns "{ $lan_ip }"
  expect open "by default, a guest reaches the LAN resolver it was given (TCP)" g0_reach "$lan_ip" 53
  expect open "by default, a guest reaches the LAN resolver it was given (UDP)" g0_resolves "$lan_ip"
  expect shut "by default, that resolver's other TCP ports stay blocked" g0_reach "$lan_ip" 8086
  expect shut "by default, that resolver's other UDP ports stay blocked" g0_resolves "$lan_ip:5354"
  expect shut "by default, the rest of the resolver's network stays blocked" g0_reach 192.168.88.2 8086
  spoofed() {
    g0 ip addr add 10.250.0.6/32 dev eth0
    g0 "$nc_bin" nc -z -w 3 -s 10.250.0.6 1.1.1.1 443 >/dev/null 2>&1
    status=$?
    g0 ip addr del 10.250.0.6/32 dev eth0
    return $status
  }
  expect shut "a guest can't send from another guest's address" spoofed
  # A container on the box with a published port: Docker's DNAT turns a
  # connection to the box into one forwarded to the container.
  docker run -d --name fwtest-boxsvc -p 8087:8080 "$image" nc -lk -p 8080 -e /bin/true >/dev/null
  sleep 1
  boxsvc_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' fwtest-boxsvc)
  check_docker() { # policy
    expect shut "$1: a guest can't reach a port Docker publishes on the box" g0_reach "$box_ip" 8087
    expect shut "$1: a guest can't reach a container on the box's Docker" g0_reach "$boxsvc_ip" 8080
  }
  check_docker "by default"

  nft -f "$work/allow-lan.nft"
  check_isolation "with --allow-lan"
  check_docker "with --allow-lan"
  expect open "with --allow-lan, a guest reaches the box's LAN" g0_reach "$lan_ip" 8086
  for address in $routed; do
    expect open "with --allow-lan, a guest reaches the routed private peer $address" g0_reach "$address" 8086
  done
  expect open "with --allow-lan, a guest can use another UDP service on the LAN" g0_resolves "$lan_ip:5354"
  # Docker's networks, whatever their bridges are named, by subnet: the
  # loader puts them in a set. Newer Docker drops direct routes to its
  # containers itself, so the set is checked with the LAN's subnet, which
  # a guest reaches here.
  nft add element inet foreman_guests docker_nets "{ 192.168.77.0/24 }"
  expect shut "a guest can't reach a subnet in the box's Docker networks" g0_reach "$lan_ip" 8086
  nft -f "$work/allow-lan.nft"
  expect open "a guest reaches it again once it's out of the set" g0_reach "$lan_ip" 8086

  # Whether loading the default rules cuts a connection guest 0 already
  # has: it echoes a line, the rules load, and it tries another.
  check_cut() { # description, address, port
    rm -f "$work/connected" "$work/reloaded"
    # The child shell expands the probe arguments and reads its own echo.
    # shellcheck disable=SC2016
    g0 bash -c 'exec 3<>"/dev/tcp/$2/$3" || exit 2
      echo one >&3 && read -r -t 3 reply <&3 && [ "$reply" = one ] || exit 3
      touch "$1/connected" || exit 4
      while [ ! -f "$1/reloaded" ]; do [ "$SECONDS" -lt 20 ] || exit 4; sleep 0.1; done
      echo two >&3 && read -r -t 3 reply <&3 && exit 0
      exit 42' sh "$work" "$2" "$3" &
    held=$!
    i=0
    while [ ! -f "$work/connected" ] && kill -0 "$held" 2>/dev/null && [ "$i" -lt 100 ]; do
      i=$((i + 1))
      sleep 0.1
    done
    [ -f "$work/connected" ] || { echo "guest could not establish the control connection" >&2; exit 1; }
    nft -f "$rules"
    touch "$work/reloaded"
    rc=0
    wait "$held" || rc=$?
    if [ "$rc" -eq 42 ]; then pass "$1"; else fail "$1 (probe status $rc)"; fi
  }
  ip netns exec fwtest-lan "$nc_bin" nc -lk -s "$lan_ip" -p 8089 -e /bin/cat >/dev/null 2>&1 &
  echo $! > "$work/lanecho.pid"
  "$nc_bin" nc -lk -s 10.250.0.1 -p 8089 -e /bin/cat >/dev/null 2>&1 &
  echo $! > "$work/echo.pid"
  sleep 1
  # A box installed when the LAN was open: running the installer again
  # ends what its guests already have open there.
  check_cut "a guest's open connection to the LAN is cut when the default rules load" "$lan_ip" 8089
  # A connection a guest made while the table was gone (another service
  # flushing the ruleset) is cut once it's back: only replies to the box's
  # own connections come in from a guest.
  nft delete table inet foreman_guests
  check_cut "a guest's connection to the box from while the table was gone is cut when it's back" 10.250.0.1 8089
fi

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed" >&2; exit 1; }
echo "all checks passed"
