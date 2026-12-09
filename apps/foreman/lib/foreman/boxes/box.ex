defmodule Foreman.Boxes.Box do
  @moduledoc """
  A machine running the Foreman agent. A box belongs to one user and only
  runs that user's environments unless shared with others.
  """
  use Foreman.Schema

  @policies ~w(allow warn refuse)
  @placement_states ~w(active cordoned draining)

  schema "boxes" do
    field :name, :string
    belongs_to :owner_user, Foreman.Accounts.User
    field :shared_user_ids, {:array, :string}, default: []
    field :public_key, :binary, redact: true
    field :agent_version, :string
    field :protocol_version, :integer
    field :feature_version, :string
    field :desired_agent_version, :string
    field :failed_agent_version, :string
    field :hostname, :string
    field :os, :string
    field :arch, :string
    field :capacity, :map
    field :capacity_policy, :string, default: "allow"
    # Contention past these fractions of capacity. CPU overcommit costs
    # little with VMs, memory overcommit can get a VM killed.
    field :cpu_threshold, :float, default: 0.9
    field :memory_threshold, :float, default: 0.9
    field :firewall, :string
    field :firewall_block_lan, :boolean
    field :firewall_default_bridge, :string
    field :reboot_required, :boolean
    field :reboot_packages, {:array, :string}, default: []
    field :livepatch, :boolean
    field :can_restart, :boolean, default: false
    field :boot_id, :string
    # A reboot waiting for the box's environments to be suspended
    # (Foreman.Boxes.Reboots), or nil.
    field :reboot_plan, :map
    # active, cordoned (no new environments) or draining (cordoned, with
    # its environments moving off). See Foreman.Boxes.cordon/2.
    field :placement_state, :string, default: "active"
    # Environments moved off other boxes can come here, whoever's they are.
    field :accepts_moves, :boolean, default: false
    # A drain under way (Foreman.Moves.drain/3): who asked, when, and the
    # environments it couldn't move and why.
    field :drain, :map
    # Protocol 11 (string keys): address and port moves come in on, and
    # cpu, cpu_flags, kernel, guest and pool, which a VM moving with its
    # memory has to match; protocol 14 adds agent_disk, the SHA-256 of the
    # box's agent disk. See Foreman.Boxes.move_group/1.
    field :move, :map
    # Protocol 6: whether it can run environment VMs (string keys: ready,
    # reason, nested, reflink).
    field :vm, :map
    field :last_seen_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    timestamps()
  end

  def policies, do: @policies
  def placement_states, do: @placement_states

  def settings_changeset(box, attrs) do
    box
    |> cast(attrs, [
      :name,
      :capacity_policy,
      :cpu_threshold,
      :memory_threshold,
      :desired_agent_version,
      :owner_user_id,
      :shared_user_ids,
      :accepts_moves
    ])
    |> validate_required([:name])
    |> validate_name()
    |> validate_inclusion(:capacity_policy, @policies)
    |> validate_required([:cpu_threshold, :memory_threshold])
    |> validate_number(:cpu_threshold, greater_than: 0, less_than_or_equal_to: 16)
    |> validate_number(:memory_threshold, greater_than: 0, less_than_or_equal_to: 4)
    |> validate_format(:desired_agent_version, ~r/\A\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?\z/)
    |> unique_constraint(:name)
  end

  def validate_name(changeset) do
    changeset
    |> validate_format(:name, ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/,
      message: "must be lowercase letters, digits and dashes"
    )
  end

  def usable_by?(%__MODULE__{revoked_at: revoked}, _user) when not is_nil(revoked), do: false
  def usable_by?(%__MODULE__{}, %{role: "admin"}), do: true
  def usable_by?(%__MODULE__{owner_user_id: id}, %{id: id}), do: true
  def usable_by?(%__MODULE__{shared_user_ids: ids}, %{id: id}), do: id in ids
end
