defmodule Foreman.Moves do
  @moduledoc """
  Moving an environment from one box to another.

  The box it goes to gets `env.move_in` and gets ready for it; the box
  it's on gets `env.move_out` and sends it over the tailnet, the two
  agents proving themselves to each other with a secret only this move
  has. Both commands are the environment's own operations, so nothing
  else is sent to it until they've answered, and they're sent again to a
  box that reconnects. Once both have succeeded, the environment is on
  the new box (`box_id` changes in one transaction) and the box it left
  is told to delete its copy (`env.move_done`, outcome `moved`). If
  either fails, the environment stays where it was and both are told
  (`aborted`): the box it was going to deletes what it got.

  How it moves depends on its state and the two boxes
  (`Foreman.Boxes.move_kind/2`):

  - stopped: `cold`, its disks;
  - suspended: `suspended`, its disks and saved memory, between boxes in
    the same move group; `cold` to any other, leaving its memory behind,
    so it arrives stopped;
  - running: `live`, between boxes in the same move group; to any other,
    stopped first, moved `cold`, and started again on the new box
    (`start_after`).

  Moving with its memory keeps the VM's network address, so it needs the
  address slot its box says the VM holds to be the environment's own and
  free on the box it goes to (`kind/2`). When it isn't, it moves cold.

  A move someone asks for doesn't change the box the environment prefers,
  unless they ask for that too (`prefer: true`), and leaves it away until
  someone moves it back. A move Foreman makes by itself (a drain) marks it
  to go back by itself (`return_home`). Moving it back home clears that.
  """
  import Ecto.Query

  alias Foreman.{Agents, Audit, Boxes, Environments, Operations, Placement, Repo, Scope}
  alias Foreman.Boxes.Box
  alias Foreman.Environments.{Environment, NetSlots, Server}
  alias Foreman.Moves.Move
  alias Foreman.Operations.Operation
  alias ForemanProtocol.Command

  @transfer ~w(move_in move_out)
  @trigger "move"
  @system_reasons ~w(drain return placement)

  def transfer_actions, do: @transfer
  def trigger, do: @trigger

  def get!(id), do: Repo.get!(Move, id)

  @doc "The environment's move under way, or nil."
  def active(env_id) do
    Repo.one(
      from m in Move,
        where: m.environment_id == ^env_id and m.state in ["stopping", "moving"],
        limit: 1
    )
  end

  def active?(env_id), do: active(env_id) != nil

  @doc "Whether the environment is being sent from one box to the other right now."
  def transferring?(env_id),
    do: Repo.exists?(from m in Move, where: m.environment_id == ^env_id and m.state == "moving")

  @doc "Moves under way onto the box (what it's about to have)."
  def incoming(box_id) do
    Repo.all(
      from m in Move,
        where: m.to_box_id == ^box_id and m.state in ["stopping", "moving"],
        preload: [environment: [:box, repo: :owner]]
    )
  end

  # -- starting ------------------------------------------------------------

  @doc """
  Moves the environment to `to`. `reason:` is `"manual"` (someone asked;
  the default), `"return"` (back to the box it prefers), `"drain"` or
  `"placement"` (Foreman did). `prefer: true` makes `to` the box it
  prefers. Returns `{:ok, move}` or `{:error, message}`.
  """
  def start(%Scope{} = scope, %Environment{} = env, %Box{} = to, opts \\ []) do
    reason = Keyword.get(opts, :reason, "manual")

    with :ok <- authorize(scope, env, reason),
         {:ok, move} <- Repo.transact(fn -> reserve(scope, env.id, to, reason, opts) end) do
      Audit.log(scope, "environment.move", Repo.get!(Environment, env.id), %{
        "to" => to.name,
        "mode" => move.mode,
        "reason" => reason
      })

      if move.state == "moving", do: send_transfer(move), else: Server.kick(env.id)
      Environments.broadcast(%{id: env.id})
      {:ok, move}
    end
  end

  @doc "Moves an environment that's away back to the box it prefers."
  def move_back(%Scope{} = scope, %Environment{} = env, opts \\ []) do
    env = Repo.preload(env, :preferred_box, force: true)

    if Environment.away?(env),
      do: start(scope, env, env.preferred_box, Keyword.put_new(opts, :reason, "return")),
      else: {:error, "#{env.slug} is already on the box it prefers"}
  end

  defp reserve(scope, env_id, to, reason, opts) do
    env = Environments.locked_environment(env_id) |> Repo.preload([:box, :user, repo: :owner])
    to = Boxes.get_box!(to.id)
    from = env.box

    with :ok <- not_same(env, to),
         :ok <- idle(env),
         :ok <- usable(scope, env, to),
         :ok <- online(from),
         :ok <- online(to),
         {:ok, kind} <- move_kind(env, to),
         :ok <- fits(env, to),
         {:ok, mode, stop_first?} <- mode(env, kind) do
      move =
        Repo.insert!(%Move{
          environment_id: env.id,
          from_box_id: from.id,
          to_box_id: to.id,
          user_id: Scope.user_id(scope),
          reason: reason,
          mode: mode,
          state: if(stop_first?, do: "stopping", else: "moving"),
          prior_state: env.observed_state,
          start_after: stop_first?,
          prefer: Keyword.get(opts, :prefer, false),
          token: :crypto.strong_rand_bytes(32)
        })

      if stop_first?,
        do: stop_first(env, move, scope),
        else: begin_transfer(env, move)

      {:ok, Repo.reload!(move)}
    end
  end

  defp authorize(%Scope{user: nil}, _env, reason) when reason in @system_reasons, do: :ok

  defp authorize(scope, env, _reason) do
    if env.user_id == Scope.user_id(scope) or Scope.admin?(scope),
      do: :ok,
      else: {:error, :unauthorized}
  end

  defp not_same(%{box_id: id, slug: slug}, %Box{id: id, name: name}),
    do: {:error, "#{slug} is already on #{name}"}

  defp not_same(_env, _to), do: :ok

  defp idle(%Environment{destroyed_at: destroyed}) when not is_nil(destroyed),
    do: {:error, "the environment has been destroyed"}

  defp idle(env) do
    cond do
      active?(env.id) ->
        {:error, "#{env.slug} is already moving"}

      Repo.exists?(Environments.active_lifecycle(env.id)) or Operations.in_flight(env.id) ->
        {:error, "#{env.slug} is busy; try again once what it's doing has finished"}

      true ->
        :ok
    end
  end

  # The person moving it can use the box, and so can its owner, or the
  # box takes environments moved off other boxes.
  defp usable(scope, env, to) do
    actor_ok = scope.user == nil or Box.usable_by?(to, scope.user) or to.accepts_moves
    owner_ok = Box.usable_by?(to, env.user) or to.accepts_moves or Scope.admin?(scope)

    if actor_ok and owner_ok,
      do: :ok,
      else:
        {:error, "#{env.user.login} can't use #{to.name}, and it doesn't take moved environments"}
  end

  defp online(box) do
    if Boxes.online?(box.id), do: :ok, else: {:error, "#{box.name} is offline"}
  end

  defp move_kind(env, to) do
    case kind(env, to) do
      {nil, _} ->
        {:error, "#{to.name} takes no moves: its agent has no tailnet address to take them on"}

      {kind, _why} ->
        {:ok, kind}
    end
  end

  @doc """
  How the environment (with its `box`) would move to `to`: `{:live, nil}`,
  with its memory; `{:cold, why}`, without it, where `why` says what keeps
  it from taking its memory when the two boxes could (nil when they
  can't); or `{nil, nil}` when `to` takes no moves.
  """
  def kind(%Environment{box: %Box{} = from} = env, %Box{} = to) do
    case Boxes.move_kind(from, to) do
      :live ->
        case memory_slot(env, to) do
          {:ok, _slot} -> {:live, nil}
          {:error, why} -> {:cold, why}
        end

      kind ->
        {kind, nil}
    end
  end

  # The slot a VM moving with its memory keeps: the one its box says it
  # holds, which has to be the environment's own (or free to become so)
  # and not held by another VM on the box it goes to.
  defp memory_slot(env, to) do
    slot = env.observed_net_slot

    cond do
      old = Enum.find([env.box, to], &(not says_slots?(&1))) ->
        {:error, "It can't keep its memory until #{old.name} runs a newer agent."}

      # Protocol 14. The guest has the agent disk's filesystem cached, so
      # it has to find the same bytes under it on the other box.
      is_nil(env.observed_agent_disk) ->
        {:error,
         "It can't keep its memory: its VM started before its box recorded which agent disk " <>
           "it uses. It can once it's been stopped and started."}

      env.observed_agent_disk != to.move["agent_disk"] ->
        {:error,
         "It can't keep its memory there: its VM started with a different agent disk from " <>
           "the one #{to.name} has. It can once it's been stopped and started."}

      is_nil(slot) ->
        {:error,
         "It can't keep its memory: its box hasn't said which network address its VM has."}

      NetSlots.taken?(slot, env.id) ->
        {:error,
         "It can't keep its memory: another environment has its VM's network address now. " <>
           "It gets one of its own the next time it's stopped and started."}

      other = holder(to, slot, env.id) ->
        {:error,
         "It can't keep its memory there: #{other.slug} on #{to.name} has the same " <>
           "network address until it's next stopped and started."}

      true ->
        {:ok, slot}
    end
  end

  # Protocol 13: a box says which slot each of its VMs holds.
  defp says_slots?(%Box{protocol_version: v}), do: is_integer(v) and v >= 13

  defp holder(to, slot, env_id) do
    Repo.one(
      from e in Environment,
        where:
          e.box_id == ^to.id and is_nil(e.destroyed_at) and e.observed_net_slot == ^slot and
            e.id != ^env_id,
        limit: 1
    )
  end

  defp fits(env, to) do
    limits = %{cpu_limit: env.cpu_limit, memory_limit_mb: env.memory_limit_mb}

    case Placement.can_take(to, env.repo, limits) do
      :ok -> :ok
      {:no, why} -> {:error, "#{to.name} #{why}"}
    end
  end

  # {:ok, mode, stop first?}
  defp mode(%{observed_state: "stopped"}, _kind), do: {:ok, "cold", false}
  defp mode(%{observed_state: "suspended"}, :live), do: {:ok, "suspended", false}
  defp mode(%{observed_state: "suspended"}, :cold), do: {:ok, "cold", false}

  defp mode(%{observed_state: "running"}, :live), do: {:ok, "live", false}

  defp mode(%{observed_state: state}, _kind) when state in ["running", "partial"],
    do: {:ok, "cold", true}

  defp mode(env, _kind),
    do:
      {:error,
       "#{env.slug} is #{env.observed_state}; it has to be running, stopped or suspended to move"}

  # A stop of its own, which leaves it meant to be running.
  defp stop_first(env, move, scope) do
    Environments.queue_operation(env, "stop", %{"move_id" => move.id}, scope.user,
      trigger: @trigger
    )
  end

  # -- the transfer --------------------------------------------------------

  defp begin_transfer(env, move) do
    env = with_slot(env, move.mode)

    for {action, box_id} <- [{"move_in", move.to_box_id}, {"move_out", move.from_box_id}] do
      Operations.create!(%{
        id: Ecto.UUID.generate(),
        environment_id: env.id,
        box_id: box_id,
        user_id: move.user_id,
        trigger: @trigger,
        action: action,
        command: "env." <> action,
        args: %{"move_id" => move.id},
        status: "dispatched",
        dispatched_at: DateTime.utc_now()
      })
    end

    [in_op, out_op] =
      for action <- @transfer,
          do:
            Repo.one!(
              from o in Operation, where: o.args["move_id"] == ^move.id and o.action == ^action
            )

    move
    |> Ecto.Changeset.change(state: "moving", in_op_id: in_op.id, out_op_id: out_op.id)
    |> Repo.update!()

    Environments.update_env!(env, %{observed_state: "moving", status_message: nil})
  end

  # A VM that moves with its memory keeps the slot it holds (checked when
  # the move was planned; the box it goes to refuses it if that's changed
  # since). One that moves cold boots on its own slot there.
  defp with_slot(env, mode) when mode in ["suspended", "live"] do
    case NetSlots.adopt(env, env.observed_net_slot) do
      {:ok, env} -> env
      :error -> env
    end
  end

  defp with_slot(env, _mode), do: NetSlots.ensure!(env)

  defp send_transfer(move) do
    for id <- [move.in_op_id, move.out_op_id], op = Operations.get(id), do: dispatch(op)
  end

  defp dispatch(op) do
    with {:ok, cmd} <- command(op) do
      Foreman.Operations.Redactions.put(op.id, cmd, Repo.get!(Environment, op.environment_id))
      Agents.dispatch(op.box_id, cmd)
    end
  end

  @doc "Sends a move's command again, to a box that reconnected."
  def resend(%Operation{action: action} = op) when action in @transfer do
    dispatch(op)
    :ok
  end

  @doc "The command for one of a move's operations."
  def command(%Operation{action: action, args: %{"move_id" => move_id}} = op)
      when action in @transfer do
    move = Repo.get!(Move, move_id) |> Repo.preload([:from_box, :to_box])
    env = Repo.get!(Environment, move.environment_id) |> Repo.preload(repo: :owner)

    payload = %{
      env_id: env.id,
      slug: env.slug,
      move_id: move.id,
      token: Base.encode64(move.token),
      mode: move.mode
    }

    payload =
      case action do
        "move_in" ->
          payload
          |> Map.put(:limits, limits(env, move))
          |> Map.put(:from, move.from_box.name)
          |> put_slot(env)

        "move_out" ->
          Map.put(payload, :to, Boxes.move_address(move.to_box))
      end

    Command.new("env." <> action, payload, op_id: op.id)
  end

  # Saved memory comes back at the size it was saved at.
  defp limits(%{vm_size: %{"cpus" => cpus, "memory_mb" => mb}}, %{mode: mode})
       when mode in ["suspended", "live"],
       do: %{cpus: cpus, memory_mb: mb}

  defp limits(env, _move) do
    %{}
    |> put_present(:cpus, env.cpu_limit || env.repo.cpu_limit)
    |> put_present(:memory_mb, env.memory_limit_mb || env.repo.memory_limit_mb)
  end

  defp put_slot(payload, %{net_slot: slot}) when is_integer(slot),
    do: Map.put(payload, :net_slot, slot)

  defp put_slot(payload, _env), do: payload

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # -- results -------------------------------------------------------------

  @doc """
  What follows one of a move's environment operations finishing: its stop
  (on to the transfer, or the move is off), or either half of the transfer
  (once both have succeeded, the move is done; once either fails, it's
  off).
  """
  def result(%Operation{trigger: @trigger, action: "stop", args: %{"move_id" => id}} = op) do
    case Repo.get(Move, id) do
      %Move{state: "stopping"} = move when op.status == "succeeded" ->
        Repo.transact(fn ->
          begin_transfer(Repo.get!(Environment, move.environment_id), move)
          {:ok, nil}
        end)

        send_transfer(Repo.reload!(move))

      %Move{state: "stopping"} = move ->
        fail(move, "it didn't stop: #{op.error || op.status}")

      _ ->
        :ok
    end
  end

  # Each box answers on its own connection, so both halves can land at
  # once: each reads the move and adds its side under the lock, or one
  # would write over the other's and the move would never finish.
  def result(%Operation{action: action, args: %{"move_id" => id}} = op)
      when action in @transfer do
    :global.trans({{__MODULE__, id}, self()}, fn ->
      case Repo.get(Move, id) do
        %Move{state: "moving"} = move -> transfer_result(move, op)
        _ -> :ok
      end
    end)
  end

  def result(_op), do: :ok

  # Once both have succeeded, it's moved. A failure before a live move's
  # switch, or of a cold or suspended one, calls it off. After the switch
  # (the box it's on says `handover`), the VM it had is gone, so the box it
  # went to decides: running there, it's moved; not, it starts again from
  # its disks where it was.
  defp transfer_result(move, op) do
    side = if op.action == "move_in", do: "in", else: "out"
    outcome = if op.status == "succeeded", do: op.result || %{}, else: failed(op)
    results = Map.put(move.result || %{}, side, outcome)
    move = move |> Ecto.Changeset.change(result: results) |> Repo.update!()

    case {results["in"], results["out"]} do
      {%{"failed" => error}, %{"handover" => true}} -> lost(move, error)
      {%{"failed" => error}, _out} -> fail(move, error)
      {nil, %{"failed" => _, "handover" => true}} -> :ok
      {%{}, %{"failed" => _, "handover" => true}} -> commit(move)
      {_in, %{"failed" => error}} -> fail(move, error)
      {%{} = _in, %{} = _out} -> commit(move)
      _waiting -> :ok
    end
  end

  defp failed(op) do
    Map.merge(%{"failed" => op.error || op.status}, Map.take(op.result || %{}, ["handover"]))
  end

  defp commit(move) do
    {:ok, env} =
      Repo.transact(fn ->
        env = Environments.locked_environment(move.environment_id)
        state = get_in(move.result, ["in", "state"]) || "stopped"

        attrs =
          %{observed_state: state, status_message: nil}
          |> Map.merge(desired_after(env, move, state))

        env =
          env
          |> Ecto.Changeset.change(box_id: move.to_box_id)
          |> Ecto.Changeset.change(preference_after(env, move))
          |> Environment.state_changeset(attrs)
          |> Repo.update!()

        move
        |> Ecto.Changeset.change(state: "moved", finished_at: DateTime.utc_now())
        |> Repo.update!()

        # What was asked of it meanwhile goes to the box it's on now.
        from(o in Operation, where: o.environment_id == ^env.id and o.status == "queued")
        |> Repo.update_all(set: [box_id: move.to_box_id])

        {:ok, env}
      end)

    move = Repo.reload!(move)
    send_done(move, :from, "moved")

    user = move.user_id && Foreman.Accounts.get_user(move.user_id)

    cond do
      move.start_after ->
        Environments.enqueue(env, "secrets_write", %{}, user)
        Environments.enqueue(env, "start", %{}, user)

      # It came running: the new box keeps its files too, for its next boot.
      env.observed_state == "running" ->
        Environments.enqueue(env, "secrets_write", %{}, user)

      true ->
        :ok
    end

    Environments.broadcast(env)
    Server.kick(env.id)
    after_move(move)
  end

  # A suspended environment that moved cold left its memory behind.
  defp desired_after(%{desired_state: "suspended"}, _move, "stopped"),
    do: %{desired_state: "stopped"}

  defp desired_after(_env, _move, _state), do: %{}

  defp preference_after(env, %Move{reason: "return"}),
    do: %{return_home: false, preferred_box_id: env.preferred_box_id}

  defp preference_after(_env, %Move{prefer: true, to_box_id: to}),
    do: %{preferred_box_id: to, return_home: false}

  defp preference_after(env, %Move{reason: reason, to_box_id: to}) when reason in @system_reasons,
    do: %{return_home: env.preferred_box_id != nil and env.preferred_box_id != to}

  defp preference_after(_env, _move), do: %{return_home: false}

  # A live move that lost its VM after the switch: the box it was on has
  # its disks as they were at the switch, so it starts again there.
  defp lost(move, error) do
    fail(
      %{move | prior_state: "stopped"},
      "#{error}. It starts again from its disks on the box it was on"
    )

    env = Repo.get!(Environment, move.environment_id)

    if env.desired_state == "running" do
      user = move.user_id && Foreman.Accounts.get_user(move.user_id)
      Environments.enqueue(env, "secrets_write", %{}, user)
      Environments.enqueue(env, "start", %{}, user)
    end
  end

  defp fail(move, error) do
    Repo.transact(fn ->
      env = Environments.locked_environment(move.environment_id)

      move
      |> Ecto.Changeset.change(state: "failed", error: error, finished_at: DateTime.utc_now())
      |> Repo.update!()

      if env.observed_state == "moving" do
        env
        |> Environment.state_changeset(%{
          observed_state: move.prior_state,
          status_message: "Moving it didn't work: #{error}"
        })
        |> Repo.update!()
      end

      {:ok, nil}
    end)

    move = Repo.reload!(move)

    if move.in_op_id do
      send_done(move, :to, "aborted")
      send_done(move, :from, "aborted")
    end

    env = Repo.get!(Environment, move.environment_id)
    Environments.broadcast(env)
    Server.kick(env.id)
    after_move(move)
  end

  # What a finished move lets happen next: the drain it was part of moves
  # another environment; a box something went back to can take the next.
  defp after_move(%Move{reason: "drain", from_box_id: box_id}), do: drain_step(box_id)
  defp after_move(%Move{reason: "return", to_box_id: box_id}), do: return_home(box_id)
  defp after_move(_move), do: :ok

  # -- draining a box -------------------------------------------------------

  @at_once 2

  @doc """
  Drains a box: it takes no new environments, and its environments move
  to the boxes that suit them best (`Foreman.Placement`, for a move),
  #{@at_once} at a time. Each goes back by itself once the box is taken
  out of the drain (`undrain/2`), if it prefers it. One no box can take
  stays, and `drain_status/1` says why.
  """
  def drain(%Scope{} = scope, %Box{} = box) do
    if Scope.admin?(scope) do
      box =
        box
        |> Ecto.Changeset.change(
          placement_state: "draining",
          drain: %{
            "requested_by" => Scope.user_id(scope),
            "requested_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "stuck" => %{}
          }
        )
        |> Repo.update!()

      Audit.log(scope, "box.drain", box)
      drain_step(box.id)
      broadcast_box(box.id)
      {:ok, Boxes.get_box!(box.id)}
    else
      {:error, :unauthorized}
    end
  end

  @doc "Ends a drain: the box takes environments again, and the ones it moved off come back."
  def undrain(%Scope{} = scope, %Box{} = box) do
    if Scope.admin?(scope) do
      box =
        box
        |> Ecto.Changeset.change(placement_state: "active", drain: nil)
        |> Repo.update!()

      Audit.log(scope, "box.undrain", box)
      broadcast_box(box.id)
      return_home(box.id)
      {:ok, box}
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Where a drain has got to: environments `left` on the box, how many are
  `moving`, and the ones it couldn't move (`stuck`: `%{slug, reason}`).
  """
  def drain_status(%Box{} = box) do
    stuck = (box.drain || %{})["stuck"] || %{}
    envs = Environments.live_for_box(box.id)

    stuck =
      for env <- envs, reason = stuck[env.id] do
        %{slug: env.slug, env_id: env.id, reason: reason}
      end

    %{left: length(envs), moving: length(outgoing(box.id, "drain")), stuck: stuck}
  end

  @doc false
  def drain_step(box_id) do
    with %Box{placement_state: "draining", drain: %{} = drain} = box <- Boxes.get_box(box_id) do
      scope = drain_scope(drain)
      room = @at_once - length(outgoing(box.id, "drain"))
      stuck = drain["stuck"] || %{}

      candidates =
        for env <- Environments.live_for_box(box.id),
            not Map.has_key?(stuck, env.id),
            not active?(env.id),
            env.observed_state in ["stopped", "suspended", "running", "partial"],
            do: env

      new_stuck =
        candidates
        |> Enum.take(max(room, 0))
        |> Enum.reduce(%{}, fn env, acc ->
          case drain_one(scope, env, box) do
            :ok -> acc
            {:error, reason} -> Map.put(acc, env.id, reason)
          end
        end)

      if new_stuck != %{} do
        box
        |> Ecto.Changeset.change(drain: Map.put(drain, "stuck", Map.merge(stuck, new_stuck)))
        |> Repo.update!()

        broadcast_box(box.id)
        # Others can take the room those didn't.
        drain_step(box.id)
      end
    end

    :ok
  end

  defp drain_one(scope, env, box) do
    limits = %{cpu_limit: env.cpu_limit, memory_limit_mb: env.memory_limit_mb}

    with {:ok, to, _why} <-
           Placement.pick(env.user, env.repo, limits, env.branch,
             for: :move,
             except: [box.id],
             moves_from: box
           ),
         {:ok, _move} <- start(scope, env, to, reason: "drain") do
      :ok
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp drain_scope(%{"requested_by" => id}) when is_binary(id),
    do: Scope.for_user(Foreman.Accounts.get_user(id))

  defp drain_scope(_drain), do: %Scope{}

  defp outgoing(box_id, reason) do
    Repo.all(
      from m in Move,
        where:
          m.from_box_id == ^box_id and m.reason == ^reason and m.state in ["stopping", "moving"]
    )
  end

  # -- going back home -----------------------------------------------------

  @doc """
  Moves environments that Foreman moved away (`return_home`) back to the
  box they prefer, once it can have them: online, not cordoned or
  draining, with room. Stopped and suspended ones go straight away; a
  running one waits for a stop or a suspend, since moving it now would
  restart it. #{@at_once} at a time onto each box. With a box id, only
  the ones going back to that box.

  A running one goes live, when it can (the two boxes are in a move
  group), and waits for a quiet spell first, so the pause at the switch
  is less likely to land mid-keystroke: its CPU under 15% of a core over
  the last quarter hour, or an hour of waiting. One that would
  have to stop to move waits for a stop or a suspend.
  """
  def return_home(box_id \\ nil) do
    query =
      from e in Environment,
        where: e.return_home and is_nil(e.destroyed_at) and not is_nil(e.preferred_box_id),
        where: e.preferred_box_id != e.box_id,
        where: e.observed_state in ["stopped", "suspended", "running"],
        preload: [:box, :preferred_box, :user, repo: :owner]

    query = if box_id, do: where(query, [e], e.preferred_box_id == ^box_id), else: query

    query
    |> Repo.all()
    |> Enum.group_by(& &1.preferred_box_id)
    |> Enum.each(fn {home_id, envs} ->
      room = @at_once - length(incoming_returns(home_id))

      envs
      |> Enum.reject(&(active?(&1.id) or busy?(&1)))
      |> Enum.filter(&ready_to_go?/1)
      |> Enum.take(max(room, 0))
      |> Enum.each(&start(%Scope{}, &1, &1.preferred_box, reason: "return"))
    end)

    :ok
  end

  @quiet_percent 15
  @wait_at_most_s 3600

  defp ready_to_go?(%Environment{observed_state: "running"} = env) do
    with {:live, _} <- kind(env, env.preferred_box),
         true <- quiet?(env) or waited_long_enough?(env) do
      :persistent_term.erase({__MODULE__, :waiting, env.id})
      true
    else
      _ -> false
    end
  end

  defp ready_to_go?(_env), do: true

  defp quiet?(env) do
    case Foreman.Capacity.Tracker.average(env.id) do
      %{cpu_percent: cpu} -> cpu < @quiet_percent
      nil -> false
    end
  end

  defp waited_long_enough?(env) do
    key = {__MODULE__, :waiting, env.id}
    now = System.system_time(:second)

    case :persistent_term.get(key, nil) do
      nil ->
        :persistent_term.put(key, now)
        false

      since ->
        now - since >= @wait_at_most_s
    end
  end

  defp busy?(env),
    do: Repo.exists?(Environments.active_lifecycle(env.id)) or Operations.in_flight(env.id) != nil

  defp incoming_returns(box_id) do
    Repo.all(
      from m in Move,
        where:
          m.to_box_id == ^box_id and m.reason == "return" and m.state in ["stopping", "moving"]
    )
  end

  defp broadcast_box(box_id),
    do: Phoenix.PubSub.broadcast(Foreman.PubSub, "boxes", {:box, :updated, box_id})

  # -- telling each box how it ended ----------------------------------------

  defp send_done(move, side, outcome) do
    box_id = if side == :from, do: move.from_box_id, else: move.to_box_id

    {:ok, cmd} =
      Command.new("env.move_done", %{
        env_id: move.environment_id,
        move_id: move.id,
        outcome: outcome
      })

    op =
      Operations.create!(%{
        id: cmd.op_id,
        box_id: box_id,
        action: "move_done",
        command: "env.move_done",
        args: %{"move_id" => move.id, "outcome" => outcome, "side" => Atom.to_string(side)},
        status: "dispatched",
        dispatched_at: DateTime.utc_now()
      })

    case Agents.dispatch(box_id, cmd) do
      :ok ->
        :ok

      {:error, :offline} ->
        Operations.mark(op, "failed",
          error: "the box is offline",
          finished_at: DateTime.utc_now()
        )
    end
  end

  @doc "Records a box's answer to `env.move_done`."
  def box_result(%Operation{action: "move_done", status: "succeeded", args: args}) do
    with %{"move_id" => id, "side" => side} <- args,
         %Move{} = move <- Repo.get(Move, id) do
      done = Map.put(get_in(move.result || %{}, ["done"]) || %{}, side, true)
      result = Map.put(move.result || %{}, "done", done)
      everyone = if move.state == "moved", do: ["from"], else: ["from", "to"]
      cleaned = if Enum.all?(everyone, &done[&1]), do: DateTime.utc_now()

      move |> Ecto.Changeset.change(result: result, cleaned_up_at: cleaned) |> Repo.update!()
    end

    :ok
  end

  def box_result(_op), do: :ok

  @doc """
  Called when a box's agent joins: tells it how the moves it missed the
  end of ended, so it deletes what it no longer needs.
  """
  def catch_up(box_id) do
    moves =
      Repo.all(
        from m in Move,
          where: m.state in ["moved", "failed"] and is_nil(m.cleaned_up_at),
          where: m.from_box_id == ^box_id or m.to_box_id == ^box_id,
          where: not is_nil(m.in_op_id)
      )

    for move <- moves do
      done = get_in(move.result || %{}, ["done"]) || %{}
      outcome = if move.state == "moved", do: "moved", else: "aborted"

      if move.from_box_id == box_id and done["from"] != true, do: send_done(move, :from, outcome)

      if move.state == "failed" and move.to_box_id == box_id and done["to"] != true,
        do: send_done(move, :to, outcome)
    end

    :ok
  end
end
