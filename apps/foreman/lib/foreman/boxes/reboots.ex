defmodule Foreman.Boxes.Reboots do
  @moduledoc """
  Rebooting a box without losing what its environments are doing.

  A reboot normally stops every environment on the box, and they boot
  again from scratch once it's back. With `request(scope, box, :suspend)`
  the box's running environments are suspended first (their VMs' memory
  goes to disk), the box reboots once they all are, and each one resumes
  when the box is back, with its processes where they were.

  The plan lives on the box (`reboot_plan`): who asked, when, the boot it
  was asked on, and the `box.restart` operation once that's been sent.
  The suspends are ordinary `suspend` operations with the trigger
  `"maintenance"`. They leave each environment's desired state at
  running, so nothing else has to change for it to come back: the box's
  inventory, once it's back on another boot, shows it suspended, and a
  suspended environment that should be running gets its secrets and a
  start. Until then, `Foreman.Environments` leaves it suspended.

  The reboot goes out when no suspend is left queued or running, whether
  each worked or not (one that failed is still running, and boots afresh
  after the reboot, as it would have without the plan), or at the
  deadline, whichever comes first.
  """
  import Ecto.Query

  alias Foreman.{Accounts, Agents, Audit, Boxes, Environments, Operations, Repo, Scope}
  alias Foreman.Boxes.Box
  alias Foreman.Operations.Operation

  @trigger "maintenance"
  @deadline_s 900
  # States an environment can be suspended from, or will be in by the time
  # its suspend is sent (it's queued behind what's running).
  @suspendable ~w(running partial starting creating pending)
  @active ~w(queued dispatched running)

  @doc "The trigger of the suspends a reboot plan queues."
  def trigger, do: @trigger

  @doc "How long a plan waits for its suspends before rebooting anyway."
  def deadline_s, do: @deadline_s

  @doc """
  Reboots a box. `:now` sends the reboot straight away (and, for a box
  with a plan waiting, stops waiting). `:suspend` suspends the box's
  running environments first and reboots once they're done.
  """
  def request(%Scope{} = scope, %Box{} = box, :now) do
    box = Boxes.get_box(box.id) || box

    case box.reboot_plan do
      %{"op_id" => nil} = plan when is_map(plan) ->
        with :ok <- authorize(scope) do
          Audit.log(scope, "box.reboot", box, %{"mode" => "now", "waited" => true})
          send_restart(box.id, force: true)
          {:ok, Boxes.get_box!(box.id)}
        end

      _ ->
        with {:ok, _op} <- Agents.run_box_command(scope, box, "box.restart"),
             do: {:ok, Boxes.get_box!(box.id)}
    end
  end

  def request(%Scope{} = scope, %Box{} = box, :suspend) do
    box = Boxes.get_box(box.id) || box

    with :ok <- authorize(scope),
         :ok <- can_restart(box),
         :ok <- if(Boxes.online?(box.id), do: :ok, else: {:error, :offline}),
         {:ok, {box, envs}} <- plan(scope, box) do
      Audit.log(scope, "box.reboot", box, %{"mode" => "suspend", "environments" => length(envs)})

      %{"box_id" => box.id, "requested_at" => box.reboot_plan["requested_at"]}
      |> Foreman.Jobs.RebootDeadline.new(schedule_in: @deadline_s)
      |> Oban.insert!()

      Enum.each(envs, &Environments.Server.kick(&1.id))
      broadcast(box)
      step(box.id)
      {:ok, Boxes.get_box!(box.id)}
    end
  end

  # The plan and the suspends go in together, under the box's lock, so a
  # second request sees the first.
  defp plan(scope, box) do
    Repo.transact(fn ->
      box = locked_box(box.id)

      if box.reboot_plan do
        {:error, :already}
      else
        plan = %{
          "requested_by" => Scope.user_id(scope),
          "requested_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "boot_id" => box.boot_id,
          "op_id" => nil
        }

        box = box |> Ecto.Changeset.change(reboot_plan: plan) |> Repo.update!()

        envs =
          for env <- Environments.live_for_box(box.id),
              env.desired_state == "running" and env.observed_state in @suspendable do
            Environments.queue_operation(env, "suspend", %{}, scope.user, trigger: @trigger)
            env
          end

        {:ok, {box, envs}}
      end
    end)
  end

  @doc """
  Stops waiting and doesn't reboot: queued suspends are dropped, and
  environments already suspended resume. Too late once the reboot has
  been sent.
  """
  def cancel(%Scope{} = scope, %Box{} = box) do
    with :ok <- authorize(scope),
         {:ok, box} <- Repo.transact(fn -> drop_plan(box.id) end) do
      for op <- active_suspends(box.id), op.status == "queued" do
        with {:ok, op} <- Operations.cancel_queued(op), do: Environments.apply_result(op)
      end

      Audit.log(scope, "box.reboot_cancel", box)
      Environments.resume_suspended(box.id)
      broadcast(box)
      {:ok, box}
    end
  end

  defp drop_plan(box_id) do
    case locked_box(box_id) do
      %Box{reboot_plan: %{"op_id" => nil}} = box ->
        {:ok, box |> Ecto.Changeset.change(reboot_plan: nil) |> Repo.update!()}

      %Box{reboot_plan: nil} ->
        {:error, :none}

      _sent ->
        {:error, :sent}
    end
  end

  @doc """
  Sends the reboot if the box's plan has nothing left to wait for. Called
  after each of its suspends finishes, and when the box's agent joins (a
  box that was offline when the last one finished).
  """
  def step(box_id) do
    case Boxes.get_box(box_id) do
      %Box{reboot_plan: %{"op_id" => nil}} = box ->
        if waiting_for(box) == 0, do: send_restart(box.id)

      _ ->
        :ok
    end

    :ok
  end

  @doc "Reboots a box past its plan's deadline, suspends or no. `requested_at` names the plan."
  def deadline(box_id, requested_at) do
    case Boxes.get_box(box_id) do
      %Box{reboot_plan: %{"op_id" => nil, "requested_at" => ^requested_at}} ->
        send_restart(box_id, force: true)

      _ ->
        :ok
    end

    :ok
  end

  @doc """
  The box reported a boot: one other than its plan was made on means it
  rebooted, so the plan is done, and what it suspended resumes.
  """
  def booted(box_id, boot_id) do
    done =
      Repo.transact(fn ->
        case locked_box(box_id) do
          %Box{reboot_plan: %{"boot_id" => planned}} = box when planned != boot_id ->
            {:ok, box |> Ecto.Changeset.change(reboot_plan: nil) |> Repo.update!()}

          _ ->
            {:ok, nil}
        end
      end)

    with {:ok, %Box{} = box} <- done do
      Environments.resume_suspended(box.id)
      broadcast(box)
    end

    :ok
  end

  @doc """
  The box's agent couldn't do the reboot the plan sent: the plan is over,
  and what it suspended resumes.
  """
  def restart_failed(%Operation{action: "box.restart", status: "failed", id: op_id, box_id: id}) do
    done =
      Repo.transact(fn ->
        case locked_box(id) do
          %Box{reboot_plan: %{"op_id" => ^op_id}} = box ->
            {:ok, box |> Ecto.Changeset.change(reboot_plan: nil) |> Repo.update!()}

          _ ->
            {:ok, nil}
        end
      end)

    with {:ok, %Box{} = box} <- done do
      Environments.resume_suspended(box.id)
      broadcast(box)
    end

    :ok
  end

  def restart_failed(_op), do: :ok

  @doc "How many of the plan's suspends are still queued or running."
  def waiting_for(%Box{id: id}), do: length(active_suspends(id))

  defp active_suspends(box_id) do
    Repo.all(
      from o in Operation,
        where:
          o.box_id == ^box_id and o.trigger == @trigger and o.action == "suspend" and
            o.status in @active
    )
  end

  # Sent once: the box row is locked while the plan is read and the
  # operation recorded on it, so two suspends finishing together send one.
  defp send_restart(box_id, opts \\ []) do
    Repo.transact(fn ->
      case locked_box(box_id) do
        %Box{reboot_plan: %{"op_id" => nil} = plan} = box ->
          if Boxes.online?(box.id) and (opts[:force] || waiting_for(box) == 0) do
            {:ok, op} = Agents.restart_box(box, requester(plan))
            Repo.update!(Ecto.Changeset.change(box, reboot_plan: %{plan | "op_id" => op.id}))
          end

          {:ok, :ok}

        _ ->
          {:ok, :ok}
      end
    end)

    if box = Boxes.get_box(box_id), do: broadcast(box)
    :ok
  end

  defp requester(%{"requested_by" => id}) when is_binary(id), do: Accounts.get_user(id)
  defp requester(_plan), do: nil

  defp locked_box(id) do
    query = from(b in Box, where: b.id == ^id)
    Repo.one!(if Repo.sqlite?(), do: query, else: Ecto.Query.lock(query, "FOR UPDATE"))
  end

  defp can_restart(%Box{can_restart: true, boot_id: boot}) when is_binary(boot), do: :ok
  defp can_restart(_box), do: {:error, :cannot_restart}

  defp authorize(scope), do: if(Scope.admin?(scope), do: :ok, else: {:error, :unauthorized})

  defp broadcast(box),
    do: Phoenix.PubSub.broadcast(Foreman.PubSub, "boxes", {:box, :updated, box.id})
end
