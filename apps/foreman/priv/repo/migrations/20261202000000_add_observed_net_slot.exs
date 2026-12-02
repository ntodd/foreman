defmodule Foreman.Repo.Migrations.AddObservedNetSlot do
  use Ecto.Migration

  def change do
    # The address slot the environment's VM holds on its box, as the box
    # last said (protocol 13). A VM started before the control plane gave
    # out slots picked its own, so it can differ from net_slot.
    alter table(:environments) do
      add :observed_net_slot, :integer
    end
  end
end
