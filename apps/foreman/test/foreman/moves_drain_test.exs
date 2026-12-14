defmodule Foreman.MovesDrainTest do
  @moduledoc """
  Draining a box: its environments move to the boxes that suit them best,
  a few at a time, and go back by themselves once it's taken out of the
  drain. Also environments going back to the box they prefer on their own.
  """
  use Foreman.DataCase

  alias Foreman.{Agents, Boxes, Moves, Scope}
  alias Foreman.Environments.Environment
  alias ForemanProtocol.{Command, Event}

  @move %{
    "address" => "100.74.27.50",
    "port" => 7311,
    "cpu" => "AMD Ryzen Threadripper 9980X 64-Cores",
    "cpu_flags" => String.duplicate("a", 64),
    "kernel" => "6.12.118",
    "guest" => String.duplicate("b", 64),
    "pool" => "10.250",
    "agent_disk" => String.duplicate("d", 64)
  }

  setup do
    user = user_fixture()
    admin = Scope.for_user(user_fixture(role: "admin"))
    home = box_fixture(owner_user_id: user.id, name: "home", move: @move)

    spare =
      box_fixture(
        owner_user_id: user.id,
        name: "spare",
        move: %{@move | "address" => "100.74.27.51"}
      )

    for box <- [home, spare], do: register(box)
    %{user: user, admin: admin, home: home, spare: spare}
  end

  defp register(box) do
    test = self()

    spawn_link(fn ->
      Foreman.Agents.register(box.id)
      send(test, {:registered, box.id})
      relay(test, box.id)
    end)

    assert_receive {:registered, _}
  end

  defp relay(test, box_id) do
    receive do
      {:dispatch, cmd} -> send(test, {:dispatch, box_id, cmd})
    end

    relay(test, box_id)
  end

  defp sent(box, type) do
    id = box.id

    receive do
      {:dispatch, ^id, %Command{type: ^type} = cmd} -> cmd
    after
      500 -> flunk("#{box.name} wasn't sent #{type}")
    end
  end

  defp ok(box, cmd, result \\ %{}) do
    {:ok, ev} = Event.new("op.result", %{op_id: cmd.op_id, status: "ok", result: result})
    :ok = Agents.handle_event(box.id, ev)
  end

  defp stopped(ctx, attrs \\ []) do
    environment_fixture(
      [user: ctx.user, box: ctx.home, desired_state: "stopped", observed_state: "stopped"] ++
        attrs
    )
  end

  defp finish(ctx, from, to) do
    move_in = sent(to, "env.move_in")
    ok(from, sent(from, "env.move_out"))
    ok(to, move_in, %{"state" => move_in.payload.mode |> state_after()})
    _done = sent(from, "env.move_done")
    move_in
  end

  defp state_after("cold"), do: "stopped"
  defp state_after(_), do: "suspended"

  test "a drain moves the box's environments off it, a couple at a time", ctx do
    envs = for _ <- 1..3, do: stopped(ctx)
    assert {:ok, box} = Moves.drain(ctx.admin, ctx.home)
    assert box.placement_state == "draining"

    # Two at once; the third once one is done.
    first = sent(ctx.spare, "env.move_in")
    _second = sent(ctx.spare, "env.move_in")
    refute_received {:dispatch, _, %Command{type: "env.move_in"}}

    ok(ctx.home, sent(ctx.home, "env.move_out"))
    ok(ctx.spare, first, %{"state" => "stopped"})
    _third = sent(ctx.spare, "env.move_in")

    moved = Enum.count(envs, &(Repo.reload!(&1).box_id == ctx.spare.id))
    assert moved == 1
  end

  test "what it moves goes back by itself, once the box is taken out of the drain", ctx do
    env = stopped(ctx)
    {:ok, _} = Moves.drain(ctx.admin, ctx.home)
    finish(ctx, ctx.home, ctx.spare)

    env = Repo.reload!(env)
    assert env.box_id == ctx.spare.id
    assert env.return_home
    assert Environment.away?(env)

    {:ok, box} = Moves.undrain(ctx.admin, Boxes.get_box!(ctx.home.id))
    assert box.placement_state == "active"

    move_in = sent(ctx.home, "env.move_in")
    ok(ctx.spare, sent(ctx.spare, "env.move_out"))
    ok(ctx.home, move_in, %{"state" => "stopped"})

    env = Repo.reload!(env)
    assert env.box_id == ctx.home.id
    refute env.return_home
  end

  test "an environment that prefers no box stays where the drain put it", ctx do
    env = stopped(ctx, preferred_box_id: nil)
    {:ok, _} = Moves.drain(ctx.admin, ctx.home)
    finish(ctx, ctx.home, ctx.spare)
    refute Repo.reload!(env).return_home

    {:ok, _} = Moves.undrain(ctx.admin, Boxes.get_box!(ctx.home.id))
    refute_received {:dispatch, _, %Command{type: "env.move_in"}}
  end

  test "an environment no box can take is left, and the drain says why", ctx do
    stopped(ctx)
    {:ok, _} = Boxes.cordon(ctx.admin, ctx.spare)
    {:ok, _} = Moves.drain(ctx.admin, ctx.home)

    refute_received {:dispatch, _, %Command{type: "env.move_in"}}
    [stuck] = Moves.drain_status(Boxes.get_box!(ctx.home.id)).stuck
    assert stuck.reason =~ "No box can take it"
  end

  test "the drain reports how far it's got", ctx do
    stopped(ctx)
    stopped(ctx)
    {:ok, box} = Moves.drain(ctx.admin, ctx.home)
    assert %{left: 2, moving: 2, stuck: []} = Moves.drain_status(box)

    finish(ctx, ctx.home, ctx.spare)
    assert %{left: 1, moving: 1} = Moves.drain_status(Boxes.get_box!(ctx.home.id))
  end

  test "only an admin drains a box", ctx do
    assert {:error, :unauthorized} = Moves.drain(Scope.for_user(ctx.user), ctx.home)
  end

  describe "going back by itself" do
    test "a stopped environment marked to go back does, once its box can have it", ctx do
      env =
        stopped(ctx)
        |> Ecto.Changeset.change(
          box_id: ctx.spare.id,
          preferred_box_id: ctx.home.id,
          return_home: true
        )
        |> Repo.update!()

      :ok = Moves.return_home()
      move_in = sent(ctx.home, "env.move_in")
      ok(ctx.spare, sent(ctx.spare, "env.move_out"))
      ok(ctx.home, move_in, %{"state" => "stopped"})
      assert Repo.reload!(env).box_id == ctx.home.id
    end

    test "one someone moved away stays until someone moves it back", ctx do
      stopped(ctx)
      |> Ecto.Changeset.change(
        box_id: ctx.spare.id,
        preferred_box_id: ctx.home.id,
        return_home: false
      )
      |> Repo.update!()

      :ok = Moves.return_home()
      refute_received {:dispatch, _, %Command{type: "env.move_in"}}
    end

    test "not while its box is cordoned or offline", ctx do
      stopped(ctx)
      |> Ecto.Changeset.change(
        box_id: ctx.spare.id,
        preferred_box_id: ctx.home.id,
        return_home: true
      )
      |> Repo.update!()

      {:ok, _} = Boxes.cordon(ctx.admin, ctx.home)
      :ok = Moves.return_home()
      refute_received {:dispatch, _, %Command{type: "env.move_in"}}
    end

    test "a running one goes live once it's quiet, and waits while it's busy", ctx do
      env =
        environment_fixture(
          user: ctx.user,
          box: ctx.spare,
          preferred_box_id: ctx.home.id,
          desired_state: "running",
          observed_state: "running",
          observed_net_slot: 5,
          observed_agent_disk: String.duplicate("d", 64)
        )
        |> Ecto.Changeset.change(return_home: true)
        |> Repo.update!()

      # Both reports go in at the same second, so the quiet one replaces the
      # busy one in the tracker and the average reads quiet. Leaving `now`
      # to the wall clock keeps both when the second ticks over in between.
      now = System.system_time(:second)
      busy = %{cpu_percent: 180.0, memory_mb: 2048}

      Foreman.Capacity.Tracker.record(
        ctx.spare.id,
        %{at: now, capacity: %{}, environments: %{env.id => busy}},
        now
      )

      :ok = Moves.return_home()
      refute_received {:dispatch, _, %Command{type: "env.move_in"}}

      Foreman.Capacity.Tracker.record(
        ctx.spare.id,
        %{
          at: now,
          capacity: %{},
          environments: %{env.id => %{cpu_percent: 2.0, memory_mb: 2048}}
        },
        now
      )

      :ok = Moves.return_home()
      assert sent(ctx.home, "env.move_in").payload.mode == "live"
    end

    test "the periodic job runs it" do
      assert :ok = Foreman.Jobs.ReturnHome.perform(%Oban.Job{args: %{}})
    end
  end
end
