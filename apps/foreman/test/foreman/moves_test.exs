defmodule Foreman.MovesTest do
  @moduledoc """
  Moving an environment to another box: the box it goes to gets ready
  (env.move_in), the box it's on sends it (env.move_out), and once both
  have answered the environment is on its new box and the old one deletes
  its copy (env.move_done). If either fails, it stays where it was.
  """
  use Foreman.DataCase

  alias Foreman.{Agents, Boxes, Environments, Moves, Operations, Scope}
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
    from = box_fixture(owner_user_id: user.id, name: "from", move: @move)

    to =
      box_fixture(
        owner_user_id: user.id,
        name: "to",
        move: %{@move | "address" => "100.74.27.51"}
      )

    # Both boxes are this process: commands for either arrive here, told
    # apart by the box they're for.
    for box <- [from, to], do: register(box)

    env =
      environment_fixture(
        user: user,
        box: from,
        desired_state: "stopped",
        observed_state: "stopped"
      )

    %{user: user, scope: Scope.for_user(user), from: from, to: to, env: env}
  end

  defp register(box) do
    test = self()

    pid =
      spawn_link(fn ->
        Foreman.Agents.register(box.id)
        send(test, {:registered, box.id})
        relay(test, box.id)
      end)

    assert_receive {:registered, _}
    pid
  end

  defp relay(test, box_id) do
    receive do
      {:dispatch, cmd} -> send(test, {:dispatch, box_id, cmd})
      :stop -> exit(:normal)
    end

    relay(test, box_id)
  end

  defp offline(box) do
    [{pid, _}] = Registry.lookup(Foreman.Registry, {:agent, box.id})
    Process.unlink(pid)
    Process.exit(pid, :kill)
    Process.sleep(20)
  end

  defp sent(box, type) do
    id = box.id

    receive do
      {:dispatch, ^id, %Command{type: ^type} = cmd} -> cmd
    after
      500 -> flunk("#{box.name} wasn't sent #{type}")
    end
  end

  defp report(box, cmd, payload) do
    {:ok, ev} = Event.new("op.result", Map.put(payload, :op_id, cmd.op_id))
    :ok = Agents.handle_event(box.id, ev)
  end

  defp ok(box, cmd, result \\ %{}), do: report(box, cmd, %{status: "ok", result: result})

  describe "a stopped environment" do
    test "moves cold: the other box gets ready, this one sends it", ctx do
      assert {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "cold"

      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")

      assert move_in.payload.mode == "cold"
      assert move_in.payload.move_id == move.id
      assert move_in.payload.from == "from"
      assert move_out.payload.to == "100.74.27.51:7311"
      assert move_out.payload.token == move_in.payload.token
      assert byte_size(Base.decode64!(move_out.payload.token)) == 32

      env = Repo.reload!(ctx.env)
      assert env.observed_state == "moving"
      assert env.box_id == ctx.from.id
    end

    test "once both have answered, it's on the other box, and the old copy goes", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")

      ok(ctx.from, move_out, %{"sent" => true})
      assert Repo.reload!(ctx.env).box_id == ctx.from.id

      ok(ctx.to, move_in, %{"state" => "stopped"})

      env = Repo.reload!(ctx.env)
      assert env.box_id == ctx.to.id
      assert env.observed_state == "stopped"
      assert Moves.get!(move.id).state == "moved"

      done = sent(ctx.from, "env.move_done")
      assert done.payload == %{env_id: env.id, move_id: move.id, outcome: "moved"}
    end

    test "the answers can come in either order", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")

      ok(ctx.to, move_in, %{"state" => "stopped"})
      assert Repo.reload!(ctx.env).box_id == ctx.from.id
      ok(ctx.from, move_out)
      assert Repo.reload!(ctx.env).box_id == ctx.to.id
    end

    # Each box's answer comes in on its own connection, so the two can be
    # handled at the same moment.
    test "answers that come in at once still finish the move", ctx do
      for _ <- 1..8 do
        env = environment_fixture(user: ctx.user, box: ctx.from, desired_state: "stopped")
        env = Repo.update!(Ecto.Changeset.change(env, observed_state: "stopped"))
        {:ok, move} = Moves.start(ctx.scope, env, ctx.to)
        move_in = sent(ctx.to, "env.move_in")
        move_out = sent(ctx.from, "env.move_out")

        [
          Task.async(fn -> ok(ctx.to, move_in, %{"state" => "stopped"}) end),
          Task.async(fn -> ok(ctx.from, move_out) end)
        ]
        |> Task.await_many()

        assert Moves.get!(move.id).state == "moved"
        assert Repo.reload!(env).box_id == ctx.to.id
        sent(ctx.from, "env.move_done")
      end
    end

    test "a failure leaves it where it was, and both boxes are told", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")

      report(ctx.from, move_out, %{status: "error", error: "couldn't reach to"})

      env = Repo.reload!(ctx.env)
      assert env.box_id == ctx.from.id
      assert env.observed_state == "stopped"
      assert env.status_message =~ "couldn't reach to"
      assert %{state: "failed", error: "couldn't reach to"} = Moves.get!(move.id)

      assert sent(ctx.to, "env.move_done").payload.outcome == "aborted"
      assert sent(ctx.from, "env.move_done").payload.outcome == "aborted"

      # The other answer, late, changes nothing.
      ok(ctx.to, move_in, %{"state" => "stopped"})
      assert Repo.reload!(ctx.env).box_id == ctx.from.id
    end

    test "what's asked of it meanwhile waits for the move", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")

      {:ok, _} = Environments.start(ctx.scope, Environments.get!(ctx.env.id))
      refute_received {:dispatch, _, %Command{type: "env.secrets.write"}}

      ok(ctx.from, move_out)
      ok(ctx.to, move_in, %{"state" => "stopped"})

      # Now it goes, to the box it's on.
      assert sent(ctx.to, "env.secrets.write")
    end

    test "the box it left, offline when it moved, deletes its copy when it's back", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")
      move_out = sent(ctx.from, "env.move_out")
      ok(ctx.from, move_out)
      offline(ctx.from)
      ok(ctx.to, move_in, %{"state" => "stopped"})
      assert Moves.get!(move.id).cleaned_up_at == nil

      register(ctx.from)
      :ok = Agents.agent_connected(Boxes.get_box!(ctx.from.id))
      done = sent(ctx.from, "env.move_done")
      assert done.payload.outcome == "moved"

      ok(ctx.from, done)
      assert Moves.get!(move.id).cleaned_up_at
    end

    test "commands are sent again to a box that reconnects mid-move", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
      first = sent(ctx.from, "env.move_out")
      _ = sent(ctx.to, "env.move_in")

      :ok = Agents.agent_connected(Boxes.get_box!(ctx.from.id))
      again = sent(ctx.from, "env.move_out")
      assert again.op_id == first.op_id
      assert again.payload.token == first.payload.token
    end

    test "its inventory on either box doesn't start or stop it mid-move", ctx do
      env =
        ctx.env
        |> Ecto.Changeset.change(desired_state: "running")
        |> Repo.update!()

      {:ok, _} = Moves.start(ctx.scope, env, ctx.to)
      _ = sent(ctx.to, "env.move_in")
      _ = sent(ctx.from, "env.move_out")

      Environments.reconcile_inventory(ctx.from.id, [
        %{env_id: env.id, slug: env.slug, state: "stopped"}
      ])

      refute_received {:dispatch, _, %Command{type: "env.start"}}
      refute_received {:dispatch, _, %Command{type: "env.secrets.write"}}
      assert Repo.reload!(env).observed_state == "moving"
    end
  end

  describe "a suspended environment" do
    setup ctx do
      env =
        ctx.env
        |> Ecto.Changeset.change(
          desired_state: "suspended",
          observed_state: "suspended",
          vm_size: %{"cpus" => 2, "memory_mb" => 4096},
          observed_net_slot: 3,
          observed_agent_disk: String.duplicate("d", 64)
        )
        |> Repo.update!()

      %{env: env}
    end

    test "keeps its memory on the slot its VM holds, which becomes its own", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "suspended"
      assert sent(ctx.to, "env.move_in").payload.net_slot == 3
      assert Repo.reload!(ctx.env).net_slot == 3
    end

    test "moves cold when another environment on the other box holds its slot", ctx do
      there = environment_fixture(user: ctx.user, box: ctx.to, observed_net_slot: 3)
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "cold"
      assert {:cold, why} = Moves.kind(Repo.reload!(ctx.env) |> Repo.preload(:box), ctx.to)
      assert why =~ there.slug
    end

    test "moves cold when its VM booted with another agent disk than the other box has", ctx do
      ctx.env
      |> Ecto.Changeset.change(observed_agent_disk: String.duplicate("9", 64))
      |> Repo.update!()

      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "cold"
    end

    test "moves with its saved memory to a box in its move group", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "suspended"
      move_in = sent(ctx.to, "env.move_in")
      assert move_in.payload.limits == %{cpus: 2, memory_mb: 4096}

      ok(ctx.from, sent(ctx.from, "env.move_out"))
      ok(ctx.to, move_in, %{"state" => "suspended"})
      assert %{observed_state: "suspended", box_id: id} = Repo.reload!(ctx.env)
      assert id == ctx.to.id
    end

    test "to any other box it moves cold, leaving its memory behind", ctx do
      other =
        box_fixture(
          owner_user_id: ctx.user.id,
          name: "intel",
          move: %{@move | "cpu" => "Intel", "address" => "100.74.27.52"}
        )

      register(other)
      {:ok, move} = Moves.start(ctx.scope, ctx.env, other)
      assert move.mode == "cold"
    end
  end

  describe "a running environment" do
    setup ctx do
      env =
        ctx.env
        |> Ecto.Changeset.change(desired_state: "running", observed_state: "running")
        |> Repo.update!()

      other =
        box_fixture(
          owner_user_id: ctx.user.id,
          name: "intel",
          move: %{@move | "cpu" => "Intel", "address" => "100.74.27.52"}
        )

      register(other)
      %{env: env, other: other}
    end

    test "moving cold, stops first, moves, and starts again on the other box", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.other)
      assert {move.mode, move.state, move.start_after} == {"cold", "stopping", true}

      stop = sent(ctx.from, "env.stop")
      refute_received {:dispatch, _, %Command{type: "env.move_out"}}
      ok(ctx.from, stop)

      move_in = sent(ctx.other, "env.move_in")
      ok(ctx.from, sent(ctx.from, "env.move_out"))
      ok(ctx.other, move_in, %{"state" => "stopped"})

      env = Repo.reload!(ctx.env)
      assert env.box_id == ctx.other.id
      assert env.desired_state == "running"
      assert sent(ctx.other, "env.secrets.write")
    end

    test "a stop that fails calls the move off", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.other)
      stop = sent(ctx.from, "env.stop")
      report(ctx.from, stop, %{status: "error", error: "stuck"})

      assert Moves.get!(move.id).state == "failed"
      refute_received {:dispatch, _, %Command{type: "env.move_in"}}
    end
  end

  describe "a running environment in the same move group" do
    setup ctx do
      env =
        ctx.env
        |> Ecto.Changeset.change(
          desired_state: "running",
          observed_state: "running",
          vm_size: %{"cpus" => 2, "memory_mb" => 4096},
          observed_net_slot: 3,
          observed_agent_disk: String.duplicate("d", 64)
        )
        |> Repo.update!()

      %{env: env}
    end

    defp kind(env, to), do: Moves.kind(Repo.preload(Repo.reload!(env), :box), to)

    test "moves live on the slot its VM holds", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "live"
      assert sent(ctx.to, "env.move_in").payload.net_slot == 3
      assert Repo.reload!(ctx.env).net_slot == 3
    end

    test "a slot it was given but its VM isn't on doesn't count", ctx do
      ctx.env |> Ecto.Changeset.change(net_slot: 0) |> Repo.update!()
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "live"
      assert sent(ctx.to, "env.move_in").payload.net_slot == 3
    end

    test "stops and moves cold when its VM's slot is another environment's", ctx do
      environment_fixture(user: ctx.user, net_slot: 3)
      assert {:cold, why} = kind(ctx.env, ctx.to)
      assert why =~ "stopped and started"

      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert {move.mode, move.start_after} == {"cold", true}
    end

    test "stops and moves cold when the other box has its slot in use", ctx do
      there = environment_fixture(user: ctx.user, box: ctx.to, observed_net_slot: 3)
      assert {:cold, why} = kind(ctx.env, ctx.to)
      assert why =~ there.slug
      assert why =~ "to"

      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert move.mode == "cold"
    end

    test "moves cold when its box hasn't said which slot its VM holds", ctx do
      ctx.env |> Ecto.Changeset.change(observed_net_slot: nil) |> Repo.update!()
      assert {:cold, _why} = kind(ctx.env, ctx.to)
    end

    # The guest keeps the agent disk's filesystem cached; on another box's
    # disk, even one made from the same release, its reads of anything it
    # no longer has cached fail their checksums or return the wrong file.
    test "stops and moves cold when its VM booted with another agent disk than the other box has",
         ctx do
      ctx.env
      |> Ecto.Changeset.change(observed_agent_disk: String.duplicate("9", 64))
      |> Repo.update!()

      assert {:cold, why} = kind(ctx.env, ctx.to)
      assert why =~ "agent disk"
      assert why =~ "stopped and started"

      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert {move.mode, move.start_after} == {"cold", true}
    end

    test "moves cold when its box hasn't said which agent disk its VM booted with", ctx do
      ctx.env |> Ecto.Changeset.change(observed_agent_disk: nil) |> Repo.update!()
      assert {:cold, why} = kind(ctx.env, ctx.to)
      assert why =~ "agent disk"
    end

    test "moves cold when either box is too old to say which slots its VMs hold", ctx do
      ctx.to |> Ecto.Changeset.change(protocol_version: 12) |> Repo.update!()
      assert {:cold, _why} = kind(ctx.env, Boxes.get_box!(ctx.to.id))
    end

    test "moves live, without stopping", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert {move.mode, move.state, move.start_after} == {"live", "moving", false}

      move_in = sent(ctx.to, "env.move_in")
      assert move_in.payload.mode == "live"
      assert move_in.payload.limits == %{cpus: 2, memory_mb: 4096}
      refute_received {:dispatch, _, %Command{type: "env.stop"}}

      ok(ctx.from, sent(ctx.from, "env.move_out"), %{"sent" => true, "pause_ms" => 820})

      ok(ctx.to, move_in, %{
        "state" => "running",
        "vm_size" => %{"cpus" => 2, "memory_mb" => 4096}
      })

      env = Repo.reload!(ctx.env)
      assert {env.box_id, env.observed_state} == {ctx.to.id, "running"}
      # The new box keeps the environment's files too, for its next boot.
      assert sent(ctx.to, "env.secrets.write")
    end

    test "a failure before the switch leaves it running where it was", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      _ = sent(ctx.to, "env.move_in")

      report(ctx.from, sent(ctx.from, "env.move_out"), %{
        status: "error",
        error: "the memory didn't converge",
        result: %{"handover" => false}
      })

      assert Moves.get!(move.id).state == "failed"
      assert %{observed_state: "running", box_id: id} = Repo.reload!(ctx.env)
      assert id == ctx.from.id
    end

    test "after the switch, the box it went to decides", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")

      report(ctx.from, sent(ctx.from, "env.move_out"), %{
        status: "error",
        error: "lost the other box after the switch",
        result: %{"handover" => true}
      })

      assert Moves.get!(move.id).state == "moving"
      ok(ctx.to, move_in, %{"state" => "running"})
      assert Repo.reload!(ctx.env).box_id == ctx.to.id
    end

    test "after the switch, if neither runs it, it starts again from its disks", ctx do
      {:ok, move} = Moves.start(ctx.scope, ctx.env, ctx.to)
      move_in = sent(ctx.to, "env.move_in")

      report(ctx.from, sent(ctx.from, "env.move_out"), %{
        status: "error",
        error: "lost the other box after the switch",
        result: %{"handover" => true}
      })

      report(ctx.to, move_in, %{status: "error", error: "the VM didn't come up"})

      assert Moves.get!(move.id).state == "failed"
      env = Repo.reload!(ctx.env)
      assert {env.box_id, env.observed_state} == {ctx.from.id, "stopped"}
      assert env.status_message =~ "starts again from its disks"
      assert sent(ctx.from, "env.secrets.write")
    end
  end

  describe "preference" do
    test "a move someone asks for leaves its preference, unless asked to change it", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
      ok(ctx.to, sent(ctx.to, "env.move_in"), %{"state" => "stopped"})
      ok(ctx.from, sent(ctx.from, "env.move_out"))

      env = Repo.reload!(ctx.env)
      assert env.preferred_box_id == ctx.from.id
      assert Environment.away?(env)
      refute env.return_home
    end

    test "asked to, it prefers the box it moves to", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to, prefer: true)
      ok(ctx.to, sent(ctx.to, "env.move_in"), %{"state" => "stopped"})
      ok(ctx.from, sent(ctx.from, "env.move_out"))

      env = Repo.reload!(ctx.env)
      assert env.preferred_box_id == ctx.to.id
      refute Environment.away?(env)
    end

    test "Move back takes it to the box it prefers, and it's home", ctx do
      env =
        ctx.env
        |> Ecto.Changeset.change(
          box_id: ctx.to.id,
          preferred_box_id: ctx.from.id,
          return_home: true
        )
        |> Repo.update!()

      {:ok, move} = Moves.move_back(ctx.scope, env)
      assert move.reason == "return"
      ok(ctx.from, sent(ctx.from, "env.move_in"), %{"state" => "stopped"})
      ok(ctx.to, sent(ctx.to, "env.move_out"))

      env = Repo.reload!(env)
      refute Environment.away?(env)
      refute env.return_home
    end

    test "a move the system makes marks it to go back by itself", ctx do
      {:ok, _} = Moves.start(%Scope{}, ctx.env, ctx.to, reason: "drain")
      ok(ctx.to, sent(ctx.to, "env.move_in"), %{"state" => "stopped"})
      ok(ctx.from, sent(ctx.from, "env.move_out"))
      assert Repo.reload!(ctx.env).return_home
    end
  end

  describe "refusals" do
    test "not to the box it's on", ctx do
      assert {:error, message} = Moves.start(ctx.scope, ctx.env, ctx.from)
      assert message =~ "already on from"
    end

    test "not while something else is happening to it", ctx do
      {:ok, _} = Environments.start(ctx.scope, Environments.get!(ctx.env.id))
      flush_dispatches()
      assert {:error, message} = Moves.start(ctx.scope, Repo.reload!(ctx.env), ctx.to)
      assert message =~ "busy"
    end

    test "not twice at once", ctx do
      {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert {:error, _} = Moves.start(ctx.scope, Repo.reload!(ctx.env), ctx.to)
    end

    test "not to an offline box, nor from one", ctx do
      offline(ctx.to)
      assert {:error, message} = Moves.start(ctx.scope, ctx.env, ctx.to)
      assert message =~ "offline"
    end

    test "not to a box that takes no moves", ctx do
      quiet = box_fixture(owner_user_id: ctx.user.id, name: "quiet")
      register(quiet)
      assert {:error, message} = Moves.start(ctx.scope, ctx.env, quiet)
      assert message =~ "takes no moves"
    end

    test "not to a box that can't take it", ctx do
      {:ok, _} = Boxes.cordon(Scope.for_user(user_fixture(role: "admin")), ctx.to)
      assert {:error, message} = Moves.start(ctx.scope, ctx.env, Boxes.get_box!(ctx.to.id))
      assert message =~ "cordoned"
    end

    test "not to someone else's box, unless it takes moved environments", ctx do
      other = user_fixture()

      theirs =
        box_fixture(
          owner_user_id: other.id,
          name: "theirs",
          move: %{@move | "address" => "100.74.27.53"}
        )

      register(theirs)
      assert {:error, message} = Moves.start(ctx.scope, ctx.env, theirs)
      assert message =~ "can't use"

      theirs = theirs |> Ecto.Changeset.change(accepts_moves: true) |> Repo.update!()
      assert {:ok, _} = Moves.start(ctx.scope, ctx.env, theirs)
    end

    test "not someone else's environment", ctx do
      stranger = Scope.for_user(user_fixture())
      assert {:error, :unauthorized} = Moves.start(stranger, ctx.env, ctx.to)
    end
  end

  defp flush_dispatches do
    receive do
      {:dispatch, _, _} -> flush_dispatches()
    after
      50 -> :ok
    end
  end

  test "the operations are the environment's, so its page shows them", ctx do
    {:ok, _} = Moves.start(ctx.scope, ctx.env, ctx.to)
    actions = ctx.env.id |> Operations.list_for_environment() |> Enum.map(& &1.action)
    assert "move_in" in actions and "move_out" in actions
  end
end
