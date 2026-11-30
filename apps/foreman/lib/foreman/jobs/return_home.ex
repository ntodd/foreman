defmodule Foreman.Jobs.ReturnHome do
  @moduledoc """
  Every few minutes, moves environments Foreman moved away back to the
  box they prefer, once it can have them (`Foreman.Moves.return_home/1`):
  a box can come back, or free up room, without anything else noticing.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  @impl true
  def perform(%Oban.Job{}), do: Foreman.Moves.return_home()
end
