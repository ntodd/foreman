defmodule Foreman.Containers do
  @moduledoc """
  The containers in each environment, as its box last reported them in
  its inventory (`box.inventory`), so the environment's page can say why
  it's partly running: which containers aren't running and what Docker
  says about them (protocol 12 agents add exit codes, health checks and
  errors), or why the box couldn't see inside the VM.

  Kept in memory: a box reports its inventory again after every join, so
  a restarted control plane has it back as soon as its boxes reconnect.
  An environment's page hears about a change on the environment's topic
  as `{:containers, env_id, report}`; `report` is nil when it's no longer
  known.
  """
  use GenServer

  @table __MODULE__
  @max_containers 50

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Records a box's inventory: `%{env_id => entry}`, for the box's own live
  environments only (`Foreman.Environments.reconcile_inventory/2` picks
  them). One the box had before and has left out is unknown again.
  """
  def record(box_id, entries) do
    known = :ets.match(@table, {:"$1", box_id, :_}) |> List.flatten() |> MapSet.new()
    reported = Map.new(entries, fn {env_id, entry} -> {env_id, report(entry)} end)

    for env_id <- MapSet.union(known, MapSet.new(Map.keys(reported))) do
      report = Map.get(reported, env_id)

      if report != for_environment(env_id) do
        if report,
          do: :ets.insert(@table, {env_id, box_id, report}),
          else: :ets.delete(@table, env_id)

        Phoenix.PubSub.broadcast(
          Foreman.PubSub,
          "environment:" <> env_id,
          {:containers, env_id, report}
        )
      end
    end

    :ok
  end

  defp report(entry) do
    entry
    |> Map.take([:state, :reason, :detail])
    |> Map.put(:containers, Enum.take(entry[:containers] || [], @max_containers))
  end

  @doc """
  An environment's latest report: `%{state, containers}`, with `reason`
  and `detail` when the box couldn't see inside the VM. nil when its box
  hasn't said.
  """
  def for_environment(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, _box_id, report}] -> report
      [] -> nil
    end
  end

  @doc """
  The containers in a report that have something wrong with them: not
  running, or failing their health check. A job that ran to completion
  (exit code 0) isn't one, unless it's the devcontainer, which is meant
  to keep running.
  """
  def problems(nil, _devcontainer_service), do: []

  def problems(%{containers: containers}, devcontainer_service),
    do: Enum.filter(containers, &problem?(&1, devcontainer_service))

  defp problem?(%{state: "running"} = c, _devcontainer), do: c[:health] == "unhealthy"

  defp problem?(%{state: "exited", exit_code: 0, service: service}, devcontainer),
    do: service == devcontainer

  defp problem?(_container, _devcontainer), do: true

  @doc """
  What's wrong with a container, in a few words that follow its service
  name: "keeps restarting (exit code 1)". For the environment's page, the
  public API and the CLI.
  """
  def summary(%{oom_killed: true}), do: "ran out of memory and was killed"
  def summary(%{state: "exited", exit_code: code}), do: "stopped with exit code #{code}"
  def summary(%{state: "exited"}), do: "has stopped"
  def summary(%{state: "restarting", exit_code: code}), do: "keeps restarting (exit code #{code})"
  def summary(%{state: "restarting"}), do: "keeps restarting"
  def summary(%{state: "created"}), do: "was created but never started"
  def summary(%{state: "dead"}), do: "was marked dead by Docker"
  def summary(%{state: "paused"}), do: "is paused"
  def summary(%{state: "removing"}), do: "is being removed"
  def summary(%{state: "running"}), do: "is running but failing its health check"
  def summary(%{state: state}), do: "is #{String.slice(state, 0, 40)}"

  @doc """
  Why the box (named `box`) couldn't see inside an environment's VM, from
  the inventory's `reason` and `detail`. A guest's error (`detail` of
  guest_error) goes after it, as the agent wrote it.
  """
  def reason_message("vm_unknown", _detail, box),
    do: "#{box} couldn't tell whether the VM is running."

  def reason_message("guest_unreachable", "timeout", box),
    do: "The VM is running, but the agent inside it didn't answer #{box} in time."

  def reason_message("guest_unreachable", "not_connected", box),
    do:
      "The VM is running, but the agent inside it isn't connected to #{box}. It may still be starting."

  def reason_message("guest_unreachable", _detail, box),
    do: "The VM is running, but #{box} can't reach the agent inside it."

  def reason_message("guest_error", nil, _box),
    do: "The VM is running, but the agent inside it reported an error."

  def reason_message("guest_error", _detail, _box),
    do: "The VM is running, but the agent inside it reported an error:"

  def reason_message("guest_invalid", _detail, box),
    do: "The agent inside the VM sent a report #{box} couldn't read."

  def reason_message(_reason, _detail, box), do: "#{box} couldn't see inside the VM."

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
