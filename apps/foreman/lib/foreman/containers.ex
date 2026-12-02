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

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
