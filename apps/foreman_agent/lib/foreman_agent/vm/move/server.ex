defmodule ForemanAgent.VM.Move.Server do
  @moduledoc """
  The box's side of receiving moves: one `foreman-move serve` process,
  opened when the first move is expected and closed once none has been
  for a while, listening on the box's move address
  (`ForemanAgent.VM.MoveReport.address/1`, at `move_port`).

  Each `env.move_in` registers what it expects and waits in its own
  process; the server passes it the events about its move. A
  `foreman-move` that exits fails every move it was taking in.
  """
  use GenServer

  alias ForemanAgent.VM.Move.Plane
  alias ForemanAgent.VM.MoveReport

  require Logger

  @idle :timer.minutes(5)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Registers `expect` and waits for its move to arrive (see `ForemanAgent.VM.Move.Transfer`)."
  def receive_move(config, expect, progress, timeout) do
    on_config = Map.get(expect, :on_config, fn _ -> {:error, "this move takes no VM config"} end)

    case GenServer.call(__MODULE__, {:expect, config, expect, self()}) do
      :ok -> await(expect.move_id, {progress, on_config}, timeout, config)
      {:error, _} = error -> error
    end
  end

  def cancel(_config, move_id) do
    if Process.whereis(__MODULE__), do: GenServer.cast(__MODULE__, {:cancel, move_id})
    :ok
  end

  @doc "Answers a moving VM's config (live moves): whether it may go on."
  def verdict(move_id, verdict), do: GenServer.cast(__MODULE__, {:verdict, move_id, verdict})

  defp await(move_id, {progress, on_config} = callbacks, timeout, config) do
    receive do
      {:move_event, ^move_id, %{"event" => "progress", "bytes" => bytes}}
      when is_integer(bytes) ->
        progress.(bytes)
        await(move_id, callbacks, timeout, config)

      {:move_event, ^move_id, %{"event" => "received"}} ->
        :ok

      {:move_event, ^move_id, %{"event" => "failed"} = event} ->
        {:error, event["reason"] || "the move failed"}

      # A live move's VM config, which has to be this VM's before the
      # migration goes on.
      {:move_event, ^move_id, %{"event" => "config"} = event} ->
        case on_config.(event["json"]) do
          :ok -> verdict(move_id, %{"ok" => true})
          {:error, reason} -> verdict(move_id, %{"ok" => false, "reason" => reason})
        end

        await(move_id, callbacks, timeout, config)

      {:move_event, ^move_id, _other} ->
        await(move_id, callbacks, timeout, config)
    after
      timeout ->
        cancel(config, move_id)
        {:error, "the environment didn't arrive in time"}
    end
  end

  # -- server ----------------------------------------------------------------

  @impl true
  def init(nil), do: {:ok, %{port: nil, waiters: %{}}}

  @impl true
  def handle_call({:expect, config, expect, waiter}, _from, state) do
    case ensure_port(config, state) do
      {:ok, state} ->
        expectation =
          Map.merge(
            %{
              "move_id" => expect.move_id,
              "token" => expect.token,
              "dir" => expect.dir,
              "files" => Enum.map(expect.files, &Plane.file/1),
              "mode" => expect.mode
            },
            Map.get(expect, :extra, %{})
          )

        Port.command(state.port, JSON.encode!(%{"expect" => expectation}) <> "\n")
        {:reply, :ok, %{state | waiters: Map.put(state.waiters, expect.move_id, waiter)}}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_cast({:cancel, move_id}, state) do
    if state.port, do: Port.command(state.port, JSON.encode!(%{"cancel" => move_id}) <> "\n")
    {:noreply, %{state | waiters: Map.delete(state.waiters, move_id)}, @idle}
  end

  def handle_cast({:verdict, move_id, verdict}, state) do
    if state.port do
      line = %{"verdict" => Map.put(verdict, "move_id", move_id)}
      Port.command(state.port, JSON.encode!(line) <> "\n")
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    case JSON.decode(line) do
      {:ok, %{"move_id" => move_id} = event} when is_binary(move_id) ->
        if waiter = state.waiters[move_id], do: send(waiter, {:move_event, move_id, event})
        done? = event["event"] in ["received", "failed"]
        waiters = if done?, do: Map.delete(state.waiters, move_id), else: state.waiters
        {:noreply, %{state | waiters: waiters}, @idle}

      _ ->
        {:noreply, state, @idle}
    end
  end

  def handle_info({port, {:data, {:noeol, _}}}, %{port: port} = state), do: {:noreply, state}

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("foreman-move serve exited with status #{status}")

    for {move_id, waiter} <- state.waiters,
        do:
          send(
            waiter,
            {:move_event, move_id, %{"event" => "failed", "reason" => "foreman-move stopped"}}
          )

    {:noreply, %{state | port: nil, waiters: %{}}}
  end

  # Nothing expected for a while: no need to listen.
  def handle_info(:timeout, %{waiters: waiters, port: port} = state)
      when waiters == %{} and not is_nil(port) do
    Port.close(port)
    {:noreply, %{state | port: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp ensure_port(_config, %{port: port} = state) when not is_nil(port), do: {:ok, state}

  defp ensure_port(config, state) do
    with {:ok, binary} <- Plane.binary(config),
         address when is_binary(address) <- MoveReport.address(config) do
      port =
        Port.open({:spawn_executable, binary}, [
          :binary,
          :exit_status,
          {:line, 1_048_576},
          args: ["serve"]
        ])

      Port.command(port, JSON.encode!(%{"listen" => "#{address}:#{config.move_port}"}) <> "\n")
      {:ok, %{state | port: port}}
    else
      nil -> {:error, "this box has no tailnet address to take moves on"}
      {:error, _} = error -> error
    end
  end
end
