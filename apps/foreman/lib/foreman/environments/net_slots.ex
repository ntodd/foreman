defmodule Foreman.Environments.NetSlots do
  @moduledoc """
  Address slots: the /30 an environment's VM gets from its box's address
  pool (index n is `<pool>.<n / 64>.<4 * (n % 64) + 2>` in the guest, on
  tap `fm-vm<n>`). The control plane hands them out, one per live
  environment across every box, so a VM keeps its tap, address and MACs
  when it moves to another box (protocol 11; older agents pick their own).

  A VM started before then picked its own slot on its box, and a slot
  the control plane gives can be one a VM there already holds, in which
  case the box picks another. So boxes say which slot each VM holds
  (protocol 13, `observed_net_slot`), and that's the one that counts: an
  environment takes the slot its VM holds when no other environment has
  it, and no slot a VM holds is handed to anyone else.
  """
  import Ecto.Query

  alias Foreman.Environments.Environment
  alias Foreman.Repo

  @slots 16_384

  @doc """
  The environment with a slot: the one it has, else the one its VM holds
  if that's free, else the lowest free one.
  """
  def ensure!(env, attempt \\ 0)

  def ensure!(%Environment{net_slot: slot} = env, _attempt) when is_integer(slot), do: env

  def ensure!(%Environment{} = env, attempt) do
    slot =
      if is_integer(env.observed_net_slot) and not taken?(env.observed_net_slot, env.id),
        do: env.observed_net_slot,
        else: next_free()

    case put(env, slot) do
      {:ok, env} ->
        env

      # Another box's create can take the same slot first.
      {:error, _} when attempt < 5 ->
        ensure!(env, attempt + 1)

      {:error, changeset} ->
        raise Ecto.InvalidChangesetError, action: :update, changeset: changeset
    end
  end

  @doc """
  Records the slot the environment's box says its VM holds (nil: none),
  and gives the environment that slot when no other environment has it.
  """
  def observe(%Environment{} = env, slot) do
    env =
      if env.observed_net_slot == slot,
        do: env,
        else: env |> Ecto.Changeset.change(observed_net_slot: slot) |> Repo.update!()

    adopt(env, slot)
  end

  @doc """
  Gives the environment `slot`, the one its VM holds, unless another
  environment has it. Returns `{:ok, env}` or `:error`.
  """
  def adopt(%Environment{net_slot: slot} = env, slot), do: {:ok, env}
  def adopt(%Environment{} = env, nil), do: {:ok, env}

  def adopt(%Environment{} = env, slot) do
    if taken?(slot, env.id) do
      :error
    else
      case put(env, slot) do
        {:ok, env} -> {:ok, env}
        {:error, _} -> :error
      end
    end
  end

  @doc "Whether a live environment other than `env_id` has `slot`."
  def taken?(slot, env_id) do
    Repo.exists?(
      from e in Environment,
        where: is_nil(e.destroyed_at) and e.net_slot == ^slot and e.id != ^env_id
    )
  end

  @doc "The lowest slot no live environment has, nor its VM holds."
  def next_free do
    used =
      Repo.all(
        from e in Environment,
          where: is_nil(e.destroyed_at),
          select: [e.net_slot, e.observed_net_slot]
      )
      |> List.flatten()
      |> MapSet.new()

    Enum.find(0..(@slots - 1), &(not MapSet.member?(used, &1))) ||
      raise "every address slot is taken"
  end

  # Inside a transaction (a move being planned), a savepoint keeps a slot
  # someone else just took from aborting it. Outside one (inventory, an
  # environment's server) there's nothing to keep, and Postgres refuses a
  # savepoint there.
  defp put(env, slot) do
    opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

    env
    |> Ecto.Changeset.change(net_slot: slot)
    |> Ecto.Changeset.unique_constraint(:net_slot, name: :environments_live_net_slot_index)
    |> Ecto.Changeset.unique_constraint(:net_slot, name: :environments_net_slot_index)
    |> Repo.update(opts)
  end
end
