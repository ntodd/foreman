defmodule Foreman.Repo.Migrations.AddEnvironmentBoxPreferences do
  use Ecto.Migration

  def change do
    # The box an environment should live on (nil: Auto, wherever fits
    # best), apart from the box it's on now (box_id). They differ when it
    # had to go elsewhere; return_home says whether Foreman moves it back
    # on its own once it can (it put it elsewhere itself), or waits for
    # someone to (someone moved it).
    alter table(:environments) do
      add :preferred_box_id, references(:boxes, type: :binary_id, on_delete: :nilify_all)
      add :return_home, :boolean, null: false, default: false
    end

    create index(:environments, [:preferred_box_id])

    # Every environment so far was put on the box someone picked.
    execute "UPDATE environments SET preferred_box_id = box_id", ""
  end
end
