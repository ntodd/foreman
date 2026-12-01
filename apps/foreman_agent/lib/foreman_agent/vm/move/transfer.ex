defmodule ForemanAgent.VM.Move.Transfer do
  @moduledoc """
  What carries an environment's VM between two boxes (see
  `ForemanAgent.VM.Move`): the box's implementation is
  `ForemanAgent.VM.Move.Plane`, the `foreman-move` program the agent
  release carries; tests use one inside the test's own VM.

  An expectation (`receive_move/4`) and a plan (`send_move/3`) both have
  `move_id`, `token` (the move's secret, base64), `dir` (where the files
  are written, or read from), `files` (`[%{name: ..., base: path}]`; a
  base is a file the receiver already has, which the sender's copy
  differs from in few places) and `mode`. A plan also has `connect`, the
  other box's `address:port`. A live move's expectation has `on_config`,
  asked about the VM's config before it's let in (`:ok` or `{:error,
  reason}`); both have `extra`, fields of their own for foreman-move.
  """

  @type file :: %{required(:name) => String.t(), optional(:base) => Path.t()}

  @doc "Waits for the move to arrive in `expect.dir`: `:ok`, or why it didn't."
  @callback receive_move(ForemanAgent.Config.t(), map(), (non_neg_integer() -> any()), timeout()) ::
              :ok | {:error, String.t()}

  @doc """
  Sends the move to the other box: `:ok` once it has everything, or for
  a live move `{:ok, %{"pause_ms" => ..., "final_sync_ms" => ...}}`. A
  live move that fails after the switch says `%{"handover" => true}`: the
  VM here must not run again.
  """
  @callback send_move(ForemanAgent.Config.t(), map(), (non_neg_integer() -> any())) ::
              :ok | {:ok, map()} | {:error, String.t()} | {:error, String.t(), map()}

  @doc "Stops waiting for a move, and whatever of it was arriving."
  @callback cancel(ForemanAgent.Config.t(), String.t()) :: :ok

  def impl(%ForemanAgent.Config{move_transfer: transfer}), do: transfer
end
