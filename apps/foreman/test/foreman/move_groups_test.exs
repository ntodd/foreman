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
    "pool" => "10.250"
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

    test "another CPU, kernel, guest image or pool is another group" do
      a = box(@move)

      for {key, value} <- [
            {"cpu", "Intel(R) Core(TM) i7-12700"},
            {"cpu_flags", String.duplicate("f", 64)},
            {"kernel", "6.8.0-60-generic"},
            {"guest", String.duplicate("e", 64)},
            {"pool", "10.251"}
          ] do
        b = box(Map.put(@move, key, value))
        refute Boxes.move_group(a) == Boxes.move_group(b), key
        assert Boxes.move_kind(a, b) == :cold, key
      end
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
end
