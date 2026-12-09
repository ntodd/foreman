defmodule ForemanProtocol do
  @moduledoc """
  The contract between the Foreman control plane and its agents.

  Both sides depend on this library, so a message one side builds is
  validated by the same code on the other.
  """

  alias ForemanProtocol.Schema

  # 2: env.secrets.write can `keep` files; the seccomp policy rule.
  # 3: env.create and env.rebuild can carry a user's own `features`;
  # env.rebuild can `pull` (fast-forward the clone) first; the gpu
  # policy rule; the join reports the box's firewall (`firewall`,
  # `firewall_default_bridge`), and box.firewall when it changes.
  # 4: env.start and env.restart can carry `registry_auth`.
  # 5: box.restart reboots the box; box.reboot says whether the agent can
  # (`can_restart`) and which boot it's on (`boot_id`), which the command
  # names.
  # 6: every environment runs in a VM of its own; the join reports whether
  # the box can run them (`vm`), and no longer a compose policy (`policy`);
  # env.suspend, and environments reported suspended; box.prebuild and
  # box.prebuild.delete, and env.create's `prebuild_id`.
  # 7: start and stop carry the assigned limits for legacy VM record migration.
  # 8: the join reports VM defaults and host caps, and inventory carries boot sizes.
  # 9: box.gc reports orphan disk candidates before the control plane authorizes deletion.
  # 10: box.prebuild can carry `compose_env`, for a repo that gives its
  # prebuilds its secrets.
  # 11: environments move between boxes. The join reports where the box
  # takes moves in (`move`) and what a moving VM has to match there;
  # commands that boot a VM carry its `net_slot`.
  # 12: inventory says what's wrong with a container (its exit code, a
  # failing health check, Docker's error, an out-of-memory kill, when it
  # stopped), and why the box couldn't see inside a VM (`reason`).
  # 13: inventory says which address slot each VM holds on the box
  # (`net_slot`), so the control plane knows the ones VMs picked for
  # themselves before it gave slots out.
  # 14: the join reports the SHA-256 of the box's agent disk
  # (`move.agent_disk`), and inventory the one each VM booted with
  # (`agent_disk`). A VM that moves with its memory keeps the agent disk
  # it mounted, so it only goes to a box whose disk has the same bytes.
  @version 14

  # Usually the protocol before this one is accepted too. Protocol 5
  # agents run environments on the box's shared Docker, which protocol 6
  # removed, so they're refused until the install script is run again.
  @oldest 6

  @doc "The protocol version this build speaks."
  def version, do: @version

  @doc "Whether the control plane accepts an agent speaking `version`."
  def compatible?(version) when is_integer(version), do: version in @oldest..@version//1
  def compatible?(_), do: false

  @doc "The oldest protocol the control plane accepts."
  def oldest, do: @oldest

  @join_spec [
    agent_version: {:version, required: true},
    protocol_version: {:integer, required: true},
    hostname: {:string, required: true},
    os: {:string, required: true},
    arch: {:string, required: true},
    # The Foreman feature the agent installs. Agents before it reported
    # this leave it out.
    feature_version: {:version, []},
    in_flight: {{:list, :uuid}, default: []},
    # Whether the box's firewall, which keeps environments off the tailnet
    # as the box, is loaded and the one this agent ships with; and whether
    # it leaves Docker's default bridge, where image builds run, out.
    firewall: {{:enum, ~w(active outdated missing)}, []},
    firewall_block_lan: {:boolean, []},
    firewall_default_bridge: {{:enum, ~w(filtered reaches_tailnet)}, []},
    # Protocol 6. Whether the box can run environment VMs, and why not when
    # it can't; whether they run nested (the box is a VM itself); whether
    # new environments' disks are reflinks or full copies.
    vm:
      {{:object,
        ready: {:boolean, required: true},
        reason: {:text, []},
        nested: {:boolean, default: false},
        default_cpus: {:positive_integer, []},
        default_memory_mb: {:positive_integer, []},
        host_cpus: {:positive_integer, []},
        host_memory_mb: {:positive_integer, []},
        reflink: {:boolean, default: false}}, []},
    # Protocol 11. Where environments moving to this box come in (its
    # tailnet address, absent when it has none), and what a VM moving with
    # its memory needs to match here: the CPU, a digest of its feature
    # flags, the kernel, the guest image and the address pool. Protocol
    # 14: the SHA-256 of the box's agent disk.
    move:
      {{:object,
        address: {:ipv4, []},
        port: {:port, []},
        cpu: {:text, []},
        cpu_flags: {:sha256, []},
        kernel: {:text, []},
        guest: {:sha256, []},
        pool: {:text, []},
        agent_disk: {:sha256, []}}, []}
  ]

  @doc "Validates the payload an agent sends when it joins its topic."
  def cast_join(payload), do: Schema.cast(payload, @join_spec)

  def dump_join(join), do: Schema.dump(join, @join_spec)

  @doc "A random (v4) UUID."
  def uuid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u0::32, u1::16, u2::16, u3::16, u4::48>> = <<a::48, 4::4, b::12, 2::2, c::62>>

    [u0, u1, u2, u3, u4]
    |> Enum.zip([8, 4, 4, 4, 12])
    |> Enum.map_join("-", fn {v, n} ->
      v |> Integer.to_string(16) |> String.pad_leading(n, "0")
    end)
    |> String.downcase()
  end
end
