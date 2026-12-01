defmodule Foreman.Repo.Migrations.AddBoxRebootPlans do
  use Ecto.Migration

  def change do
    # A reboot an admin asked for with the box's running environments
    # suspended first (Foreman.Boxes.Reboots): who asked, when, the boot
    # it was asked on, and the box.restart operation once that's sent.
    alter table(:boxes) do
      add :reboot_plan, :map
    end
  end
end
