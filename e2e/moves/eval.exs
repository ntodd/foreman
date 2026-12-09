# Helpers e2e/moves/run.sh calls inside the control plane image, on top of
# e2e/linux/eval.exs:
#   bin/foreman eval 'Code.eval_file("/e2e/linux/eval.exs"); Code.eval_file("/e2e/moves/eval.exs"); E2EMoves.boxes()'
defmodule E2EMoves do
  import Ecto.Query

  alias Foreman.{Boxes, Repo}
  alias Foreman.Environments.Environment
  alias Foreman.Moves.Move

  def boxes do
    E2E.admin()

    for box <- Repo.all(from b in Boxes.Box, where: is_nil(b.revoked_at), order_by: b.name) do
      vm = box.vm || %{}
      move = box.move || %{}

      IO.puts(
        # Not Boxes.online?/1: this runs in its own VM, which has no agents.
        "BOX #{box.name} id=#{box.id} joined=#{not is_nil(box.last_seen_at)} ready=#{vm["ready"]} " <>
          "state=#{box.placement_state} move=#{Boxes.move_address(box)} group=#{Boxes.move_group(box)} " <>
          "pool=#{move["pool"]} reason=#{inspect(vm["reason"])}"
      )
    end
  end

  # Where an environment is and what it's doing: "ENV <slug> box=<name> observed=... moving=<state>".
  def env(slug) do
    E2E.admin()
    env = Repo.get_by!(Environment, slug: slug) |> Repo.preload([:box, :preferred_box])
    move = Repo.one(from m in Move, where: m.environment_id == ^env.id, order_by: [desc: m.inserted_at], limit: 1)

    IO.puts(
      "ENV #{env.slug} id=#{env.id} box=#{env.box.name} preferred=#{env.preferred_box && env.preferred_box.name} " <>
        "observed=#{env.observed_state} desired=#{env.desired_state} return=#{env.return_home} slot=#{env.net_slot} " <>
        "disk=#{env.observed_agent_disk} " <>
        "move=#{move && move.state} mode=#{move && move.mode} error=#{inspect(move && move.error)} " <>
        "msg=#{inspect(env.status_message)}"
    )
  end

  # An environment's latest operations, with the box each went to and the
  # end of its log: what a stuck move is waiting on.
  def ops(slug) do
    E2E.admin()
    env = Repo.get_by!(Environment, slug: slug)

    for op <- env.id |> Foreman.Operations.list_for_environment(8) |> Enum.reverse() do
      box = op.box_id && Repo.get(Boxes.Box, op.box_id)

      IO.puts(
        "OP #{op.action} box=#{box && box.name} status=#{op.status} " <>
          "dispatched=#{op.dispatched_at} finished=#{op.finished_at} error=#{inspect(op.error)}"
      )

      op |> Foreman.Operations.log() |> to_string() |> String.split("\n") |> Enum.take(-6) |> Enum.each(&IO.puts("    " <> &1))
    end
  end

  # Each finished move of an environment, as JSON lines for the benchmark:
  # how long the whole move took, and its transfer.
  def bench(slug) do
    E2E.admin()
    env = Repo.get_by!(Environment, slug: slug)

    for move <- Repo.all(from m in Move, where: m.environment_id == ^env.id and m.state == "moved", order_by: m.inserted_at) do
      out = move.out_op_id && Repo.get(Foreman.Operations.Operation, move.out_op_id)

      transfer =
        if out && out.dispatched_at && out.finished_at,
          do: DateTime.diff(out.finished_at, out.dispatched_at, :millisecond)

      IO.puts(
        "BENCH " <>
          JSON.encode!(%{
            slug: slug,
            mode: move.mode,
            reason: move.reason,
            total_ms: DateTime.diff(move.finished_at, move.inserted_at, :millisecond),
            transfer_ms: transfer,
            result: move.result
          })
      )
    end
  end
end
