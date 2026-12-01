defmodule Foreman.Jobs.RebootDeadline do
  @moduledoc """
  Reboots a box whose reboot plan (`Foreman.Boxes.Reboots`) is still
  waiting for its environments' suspends after
  `Foreman.Boxes.Reboots.deadline_s/0`. A suspend that hangs shouldn't
  keep the box from its reboot: what didn't get suspended boots afresh
  afterwards, as it would have without the plan. `requested_at` names
  the plan, so a deadline left from an earlier one does nothing.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  @impl true
  def perform(%Oban.Job{args: %{"box_id" => box_id, "requested_at" => requested_at}}),
    do: Foreman.Boxes.Reboots.deadline(box_id, requested_at)
end
