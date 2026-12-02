defmodule ForemanAgent.Inventory do
  @moduledoc """
  Turns Docker's container list into the environments on this box.
  Docker labels are the agent's only record of what exists.
  """

  alias ForemanAgent.Text
  alias ForemanProtocol.Schema

  # Text from Docker in a report: an error, a health check's output.
  @max_text 1000

  @doc """
  The environments in Docker's container list. `details` has Docker's
  inspect output for some of the containers, by id (see
  `needs_details?/1`), for what's wrong with them.
  """
  @spec from_containers([map()], %{optional(String.t()) => map()}) :: [map()]
  def from_containers(containers, details \\ %{}) do
    containers
    |> Enum.flat_map(&parse(&1, details))
    |> Enum.group_by(fn {env_id, slug, _, _} -> {env_id, slug} end, fn {_, _, c, done?} ->
      {c, done?}
    end)
    |> Enum.map(fn {{env_id, slug}, containers} ->
      %{
        env_id: env_id,
        slug: slug,
        state: state(containers),
        containers: containers |> Enum.map(&elem(&1, 0)) |> Enum.sort_by(& &1.service)
      }
    end)
  end

  @doc """
  Whether a container from Docker's list has something wrong with it that
  its details would explain: it isn't running (other than a job that did
  its work), or it's failing its health check.
  """
  @spec needs_details?(map()) :: boolean()
  def needs_details?(%{"State" => "running"} = container),
    do: health(container["Status"]) == "unhealthy"

  def needs_details?(%{"State" => state, "Labels" => labels} = container) when is_map(labels),
    do: not (labels["foreman.devcontainer"] != "true" and completed?(state, container))

  def needs_details?(_container), do: false

  defp parse(%{"Id" => id, "State" => state, "Labels" => labels} = container, details)
       when is_map(labels) do
    case Schema.cast(
           %{"env_id" => labels["foreman.env_id"], "slug" => labels["foreman.slug"]},
           env_id: {:uuid, required: true},
           slug: {:slug, required: true}
         ) do
      {:ok, %{env_id: env_id, slug: slug}} ->
        service = labels["com.docker.compose.service"] || "unknown"
        done? = labels["foreman.devcontainer"] != "true" and completed?(state, container)
        info = %{id: id, service: service, state: state}
        info = info |> from_status(container["Status"]) |> from_details(details[id])
        [{env_id, slug, info, done?}]

      {:error, _} ->
        []
    end
  end

  defp parse(_, _), do: []

  # Docker's list has the exit code of a container that stopped or is
  # restarting, and the health check of a running one, in its Status:
  # "Exited (1) 3 minutes ago", "Up 5 minutes (unhealthy)".
  defp from_status(info, status) when is_binary(status) do
    info
    |> put_new(:exit_code, exit_code(status))
    |> put_new(:health, health(status))
  end

  defp from_status(info, _status), do: info

  defp exit_code(status) do
    case Regex.run(~r/\A(?:Exited|Restarting) \((\d{1,3})\)/, status) do
      [_, code] -> String.to_integer(code)
      nil -> nil
    end
  end

  defp health(status) when is_binary(status) do
    case Regex.run(~r/\((healthy|unhealthy|health: starting)\)\z/, status) do
      [_, "health: starting"] -> "starting"
      [_, health] -> health
      nil -> nil
    end
  end

  defp health(_status), do: nil

  # What Docker's inspect adds: an out-of-memory kill, the error from a
  # start that failed, when it stopped, and a failing health check's last
  # output. Only what it knows.
  defp from_details(info, %{"State" => %{} = state}) do
    info
    |> put_new(:exit_code, details_exit_code(info, state["ExitCode"]))
    |> put_new(:oom_killed, if(state["OOMKilled"] == true, do: true))
    |> put_new(:error, text(state["Error"]))
    |> put_new(:finished_at, finished_at(info.state, state["FinishedAt"]))
    |> put_new(:health_output, health_output(state["Health"]))
  end

  defp from_details(info, _details), do: info

  defp details_exit_code(%{state: state}, code)
       when state != "running" and is_integer(code) and code > 0 and code < 256,
       do: code

  defp details_exit_code(_info, _code), do: nil

  # A running container's FinishedAt is from its last run.
  defp finished_at("running", _at), do: nil

  defp finished_at(_state, at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> if at.year > 1, do: DateTime.to_unix(at)
      {:error, _} -> nil
    end
  end

  defp finished_at(_state, _at), do: nil

  defp health_output(%{"Log" => [_ | _] = log}) do
    case List.last(log) do
      %{"Output" => output} -> text(output)
      _ -> nil
    end
  end

  defp health_output(_health), do: nil

  defp text(text) when is_binary(text) do
    text =
      text
      |> Text.scrub()
      |> String.replace(~r/[[:cntrl:]]/u, "")
      |> String.trim()

    {text, _cut} =
      text |> binary_part(0, min(byte_size(text), @max_text)) |> Text.split_incomplete()

    if text == "", do: nil, else: text
  end

  defp text(_text), do: nil

  defp put_new(info, _key, nil), do: info
  defp put_new(info, key, value), do: Map.put_new(info, key, value)

  # Ran to completion: an init or migration job that did its work and
  # exited. Docker's list only has the exit code in Status.
  defp completed?("exited", %{"Status" => "Exited (0)" <> _}), do: true
  defp completed?(_state, _container), do: false

  # running, stopped or partial. A container that ran to completion
  # doesn't count either way: it isn't down, and it isn't running.
  defp state(containers) do
    left = for {c, false} <- containers, do: c
    running = Enum.count(left, &(&1.state == "running"))

    cond do
      running == 0 -> "stopped"
      running == length(left) -> "running"
      true -> "partial"
    end
  end
end
