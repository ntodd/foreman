defmodule Foreman.MoveGroupsTest do
  @moduledoc """
  What boxes say about moves (protocol 11), which boxes a VM can move
  between with its memory, and the address slots that keep a VM's address
  the same on every box.
  """
  use Foreman.DataCase

  alias Foreman.{Boxes, Environments, Scope}
  alias Foreman.Environments.NetSlots
  alias ForemanProtocol.Command

  @move %{
    "address" => "100.74.27.50",
    "port" => 7311,
    "cpu" => "AMD Ryzen Threadripper 9980X 64-Cores",
    "cpu_flags" => String.duplicate("a", 64),
    "kernel" => "6.12.118+deb13-amd64",
    "guest" => String.duplicate("b", 64),
    "pool" => "10.250",
    "agent_disk" => String.duplicate("d", 64)
  }

  defp box(move, attrs \\ []),
    do: box_fixture(Keyword.merge([move: move, protocol_version: 11], attrs))

  describe "move groups" do
    test "boxes that agree on CPU, kernel, guest, pool and agent are one group" do
      a = box(@move)
      b = box(%{@move | "address" => "100.74.27.51"})
      assert Boxes.move_group(a) == Boxes.move_group(b)
      assert Boxes.move_kind(a, b) == :live
    end

    test "another CPU, kernel, guest image, pool or agent disk is another group" do
      a = box(@move)

      for {key, value} <- [
            {"cpu", "Intel(R) Core(TM) i7-12700"},
            {"cpu_flags", String.duplicate("f", 64)},
            {"kernel", "6.8.0-60-generic"},
            {"guest", String.duplicate("e", 64)},
            {"pool", "10.251"},
            # The same release, made into a disk on a box with another e2fsprogs.
            {"agent_disk", String.duplicate("9", 64)}
          ] do
        b = box(Map.put(@move, key, value))
        refute Boxes.move_group(a) == Boxes.move_group(b), key
        assert Boxes.move_kind(a, b) == :cold, key
      end
    end

    # Protocol 14. A box that doesn't say made its agent disk its own way:
    # a VM moving with its memory there would find another filesystem
    # under the one it has cached.
    test "a box that doesn't say its agent disk is in no group" do
      a = box(@move)
      b = box(Map.delete(@move, "agent_disk"))
      assert Boxes.move_group(b) == nil
      assert Boxes.move_kind(a, b) == :cold
      assert Boxes.move_kind(b, a) == :cold
    end

    test "so is another agent release" do
      a = box(@move)
      b = box(@move) |> Ecto.Changeset.change(agent_version: "0.2.0") |> Repo.update!()
      assert Boxes.move_kind(a, b) == :cold
    end

    test "a box that says nothing about moves can't take one" do
      a = box(@move)
      quiet = box_fixture(protocol_version: 9)
      assert Boxes.move_group(quiet) == nil
      assert Boxes.move_kind(a, quiet) == nil
      assert Boxes.move_kind(quiet, a) == :cold
    end

    test "nor one with no address for moves" do
      a = box(@move)
      b = box(Map.drop(@move, ["address", "port"]))
      assert Boxes.move_address(b) == nil
      assert Boxes.move_kind(a, b) == nil
      assert Boxes.move_address(a) == "100.74.27.50:7311"
    end

    test "the join records it" do
      box = box_fixture()

      Boxes.agent_joined(box, %{
        agent_version: "0.1.0",
        protocol_version: 11,
        hostname: "box",
        os: "linux",
        arch: "linux-amd64",
        move: %{address: "100.74.27.50", port: 7311, cpu: "x"}
      })

      assert Boxes.get_box!(box.id).move == %{
               "address" => "100.74.27.50",
               "port" => 7311,
               "cpu" => "x"
             }
    end
  end

  describe "address slots" do
    setup do
      user = user_fixture()
      %{user: user, scope: Scope.for_user(user), repo: repo_fixture()}
    end

    defp online(box) do
      {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
      box
    end

    test "a new environment gets the lowest slot no live one has, on any box", ctx do
      a = online(box(@move, owner_user_id: ctx.user.id))
      b = online(box(@move, owner_user_id: ctx.user.id))

      {:ok, one} =
        Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => a.id})

      {:ok, two} =
        Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => b.id})

      assert {one.net_slot, two.net_slot} == {0, 1}

      Environments.update_env!(Repo.reload!(one), %{destroyed_at: DateTime.utc_now()})

      {:ok, three} =
        Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => a.id})

      assert three.net_slot == 0
    end

    test "commands that boot a VM name it, to agents that take one", ctx do
      box = online(box(@move, owner_user_id: ctx.user.id))

      {:ok, env} =
        Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => box.id})

      assert_receive {:dispatch, %Command{type: "env.create", payload: %{net_slot: slot}}}
      assert slot == env.net_slot
    end

    test "not to an older agent, which picks its own", ctx do
      box = online(box_fixture(owner_user_id: ctx.user.id, protocol_version: 9))

      {:ok, _env} =
        Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => box.id})

      assert_receive {:dispatch, %Command{type: "env.create", payload: payload}}
      refute Map.has_key?(payload, :net_slot)
    end

    test "an environment from before slots gets one when it next boots", ctx do
      box = online(box(@move, owner_user_id: ctx.user.id))

      env =
        environment_fixture(
          user: ctx.user,
          box: box,
          desired_state: "stopped",
          observed_state: "stopped"
        )

      assert env.net_slot == nil
      {:ok, _} = Environments.start(ctx.scope, Environments.get!(env.id))
      assert_receive {:dispatch, %Command{type: "env.secrets.write"}}
      Environments.Server.kick(env.id)

      Foreman.Operations.Operation
      |> Repo.all()
      |> Enum.filter(&(&1.action == "secrets_write"))
      |> Enum.each(&Foreman.Operations.mark(&1, "succeeded", finished_at: DateTime.utc_now()))

      Environments.Server.kick(env.id)
      assert_receive {:dispatch, %Command{type: "env.start", payload: %{net_slot: slot}}}
      assert Repo.reload!(env).net_slot == slot
    end

    test "ensure/1 hands out the next free slot, and keeps one it has" do
      env = environment_fixture()
      env = NetSlots.ensure!(env)
      assert is_integer(env.net_slot)
      assert NetSlots.ensure!(env).net_slot == env.net_slot
    end
  end

  # Protocol 13: VMs started before 0.9.0 picked their own slot on their
  # box, so the box's word is what counts.
  describe "the slot a box says a VM holds" do
    setup do
      user = user_fixture()
      %{user: user, box: box(@move, owner_user_id: user.id, protocol_version: 13)}
    end

    defp held(env, slot, state \\ "running") do
      entry = %{env_id: env.id, slug: env.slug, state: state, containers: []}
      entry = if slot, do: Map.put(entry, :net_slot, slot), else: entry
      entry
    end

    defp report(box, entries), do: :ok = Environments.reconcile_inventory(box.id, entries)

    test "is recorded, and an environment without a slot takes it", ctx do
      env = environment_fixture(user: ctx.user, box: ctx.box)
      report(ctx.box, [held(env, 4)])
      assert %{observed_net_slot: 4, net_slot: 4} = Repo.reload!(env)
    end

    test "replaces a slot the environment was given but its VM isn't on", ctx do
      env = environment_fixture(user: ctx.user, box: ctx.box, net_slot: 0)
      report(ctx.box, [held(env, 1)])
      assert %{observed_net_slot: 1, net_slot: 1} = Repo.reload!(env)
    end

    test "isn't taken from another environment that has it", ctx do
      other = environment_fixture(user: ctx.user, net_slot: 4)
      env = environment_fixture(user: ctx.user, box: ctx.box)
      report(ctx.box, [held(env, 4)])
      assert %{observed_net_slot: 4, net_slot: nil} = Repo.reload!(env)
      assert Repo.reload!(other).net_slot == 4
    end

    test "is forgotten when the box says the VM holds none", ctx do
      env = environment_fixture(user: ctx.user, box: ctx.box, net_slot: 4, observed_net_slot: 4)
      report(ctx.box, [held(env, nil, "stopped")])
      assert %{observed_net_slot: nil, net_slot: 4} = Repo.reload!(env)
    end

    test "is left alone by a box too old to say", ctx do
      old = box(@move, owner_user_id: ctx.user.id, protocol_version: 12)
      env = environment_fixture(user: ctx.user, box: old, observed_net_slot: 2)
      report(old, [held(env, nil)])
      assert %{observed_net_slot: 2, net_slot: nil} = Repo.reload!(env)
    end

    test "is never handed to another environment", ctx do
      environment_fixture(user: ctx.user, observed_net_slot: 0)
      environment_fixture(user: ctx.user, net_slot: 1)
      assert NetSlots.next_free() == 2
    end

    test "is the one an environment without a slot gets when it boots, if it's free", ctx do
      env = environment_fixture(user: ctx.user, box: ctx.box, observed_net_slot: 5)
      assert NetSlots.ensure!(env).net_slot == 5
    end

    test "isn't, when another environment has it; it gets a free one instead", ctx do
      environment_fixture(user: ctx.user, net_slot: 0)
      env = environment_fixture(user: ctx.user, box: ctx.box, observed_net_slot: 0)
      assert NetSlots.ensure!(env).net_slot == 1
    end
  end

  # Protocol 14: the agent disk a VM booted with, which a box it moves to
  # with its memory has to have, byte for byte.
  describe "the agent disk a box says a VM booted with" do
    setup do
      user = user_fixture()
      %{user: user, box: box(@move, owner_user_id: user.id, protocol_version: 14)}
    end

    defp booted(env, digest, state \\ "running") do
      entry = %{env_id: env.id, slug: env.slug, state: state, containers: []}
      if digest, do: Map.put(entry, :agent_disk, digest), else: entry
    end

    defp inventory(box, entries), do: :ok = Environments.reconcile_inventory(box.id, entries)

    test "is recorded", ctx do
      env = environment_fixture(user: ctx.user, box: ctx.box)
      inventory(ctx.box, [booted(env, String.duplicate("d", 64))])
      assert Repo.reload!(env).observed_agent_disk == String.duplicate("d", 64)
    end

    test "is forgotten when the box says none, as for a stopped VM", ctx do
      env =
        environment_fixture(
          user: ctx.user,
          box: ctx.box,
          observed_agent_disk: String.duplicate("d", 64)
        )

      inventory(ctx.box, [booted(env, nil, "stopped")])
      assert Repo.reload!(env).observed_agent_disk == nil
    end

    # A report that leaves the VM out (its box timed out asking it), or
    # couldn't see into it, says nothing about the disk it booted with.
    test "is kept when the box's report leaves the VM out", ctx do
      env =
        environment_fixture(
          user: ctx.user,
          box: ctx.box,
          observed_agent_disk: String.duplicate("d", 64)
        )

      inventory(ctx.box, [])
      assert Repo.reload!(env).observed_agent_disk == String.duplicate("d", 64)
    end

    test "is kept when the box couldn't see into the VM", ctx do
      env =
        environment_fixture(
          user: ctx.user,
          box: ctx.box,
          observed_agent_disk: String.duplicate("d", 64)
        )

      inventory(ctx.box, [booted(env, nil, "partial")])
      assert Repo.reload!(env).observed_agent_disk == String.duplicate("d", 64)
    end

    # A move's commit changes the environment's box in one transaction; a
    # report from the box it left, read before that and written after,
    # says nothing about its VM now.
    test "isn't changed by a report from a box the environment has left", ctx do
      other = box(@move, owner_user_id: ctx.user.id, protocol_version: 14)
      env = environment_fixture(user: ctx.user, box: ctx.box)
      Environments.observe_agent_disk(env, booted(env, String.duplicate("d", 64)))
      stale = Repo.reload!(env)

      stale |> Ecto.Changeset.change(box_id: other.id) |> Repo.update!()
      Environments.observe_agent_disk(stale, booted(env, nil, "stopped"))
      assert Repo.reload!(env).observed_agent_disk == String.duplicate("d", 64)
    end

    test "is forgotten by a box too old to say", ctx do
      old = box(@move, owner_user_id: ctx.user.id, protocol_version: 13)

      env =
        environment_fixture(
          user: ctx.user,
          box: old,
          observed_agent_disk: String.duplicate("d", 64)
        )

      inventory(old, [booted(env, nil)])
      assert Repo.reload!(env).observed_agent_disk == nil
    end
  end
end
