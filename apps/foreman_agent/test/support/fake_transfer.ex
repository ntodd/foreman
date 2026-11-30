defmodule ForemanAgent.Test.FakeTransfer do
  @moduledoc """
  `ForemanAgent.VM.Move.Transfer` for tests: both boxes are this VM. A
  box receiving a move registers what it expects; the box sending it
  copies the files from its VM's directory into the receiver's, checking
  the token and the file names as the real thing does. `fail_next/1`
  makes the next send fail with a message.
  """
  @behaviour ForemanAgent.VM.Move.Transfer

  alias ForemanAgent.Test.FakeMachine

  @table __MODULE__

  defp table do
    if :ets.whereis(@table) == :undefined do
      owner = spawn(fn -> Process.sleep(:infinity) end)

      try do
        :ets.new(@table, [:named_table, :public, heir: owner])
      rescue
        ArgumentError -> :ok
      end
    end

    @table
  end

  def fail_next(message), do: :ets.insert(table(), {:fail_next, message})

  @doc "The config a live move's source VMM sends, which the receiver is asked about."
  def next_config(config), do: :ets.insert(table(), {:next_config, config})

  @doc "The next live move loses the other box after the switch."
  def fail_after_handover(message), do: :ets.insert(table(), {:fail_after_handover, message})

  @impl true
  def receive_move(_config, expect, _progress, timeout) do
    :ets.insert(table(), {{:expect, expect.move_id}, expect, self()})

    receive do
      {:fake_transfer, move_id, result} when move_id == expect.move_id -> result
    after
      timeout -> {:error, "nothing arrived"}
    end
  after
    :ets.delete(table(), {:expect, expect.move_id})
  end

  @impl true
  def send_move(_config, plan, progress) do
    with {:ok, expect, waiter} <- expectation(plan.move_id, 40),
         :ok <- check_token(plan, expect),
         :ok <- check_fail(),
         :ok <- copy(plan, expect, progress),
         :ok <- migrate(plan, expect) do
      if plan.mode == "live", do: FakeMachine.arrive(Path.basename(expect.dir))
      send(waiter, {:fake_transfer, plan.move_id, :ok})
      if plan.mode == "live", do: {:ok, %{"pause_ms" => 5, "final_sync_ms" => 1}}, else: :ok
    else
      {:error, message, result} ->
        notify(plan.move_id, message)
        {:error, message, result}

      {:error, message} = error ->
        notify(plan.move_id, message)
        error
    end
  end

  defp notify(move_id, message) do
    with {:ok, _expect, waiter} <- expectation(move_id, 0),
         do: send(waiter, {:fake_transfer, move_id, {:error, message}})
  end

  # A live move: the receiver is asked about the VM's config, and the
  # switch can go wrong after the fact.
  defp migrate(%{mode: "live"}, expect) do
    config =
      case :ets.take(table(), :next_config) do
        [{:next_config, config}] -> config
        [] -> %{}
      end

    case expect.on_config.(config) do
      :ok -> after_handover()
      {:error, reason} -> {:error, "destination: " <> reason}
    end
  end

  defp migrate(_plan, _expect), do: :ok

  defp after_handover do
    case :ets.take(table(), :fail_after_handover) do
      [{_, message}] -> {:error, message, %{"handover" => true}}
      [] -> :ok
    end
  end

  @impl true
  def cancel(_config, move_id) do
    case expectation(move_id, 0) do
      {:ok, _expect, waiter} -> send(waiter, {:fake_transfer, move_id, {:error, "cancelled"}})
      _ -> :ok
    end

    :ok
  end

  defp expectation(move_id, tries) do
    case :ets.lookup(table(), {:expect, move_id}) do
      [{_, expect, waiter}] ->
        {:ok, expect, waiter}

      [] when tries > 0 ->
        Process.sleep(25)
        expectation(move_id, tries - 1)

      [] ->
        {:error, "the other box isn't expecting this move"}
    end
  end

  defp check_token(%{token: token}, %{token: token}), do: :ok
  defp check_token(_plan, _expect), do: {:error, "the other box didn't accept this box's proof"}

  defp check_fail do
    case :ets.take(table(), :fail_next) do
      [{:fail_next, message}] -> {:error, message}
      [] -> :ok
    end
  end

  defp copy(plan, expect, progress) do
    allowed = MapSet.new(expect.files, & &1.name)

    Enum.reduce_while(plan.files, :ok, fn %{name: name}, :ok ->
      if MapSet.member?(allowed, name) do
        dest = Path.join(expect.dir, name)
        File.mkdir_p!(Path.dirname(dest))
        File.cp!(Path.join(plan.dir, name), dest)
        progress.(File.stat!(dest).size)
        {:cont, :ok}
      else
        {:halt, {:error, "the other box doesn't expect #{name}"}}
      end
    end)
  end
end
