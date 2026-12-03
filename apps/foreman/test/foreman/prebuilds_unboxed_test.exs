defmodule Foreman.PrebuildsUnboxedTest do
  @moduledoc """
  Automatic prebuilds start from an Oban job, outside any transaction.
  The sandbox runs every other test inside one, which would hide a lock
  or savepoint that only works in a transaction, so this one runs on
  Postgres without it.
  """
  use ExUnit.Case

  import Ecto.Query
  import Foreman.Fixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Foreman.{Prebuilds, Repo}
  alias Foreman.Operations.Operation
  alias Foreman.Prebuilds.Prebuild

  @moduletag skip:
               Foreman.Repo.database() != "postgres" &&
                 "SQLite doesn't refuse a lock or savepoint outside a transaction"

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    repo = repo_fixture()
    box = box_fixture(vm: %{"ready" => true})
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from o in Operation, where: o.box_id == ^box.id)
        Repo.delete_all(from p in Prebuild, where: p.box_id == ^box.id)
        Repo.delete!(box)
        Repo.delete!(repo)
        Repo.delete!(repo.owner)
      end)
    end)

    %{repo: repo, box: box}
  end

  test "a nightly build starts outside a transaction", %{repo: repo, box: box} do
    Repo.insert!(%Prebuild{
      repo_id: repo.id,
      box_id: box.id,
      branch: repo.default_branch,
      config_path: repo.devcontainer_path,
      status: "ready",
      built_at: ~U[2026-12-02 10:20:00.000000Z],
      inserted_at: ~U[2026-12-02 10:00:00.000000Z]
    })

    refute Repo.in_transaction?()
    started = Prebuilds.rebuild_due(~U[2026-12-03 08:30:00.000000Z])
    assert [{repo_id, box_id, :nightly}] = Enum.filter(started, &(elem(&1, 1) == box.id))
    assert {repo_id, box_id} == {repo.id, box.id}
    assert_receive {:dispatch, %ForemanProtocol.Command{type: "box.prebuild"}}
  end
end
