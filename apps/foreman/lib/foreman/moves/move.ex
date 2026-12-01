defmodule Foreman.Moves.Move do
  @moduledoc """
  An environment moving from one box to another. See `Foreman.Moves`.

  `state`:

  - `stopping`: a running environment moving cold, waiting for its stop
  - `moving`: both boxes have their command and are at it
  - `moved`: done; the environment is on the box it went to
  - `failed`: it didn't happen; the environment is where it was
  """
  use Foreman.Schema

  @reasons ~w(manual drain return placement)
  @modes ~w(cold suspended live)
  @states ~w(stopping moving moved failed)

  schema "moves" do
    belongs_to :environment, Foreman.Environments.Environment
    belongs_to :from_box, Foreman.Boxes.Box
    belongs_to :to_box, Foreman.Boxes.Box
    belongs_to :user, Foreman.Accounts.User
    field :reason, :string
    field :mode, :string
    field :state, :string
    field :prior_state, :string
    field :start_after, :boolean, default: false
    field :prefer, :boolean, default: false
    field :token, Foreman.Encrypted.Binary, redact: true
    field :in_op_id, :binary_id
    field :out_op_id, :binary_id
    field :result, :map
    field :error, :string
    field :cleaned_up_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  def reasons, do: @reasons
  def modes, do: @modes
  def states, do: @states

  def active?(%__MODULE__{state: state}), do: state in ["stopping", "moving"]
end
