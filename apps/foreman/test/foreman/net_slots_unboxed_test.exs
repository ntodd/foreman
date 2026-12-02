defmodule Foreman.NetSlotsUnboxedTest do
  @moduledoc """
  Address slots are saved from a box's inventory and from the
  environment's server, neither of them in a transaction. The sandbox
  runs every other test inside one, which hid a save that only works in
  a transaction: on Postgres it raised "transaction is not started" and
  took the box's channel down with every inventory.
  """
  use ExUnit.Case

  alias Ecto.Adapters.SQL.Sandbox
  alias Foreman.{Environments, Repo}
  alias Foreman.Environments.{Environment, NetSlots}

  import Foreman.Fixtures

  @moduletag skip:
               Foreman.Repo.database() != "postgres" &&
                 "SQLite doesn't refuse a savepoint outside a transaction"

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    user = user_fixture()
    repo = repo_fixture()
    box = box_fixture(owner_user_id: user.id, protocol_version: 13)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        import Ecto.Query
        Repo.delete_all(from e in Environment, where: e.box_id == ^box.id)
        Repo.delete!(box)
        Repo.delete!(repo)
        Repo.delete!(repo.owner)
        Repo.delete!(user)
      end)
    end)

    %{user: user, repo: repo, box: box}
  end

  defp free_slot do
    # Clear of every other environment, whatever's left in this database.
    NetSlots.next_free() + 100
  end

  test "a box's inventory saves the slot its VM holds", ctx do
    env = environment_fixture(user: ctx.user, repo: ctx.repo, box: ctx.box)
    slot = free_slot()
    entry = %{env_id: env.id, slug: env.slug, state: "running", containers: [], net_slot: slot}

    refute Repo.in_transaction?()
    :ok = Environments.reconcile_inventory(ctx.box.id, [entry])
    assert %{observed_net_slot: ^slot, net_slot: ^slot} = Repo.reload!(env)
  end

  test "ensure!/1 gives a slot outside a transaction", ctx do
    env = environment_fixture(user: ctx.user, repo: ctx.repo, box: ctx.box)
    refute Repo.in_transaction?()
    assert is_integer(NetSlots.ensure!(env).net_slot)
  end
end
