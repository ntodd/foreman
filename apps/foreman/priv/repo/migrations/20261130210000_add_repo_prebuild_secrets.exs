defmodule Foreman.Repo.Migrations.AddRepoPrebuildSecrets do
  use Ecto.Migration

  def change do
    # Whether the repo's prebuilds get its secrets and its owner's (never a
    # user's or an environment's). Off unless an admin turns it on.
    alter table(:repos) do
      add :prebuild_secrets, :boolean, null: false, default: false
    end
  end
end
