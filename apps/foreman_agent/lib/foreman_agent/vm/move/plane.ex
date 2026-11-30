defmodule ForemanAgent.VM.Move.Plane do
  @moduledoc """
  `ForemanAgent.VM.Move.Transfer` on a box: `foreman-move`, the program
  the agent release carries (`priv/tools/vm/foreman-move`, built from
  `cli/cmd/foreman-move`). It talks JSON lines on its standard input and
  output, so secrets never reach its command line.

  The box receives moves with one `foreman-move serve` process, started
  when the first move is expected (`ForemanAgent.VM.Move.Server`) and
  listening on the box's move address; each send is a `foreman-move send`
  of its own.
  """
  @behaviour ForemanAgent.VM.Move.Transfer

  alias ForemanAgent.VM.Move.Server

  @impl true
  def receive_move(config, expect, progress, timeout),
    do: Server.receive_move(config, expect, progress, timeout)

  @impl true
  def cancel(config, move_id), do: Server.cancel(config, move_id)

  @impl true
  def send_move(config, plan, progress) do
    with {:ok, binary} <- binary(config) do
      port =
        Port.open({:spawn_executable, binary}, [
          :binary,
          :exit_status,
          {:line, 1_048_576},
          args: ["send"]
        ])

      Port.command(port, JSON.encode!(send_config(plan)) <> "\n")
      await_send(port, progress, nil)
    end
  end

  defp send_config(plan) do
    %{
      "connect" => plan.connect,
      "move_id" => plan.move_id,
      "token" => plan.token,
      "dir" => plan.dir,
      "files" => Enum.map(plan.files, &file/1),
      "mode" => plan.mode
    }
    |> Map.merge(Map.get(plan, :extra, %{}))
  end

  @doc false
  def file(%{name: name, base: base}), do: %{"name" => name, "base" => base}
  def file(%{name: name}), do: %{"name" => name}

  defp await_send(port, progress, outcome) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode(line) do
          {:ok, %{"event" => "progress", "bytes" => bytes}} when is_integer(bytes) ->
            progress.(bytes)
            await_send(port, progress, outcome)

          {:ok, %{"event" => "sent"} = event} ->
            timing = Map.take(event, ["pause_ms", "final_sync_ms"])
            await_send(port, progress, if(timing == %{}, do: :ok, else: {:ok, timing}))

          {:ok, %{"event" => "failed", "reason" => reason, "handover" => true}}
          when is_binary(reason) ->
            await_send(port, progress, {:error, reason, %{"handover" => true}})

          {:ok, %{"event" => "failed", "reason" => reason}} when is_binary(reason) ->
            await_send(port, progress, {:error, reason})

          _ ->
            await_send(port, progress, outcome)
        end

      {^port, {:data, {:noeol, _}}} ->
        await_send(port, progress, outcome)

      {^port, {:exit_status, 0}} ->
        outcome || :ok

      {^port, {:exit_status, status}} ->
        outcome || {:error, "foreman-move send exited with status #{status}"}
    end
  end

  @doc "The foreman-move program: the release's, or `move_binary` when it's set."
  def binary(config) do
    path =
      config.move_binary ||
        Application.app_dir(:foreman_agent, "priv/tools/vm/foreman-move")

    if File.exists?(path),
      do: {:ok, path},
      else: {:error, "this agent release has no foreman-move, so it can't move environments"}
  end
end
