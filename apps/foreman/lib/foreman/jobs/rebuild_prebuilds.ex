defmodule Foreman.Jobs.RebuildPrebuilds do
  @moduledoc """
  Every 15 minutes, a few minutes after the repo sync, builds the
  prebuilds that are due again: their build's files changed on the
  default branch, or it's their nightly build (`Foreman.Prebuilds.rebuild_due/1`).
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 600]

  @impl true
  def perform(%Oban.Job{}) do
    Foreman.Prebuilds.rebuild_due()
    :ok
  end
end
