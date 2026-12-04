defmodule Foreman.Repo.Migrations.AddPrebuildCommitSha do
  use Ecto.Migration

  def change do
    # The commit a prebuild was built from, as its box reported it. Boxes
    # on agents from before it don't say, so it can be empty.
    alter table(:prebuilds) do
      add :commit_sha, :string
    end
  end
end
