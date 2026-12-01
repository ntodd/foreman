defmodule Foreman.Repo.Migrations.AddBoxPlacementState do
  use Ecto.Migration

  def change do
    # active: takes new environments. cordoned: takes none while it's
    # looked after, and what's on it carries on. draining: cordoned, with
    # its environments moving off.
    #
    # accepts_moves: environments moved off other boxes (a drain, say) can
    # go here, whoever they belong to, without sharing the box for new ones.
    alter table(:boxes) do
      add :placement_state, :string, null: false, default: "active"
      add :accepts_moves, :boolean, null: false, default: false
    end
  end
end
