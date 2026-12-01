defmodule Foreman.Placement do
  @moduledoc """
  Auto placement: which box a new environment goes on when nobody picked
  one, or when the one it prefers can't take it right now.

  The boxes are the ones the person can use. A box can take the
  environment when it's online, can run environment VMs, and its
  capacity policy doesn't refuse it. Of those, boxes it fits on without
  passing a threshold come first, then (in order):

  1. a ready prebuild of the repo's branch, the biggest difference in how
     fast it starts;
  2. the most memory left once it's on there, counting what's already
     provisioned;
  3. the person's own box before one shared with them;
     (for a move, `moves_from:`, a box it can move to with its memory
     comes before all of these but fit);
  4. a box on bare metal before a nested one, which is slower;
  5. the box's name, so the choice doesn't change from one look to the
     next.
  """
  alias Foreman.{Boxes, Capacity, Environments, Prebuilds}
  alias Foreman.Boxes.Box

  @type verdict :: :ok | {:no, String.t()}

  @doc """
  Every box the user can use (or, with `for: :move`, could move one of
  their environments to), each with whether it can take a new
  environment of `repo` (`:ok` or `{:no, reason}`) and what Auto weighs,
  best first; the ones that can't take it last. `except:` leaves boxes
  out.
  """
  @spec rank(map(), map(), map(), String.t(), keyword()) :: [{Box.t(), verdict(), map()}]
  def rank(user, repo, limits, branch, opts \\ []) do
    except = Keyword.get(opts, :except, [])

    from = opts[:moves_from]

    opts
    |> candidates(user)
    |> Enum.reject(&(&1.id in except))
    |> Enum.map(&assess(&1, user, repo, limits, branch, from))
    |> Enum.sort_by(fn {box, verdict, info} -> sort_key(box, verdict, info) end)
  end

  # The boxes the user can use; for a move (`for: :move`), also the boxes
  # that take environments moved off others, whoever's they are.
  defp candidates(opts, user) do
    usable = Boxes.usable_boxes(%Foreman.Scope{user: user})

    if opts[:for] == :move do
      ids = MapSet.new(usable, & &1.id)
      usable ++ Enum.reject(Boxes.move_targets(), &MapSet.member?(ids, &1.id))
    else
      usable
    end
  end

  @doc """
  The best box for a new environment of `repo`: `{:ok, box, reason}`, or
  `{:error, message}` saying why no box can take it.
  """
  @spec pick(map(), map(), map(), String.t(), keyword()) ::
          {:ok, Box.t(), String.t()} | {:error, String.t()}
  def pick(user, repo, limits, branch, opts \\ []) do
    case rank(user, repo, limits, branch, opts) do
      [{box, :ok, info} | rest] ->
        {:ok, box, reason(info, Enum.count(rest, &match?({_, :ok, _}, &1)))}

      [] ->
        {:error, "No box can take it: you can't use any box yet."}

      ranked ->
        why = Enum.map_join(ranked, "; ", fn {box, {:no, why}, _} -> "#{box.name} #{why}" end)
        {:error, "No box can take it right now: #{why}."}
    end
  end

  @doc "Whether `box` can take a new environment of `repo` right now: `:ok` or `{:no, reason}`."
  def can_take(%Box{} = box, repo, limits) do
    {_box, verdict, _info} = assess(box, nil, repo, limits, nil, nil)
    verdict
  end

  # `from`: the box an environment is moving from (`moves_from:`), which
  # leaves out boxes that take no moves and puts boxes it can move to with
  # its memory first. What's moving onto a box counts as on it.
  defp assess(box, user, repo, limits, branch, from) do
    envs = Environments.live_for_box(box.id) ++ incoming(box.id)
    placement = Capacity.check_placement(box, envs, repo, limits)
    room = Capacity.room_after(box, envs, repo, limits)

    info = %{
      placement: placement,
      memory_left_mb: room.memory_mb,
      prebuild: branch != nil and Prebuilds.ready(repo, box.id, branch) != nil,
      own: user != nil and box.owner_user_id == user.id,
      nested: match?(%{"nested" => true}, box.vm),
      branch: branch,
      memory: from != nil and Boxes.move_kind(from, box) == :live
    }

    verdict =
      if from != nil and Boxes.move_kind(from, box) == nil,
        do: {:no, "takes no moves"},
        else: verdict(box, placement)

    {box, verdict, info}
  end

  defp incoming(box_id), do: Enum.map(Foreman.Moves.incoming(box_id), & &1.environment)

  defp verdict(box, placement) do
    cond do
      not Boxes.online?(box.id) -> {:no, "is offline"}
      box.placement_state == "draining" -> {:no, "is being drained"}
      box.placement_state == "cordoned" -> {:no, "is cordoned for maintenance"}
      problem = Boxes.vm_problem(box) -> {:no, vm_reason(problem)}
      match?({:refuse, _}, placement) -> {:no, "is full (#{elem(placement, 1)})"}
      true -> :ok
    end
  end

  defp vm_reason({:agent, _}), do: "needs its install script run again"
  defp vm_reason({:vm, reason}), do: "can't run environments (#{reason})"

  defp sort_key(box, :ok, info) do
    {0, fit(info.placement), if(info.memory, do: 0, else: 1), if(info.prebuild, do: 0, else: 1),
     -info.memory_left_mb, if(info.own, do: 0, else: 1), if(info.nested, do: 1, else: 0),
     box.name}
  end

  defp sort_key(box, {:no, _}, _info), do: {1, 0, 0, 0, 0, 0, 0, box.name}

  # Fits under the box's thresholds, past them but allowed, past them and
  # needing a confirmation.
  defp fit(:ok), do: 0
  defp fit({:contention, _}), do: 1
  defp fit({:warn, _}), do: 2

  defp reason(%{prebuild: true, branch: branch}, _others),
    do: "it has a ready prebuild of #{branch}"

  defp reason(_info, 0), do: "it's the only box that can take it"

  defp reason(%{memory_left_mb: left}, _others),
    do:
      "it has the most memory free (#{Float.round(max(left, 0) / 1024, 1)} GiB left after this one)"
end
