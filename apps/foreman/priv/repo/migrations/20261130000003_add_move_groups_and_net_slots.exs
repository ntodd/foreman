defmodule Foreman.Repo.Migrations.AddMoveGroupsAndNetSlots do
  use Ecto.Migration

  def change do
    # What the box's agent says about moves (protocol 11): where they come
    # in, and the CPU, kernel, guest image and pool a VM moving with its
    # memory has to match.
    alter table(:boxes) do
      add :move, :map
    end

    # The /30 an environment's VM gets from its box's address pool, the
    # same on every box, so a VM keeps its address when it moves. One per
    # live environment, across all boxes.
    alter table(:environments) do
      add :net_slot, :integer
    end

    create unique_index(:environments, [:net_slot],
             where: "destroyed_at IS NULL AND net_slot IS NOT NULL",
             name: :environments_live_net_slot_index
           )
  end
end
