defmodule Foreman.Repo.Migrations.CreateMoves do
  use Ecto.Migration

  def change do
    # An environment moving from one box to another (Foreman.Moves): the
    # two boxes, why (someone asked, a drain, going back to the box it
    # prefers), how (cold, suspended or live), where it's got to, and the
    # secret the two agents prove themselves to each other with.
    create table(:moves, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :environment_id, references(:environments, type: :binary_id, on_delete: :delete_all),
        null: false

      add :from_box_id, references(:boxes, type: :binary_id, on_delete: :nilify_all)
      add :to_box_id, references(:boxes, type: :binary_id, on_delete: :nilify_all)
      add :user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :reason, :string, null: false
      add :mode, :string, null: false
      add :state, :string, null: false
      add :prior_state, :string
      add :start_after, :boolean, null: false, default: false
      add :prefer, :boolean, null: false, default: false
      add :token, :binary
      add :in_op_id, :binary_id
      add :out_op_id, :binary_id
      add :result, :map
      add :error, :string
      add :cleaned_up_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    # A drain under way: who asked, and the environments it couldn't move
    # and why.
    alter table(:boxes) do
      add :drain, :map
    end

    create index(:moves, [:environment_id])
    create index(:moves, [:from_box_id, :state])
    create index(:moves, [:to_box_id, :state])
  end
end
