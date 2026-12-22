# Tailscale

Every environment joins the tailnet as its own node, named after the
environment (`storefront-2`), with Tailscale SSH on. Nothing publishes ports:
you reach `storefront-2:4000` and `ssh vscode@storefront-2` over the tailnet.
The environment's page lists the ports listening in it, with links, as
servers start and stop.

## The OAuth client

Foreman mints a single-use, pre-authorized auth key for each new
environment, and deletes devices when environments are destroyed. It
does both with an OAuth client:

1. Add the tags to `tagOwners` in the policy file first (see
   [ACLs](#acls)). The console only offers tags that already exist.
2. In the admin console: **Trust credentials → Credential → OAuth**.
   (Older consoles had this under Settings → OAuth clients.)
3. Scopes: **Keys → Auth Keys: write** and **Devices → Core: write**.
4. Tags: `tag:foreman-env`, plus any repo tags you'll use (for example
   `tag:staging-access`), on a team deployment one
   `tag:foreman-<login>` per developer, and the deployment's own tag if
   it shares the tailnet with another ([below](#a-tag-per-deployment)).
5. Copy the client ID and secret; the secret is only shown once. Put
   them in the control plane's env file, without quotes (the file is
   read as written, so quotes would be part of the value):

   ```sh
   FOREMAN_TAILSCALE_CLIENT_ID=...
   FOREMAN_TAILSCALE_CLIENT_SECRET=...
   ```

6. Recreate the container with `sudo docker compose -f
   docker/compose.yml up -d --force-recreate`. `docker restart` doesn't
   reread the env file; only a new container does.

To check the client works, ask the API for the tailnet's devices from
inside the container:

```sh
docker exec foreman /app/bin/foreman eval '
  Application.ensure_all_started(:req)
  IO.inspect(Foreman.Tailscale.Client.impl().list_devices(Foreman.Tailscale.creds()))'
```

Environments created before the client was set up aren't on the
tailnet. Rebuild them to join.

Keys are tagged, so the devices they create don't expire. A node's
identity lives in a volume on the environment's own disk, so the key is
only used on the first boot and rebuilds keep the same node.

## The control plane host

`tailscale serve` puts the web UI on `https://<host>.<tailnet>.ts.net`,
but that only helps machines the policy lets reach it. With the default
allow-all policy that's everyone; with a custom one, tag the host and
grant it explicitly, so access doesn't hang on who owns the machine:

```jsonc
"tagOwners": {"tag:foreman": ["autogroup:admin"]},
"grants": [
  {"src": ["autogroup:member"], "dst": ["tag:foreman"], "ip": ["443"]}
]
```

Then tag it, from the host (an admin owns the tag, so this needs no
console visit) or under **Machines → ⋯ → Edit ACL tags**:

```sh
sudo tailscale up --advertise-tags=tag:foreman
```

`tailscale up` wants every setting you'd changed from the default
repeated; if you leave one out, it prints the full command to run
instead.

A tagged machine no longer belongs to your user, so rules built on
`autogroup:self` stop covering it. If you SSH to the host over
Tailscale, grant that too before tagging it. The agent on the same host
reaches the control plane through its own address and needs no rule.

## ACLs

Each environment is a full tailnet node, and anything running in it (an
npm postinstall script, say) can use the network. The policy below lets
people reach environments, and lets environments reach nothing they
aren't granted.

```jsonc
{
  "tagOwners": {
    "tag:foreman-env": ["autogroup:admin"],
    "tag:staging-access": ["autogroup:admin"],
    // Team deployments: one per developer.
    "tag:foreman-alice": ["autogroup:admin"]
  },

  "grants": [
    // Personal: you reach every environment.
    {"src": ["autogroup:member"], "dst": ["tag:foreman-env"], "ip": ["*"]},

    // Team: each developer reaches their own (replace the rule above).
    // {"src": ["alice@example.com"], "dst": ["tag:foreman-alice"], "ip": ["*"]},

    // What a repo tag grants environments, e.g. a staging database.
    {"src": ["tag:staging-access"], "dst": ["tag:staging"], "ip": ["*"]}
  ],

  "ssh": [
    {
      // accept, not check: editors and SSH tools shouldn't be sent to re-authenticate.
      "action": "accept",
      "src": ["autogroup:member"],
      "dst": ["tag:foreman-env"],
      "users": ["autogroup:nonroot"]
    }
  ]
}
```

With no grant whose `src` is `tag:foreman-env`, an environment's own
node can't open connections to your laptops or to each other.

### Boxes on the tailnet

That only covers the environment's own node. Each environment runs in a
VM of its own, and ordinary traffic out of the VM leaves through the box:
the box routes it, and a box on the tailnet routes `100.64.0.0/10` over
its own Tailscale interface. Peers would see the box, and code in any
environment on it would get the box's grants. The personal setup runs
the agent on the control plane's host, which is on the tailnet, so most
personal installs are in this situation.

So the agent's install script adds a firewall to the box, loaded by
`foreman-firewall.service`. Each VM is on a tap of its own, named
`fm-vm<n>`. The firewall's table for them (`inet foreman_guests`)
masquerades what they send out through the box, and:

- nothing from a VM reaches the box itself, on any of its addresses,
  tailnet ones included, apart from replies to the box's own
  connections
- nothing goes from one VM to another
- nothing a VM sends goes to tailnet addresses (`100.64.0.0/10`),
  MagicDNS (`100.100.100.100`) included; VMs get the box's upstream
  resolvers instead, never a loopback or tailnet one, and 1.1.1.1 when
  the box has none of those
- a VM sends only from its own address, and only IPv4
- nothing outside the box starts a connection into a VM

VMs don't reach private networks (RFC 1918 addresses, on the box's LAN
or routed beyond it) or link-local addresses, except for DNS to
configured resolvers. Installing with `--allow-lan` opens the private
networks ([personal.md](personal.md#letting-environments-reach-the-lan)).
With them blocked, an environment's Tailscale can't connect straight to a
laptop's LAN address, so a laptop on the same LAN as the box may reach
its environments through a Tailscale relay, which is slower. `tailscale
ping <environment>` on the laptop says which way it goes.

The other table (`inet foreman`) also rejects anything arriving on an `fm-` interface bound for the tailnet, the box's
own tailnet addresses or `tailscale0` (subnet routes the box accepts).
Environments reach the tailnet through their own node, as before.

On a box that also runs Docker (the personal setup's control plane, say),
`inet foreman` keeps Docker's default bridge off the tailnet too,
MagicDNS aside: that's where `docker run` without `--network` and
image builds on the box itself end up. Environments don't use the box's
Docker. A box whose other containers on the default bridge need the
tailnet can leave that bridge out: install with
`--default-bridge-reaches-tailnet` (and pass it again on a re-run).
Docker and ufw both set iptables' forward policy to drop, so the
firewall also lets the VMs' traffic through there.

The rules assume Tailscale's interface is `tailscale0`, the default, and
treat any interface named `fm-...` as an environment's. A box that
routes everything through an exit node can't run the firewall (the
install script refuses it), and one that starts using an exit node later
cuts its environments off from the internet. Anything that flushes the
whole ruleset (`nft flush ruleset`, or stopping or reloading
`nftables.service` on Debian) removes the tables too, and a timer
(`foreman-firewall-check.timer`) loads them again within 15 seconds. The
agent reports whether the firewall is loaded when it connects and
whenever that changes, and the box's page says so when it isn't, or when its rules differ from the
ones the agent ships with.
Still keep a box's tags to what's needed.

### Moving environments between boxes

Environments move from one box to another over the tailnet: the box an
environment goes to listens on its tailnet address, port 7311
(`FOREMAN_MOVE_PORT`), and the box it's on connects there. Give your
boxes a tag of their own (Flatcar boxes Foreman sets up join as
`tag:foreman-box`) and let them reach each other on that port, and
nothing else:

```json
"tagOwners": {
  "tag:foreman-box": ["autogroup:admin"]
},
"grants": [
  {"src": ["tag:foreman-box"], "dst": ["tag:foreman-box"], "ip": ["tcp:7311"]}
]
```

The box page shows the address it takes moves on, and which boxes it can
move environments to with their memory. Environments can't reach the
port: the box firewall keeps them off the tailnet. Each move also has a
secret of its own, which both boxes have to prove they know before
anything goes across, so another device with access to the port can't
send a box anything. A box without a tailnet address takes no moves.

### Only some of your machines

To keep Foreman and its environments visible only to tagged development
machines (say `tag:dev`), use that tag as the `src` everywhere instead of
`autogroup:member`:

```jsonc
"grants": [
  {"src": ["tag:dev"], "dst": ["tag:foreman"],     "ip": ["443"]},
  {"src": ["tag:dev"], "dst": ["tag:foreman-env"], "ip": ["*"]}
],
"ssh": [
  {"action": "accept", "src": ["tag:dev"], "dst": ["tag:foreman-env"],
   "users": ["autogroup:nonroot"]}
]
```

Check nothing broader also matches, such as a grant with `"dst": ["*"]`;
grants only add access, so one like that lets everyone back in.

## When the host can't be reached

- **"Server Not Found" (no DNS answer) on a tailnet machine:** the policy
  doesn't let that machine reach the host. Peers a node can't reach are
  left out of its netmap, so their names don't resolve at all; it looks
  like DNS, not a blocked port. Add a grant as above. A host whose
  `tailscale status` lists far fewer peers than you have machines is
  the giveaway.
- **Only a few, long-offline peers:** the host may have joined a
  different tailnet. `tailscale switch --list` shows which one;
  `sudo tailscale login` adds the right one. Then update `PHX_HOST` and
  recreate the container.
- **A box shows as offline but is running,** and `journalctl -u
  foreman-agent` on it repeats `nxdomain`: something on the box, usually
  its DHCP client, replaced Tailscale's `/etc/resolv.conf`, so the agent
  can't look up the control plane. See [Keep Tailscale's DNS on the
  box](personal.md#keep-tailscales-dns-on-the-box).
- **DNS over HTTPS in the browser** (Firefox's is on in some regions)
  bypasses MagicDNS. Turn it off, or add `ts.net` as an exception.
- From the host, `curl -sS -o /dev/null -w '%{http_code}\n'
  https://<host>.<tailnet>.ts.net/healthz` should print `200`. If it
  does, serve and the certificate are fine and the problem is the client
  side.

## Notes

- **HTTPS:** a plain-HTTP tailnet name isn't a secure context, so secure
  cookies, WebAuthn, the clipboard API and service workers won't work.
  A repo that needs them runs `tailscale serve` (in a lifecycle command)
  to get `https://storefront-2.tail1234.ts.net`. Those names land in public
  certificate transparency logs; keep them bland.
- **Userspace networking:** Tailscale runs without a TUN device or
  `NET_ADMIN`, and doesn't change the container's routes, firewall or
  DNS (compose service names resolve as usual, and the VM's resolvers
  answer the rest; MagicDNS names resolve only for connections through
  the proxy). Everything you connect
  into works normally: Tailscale SSH, an environment's ports, `tailscale
  serve`. Connections an environment makes out to other tailnet machines
  go through the proxy on `127.0.0.2:1055`; a repo that needs that sets
  `ALL_PROXY=socks5h://127.0.0.2:1055` (or
  `HTTP_PROXY=http://127.0.0.2:1055`) on its devcontainer service.
- **Localhost is on the tailnet:** Tailscale delivers tailnet
  connections to `127.0.0.1`, so a server bound only to localhost in an
  environment (a dev server, a debugger port) is reachable by anyone the
  ACL lets reach the environment, and sees them as 127.0.0.1. Keep
  `tag:foreman-env` reachable only by the people who own those
  environments.
- **Cleanup:** the agent reports the node each environment joined as,
  and destroying the environment deletes that device and no other. An
  hourly job retries deletes that failed. Every delete needs
  `tag:foreman-env` and the environment's hostname, so laptops or CI
  machines sharing a repo tag are safe. Tagged devices count against
  the plan.
- **Another deployment on the same tailnet** (a test box beside your
  main one, say) can have environments with the same names, so Foreman
  never deletes a device just because its name matches. Devices it has
  no record of (environments from before the agent reported nodes, or a
  create that joined and then failed) stay until you delete them in the
  admin console, unless you give each deployment its own tag; see
  below.

### A tag per deployment

Set `FOREMAN_TAILSCALE_DEPLOYMENT_TAG` to a tag only this deployment
uses, for example `tag:foreman-dev`, and every environment it creates
carries it. Foreman then also removes devices it has no record of, but
only ones with that tag that don't belong to a live environment, and it
never deletes or renames a device without the tag. That matters
because the node ID comes from inside the repo's container: without a
deployment tag, a repo could report the ID of another deployment's
environment with the same name and have it deleted when its own is
destroyed. Add
the tag to `tagOwners` and to the OAuth client's tags first: an auth key
with a tag the client doesn't own fails every create. Environments made
before you set it don't have the tag until they're recreated.
- **Without Tailscale configured,** environments still build and run,
  and the feature skips Tailscale, but nothing can reach them: each is
  in a VM whose only way in is its tailnet node.
