defmodule Foreman.Environments.NetSlots do
  @moduledoc """
  Address slots: the /30 an environment's VM gets from its box's address
  pool (index n is `<pool>.<n / 64>.<4 * (n % 64) + 2>` in the guest, on
  tap `fm-vm<n>`). The control plane hands them out, one per live
  environment across every box, so a VM keeps its tap, address and MACs
  when it moves to another box (protocol 11; older agents pick their own).
  """
  import Ecto.Query

  alias Foreman.Environments.Environment
  alias Foreman.Repo

  @slots 16_384

  @doc "The environment with a slot: the one it has, or the lowest one no live environment has."
  def ensure!(env, attempt \\ 0)

  def ensure!(%Environment{net_slot: slot} = env, _attempt) when is_integer(slot), do: env

  def ensure!(%Environment{} = env, attempt) do
    changeset =
      env
      |> Ecto.Changeset.change(net_slot: next_free())
      |> Ecto.Changeset.unique_constraint(:net_slot, name: :environments_live_net_slot_index)
      |> Ecto.Changeset.unique_constraint(:net_slot, name: :environments_net_slot_index)

    # Another box's create can take the same slot first.
    case Repo.update(changeset, mode: :savepoint) do
      {:ok, env} ->
        env

      {:error, _} when attempt < 5 ->
        ensure!(env, attempt + 1)

      {:error, changeset} ->
        raise Ecto.InvalidChangesetError, action: :update, changeset: changeset
    end
  end

  @doc "The lowest slot no live environment has."
  def next_free do
    used =
      Repo.all(
        from e in Environment,
          where: is_nil(e.destroyed_at) and not is_nil(e.net_slot),
          select: e.net_slot
      )
      |> MapSet.new()

    Enum.find(0..(@slots - 1), &(not MapSet.member?(used, &1))) ||
      raise "every address slot is taken"
  end
end
