defmodule Foreman.Repo.Migrations.AddObservedAgentDisk do
  use Ecto.Migration

  def change do
    # The SHA-256 of the agent disk the environment's VM booted with, as
    # its box last said (protocol 14). A VM moves with its memory only to
    # a box whose agent disk has the same bytes.
    alter table(:environments) do
      add :observed_agent_disk, :string, size: 64
    end
  end
end
