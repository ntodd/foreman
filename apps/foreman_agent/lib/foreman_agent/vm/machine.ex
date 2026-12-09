defmodule ForemanAgent.VM.Machine do
  @moduledoc """
  Starting, stopping and watching environment VMs. The box's
  implementation is `ForemanAgent.VM.Machine.Cloud` (Cloud Hypervisor,
  through the root helper); tests use one that runs a guest agent in the
  test's own VM.

  `spec` is `%{cpus, memory_mb, guest, agent_version, agent_disk}`: the
  size, the guest image's SHA-256, the agent release on the agent disk
  and the agent disk's SHA-256.
  """

  alias ForemanAgent.Config

  @type spec :: %{
          optional(:agent_disk) => String.t(),
          cpus: pos_integer(),
          memory_mb: pos_integer(),
          guest: String.t(),
          agent_version: String.t()
        }

  @doc "Whether this host has the helper required for a new boot or restore."
  @callback ready(Config.t()) :: :ok | {:error, String.t()}

  @doc "Initializes a private prebuild clone before publication."
  @callback adopt(String.t(), String.t(), String.t(), Config.t()) :: :ok | {:error, String.t()}

  @callback stop_adoption(String.t(), Config.t()) :: :ok | {:error, String.t()}

  @doc "VM unit state and, for a retained OOM kill, the Unix time of its exit."
  @callback inventory_state(String.t(), Config.t()) ::
              :running | :stopped | :unknown | {:oom_kill, integer()}

  @doc "Boots the VM from its disks."
  @callback boot(env_id :: String.t(), spec(), Config.t()) :: :ok | {:error, String.t()}

  @doc "Whether the VM is running."
  @callback running?(env_id :: String.t(), Config.t()) :: boolean()

  @doc "The running subset of the given VM ids, for periodic box reports."
  @callback running([String.t()], Config.t()) :: [String.t()]

  @doc """
  Pauses the VM, writes its memory and device state to `dir` (which
  mustn't exist yet), and stops it. On failure the VM carries on running.
  """
  @callback snapshot(env_id :: String.t(), dir :: Path.t(), Config.t()) ::
              :ok | {:error, String.t()}

  @doc "Starts the VM from its snapshot (the VM's `snapshot` directory), running."
  @callback restore(env_id :: String.t(), spec(), Config.t()) :: :ok | {:error, String.t()}

  @doc """
  Lets a running VM go on if something paused it and never let it go (a
  suspend cut short). `:ok` for one that wasn't paused.
  """
  @callback unpause(env_id :: String.t(), Config.t()) :: :ok | {:error, String.t()}

  @doc """
  Shuts the guest down, and stops the VM if it doesn't go within `timeout`
  (`:killed`).
  """
  @callback power_off(env_id :: String.t(), timeout(), Config.t()) ::
              :ok | :killed | {:error, String.t()}

  @doc "Stops the VM at once."
  @callback kill(env_id :: String.t(), Config.t()) :: :ok | {:error, String.t()}

  @doc """
  Holds an address slot for an environment whose VM arrived from another
  box, so it comes back on the tap and address it had there.
  """
  @callback reserve(env_id :: String.t(), slot :: non_neg_integer(), Config.t()) ::
              :ok | {:error, String.t()}

  @doc """
  Gets ready for a VM arriving running from another box (a live move):
  its address slot (`spec.net_slot`) and tap, and a VMM waiting to
  receive the migration on `migrate.sock` in the VM's directory.
  """
  @callback receive(env_id :: String.t(), spec(), Config.t()) :: :ok | {:error, String.t()}

  @doc "Stops the VM and gives back its tap and address."
  @callback release(env_id :: String.t(), Config.t()) :: :ok | {:error, String.t()}

  @doc """
  The address slot the environment's VM holds on this box, or nil when it
  holds none (or the helper couldn't say). A VM started before the
  control plane gave out slots picked its own, so this is the one place
  to learn it.
  """
  @callback net_slot(env_id :: String.t(), Config.t()) :: non_neg_integer() | nil

  @doc "Total CPU time (microseconds) and memory (bytes) of each running VM."
  @callback usage([String.t()], Config.t()) :: %{
              String.t() => %{cpu_usec: non_neg_integer(), memory_bytes: non_neg_integer()}
            }

  def impl(%Config{machine: machine}), do: machine
end
