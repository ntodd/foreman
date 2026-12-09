defmodule ForemanProtocol.Event do
  @moduledoc """
  An event an agent sends to the control plane: operation progress and
  results, box inventory, stats and metrics, and observed environment state.
  """

  alias ForemanProtocol.Schema

  @enforce_keys [:type, :payload]
  defstruct [:type, :payload]

  @type t :: %__MODULE__{type: String.t(), payload: map()}

  # suspended: protocol 6, an environment whose VM is saved to disk.
  @env_states ["running", "stopped", "suspended", "partial", "missing"]

  # A container in an environment. Protocol 12 adds what's wrong with one
  # that isn't running or is failing its health check: the exit code of
  # one that stopped or keeps restarting, an out-of-memory kill, Docker's
  # error for one that couldn't start, when it stopped (Unix seconds), and
  # the last output of a failing health check. The agent leaves out what
  # it doesn't know.
  @container {:object,
              id: {:string, required: true},
              service: {:string, required: true},
              state: {:string, required: true},
              exit_code: {:integer, []},
              oom_killed: {:boolean, []},
              error: {:string, []},
              finished_at: {:integer, []},
              health: {{:enum, ~w(starting healthy unhealthy)}, []},
              health_output: {:string, []}}

  # Protocol 12: why the box couldn't see inside an environment's VM, which
  # it reports as partial. vm_unknown: it couldn't read the VM's state.
  # guest_unreachable: the agent in the VM didn't answer (`detail` says
  # how: timeout, not_connected, disconnected). guest_error: it answered
  # with an error (`detail`). guest_invalid: its answer couldn't be used.
  @reasons ~w(vm_unknown guest_unreachable guest_error guest_invalid)

  @specs %{
    "op.accepted" => [op_id: {:uuid, required: true}],
    "op.log" => [
      op_id: {:uuid, required: true},
      stream: {{:enum, ["stdout", "stderr", "info"]}, required: true},
      data: {:text, required: true}
    ],
    "op.result" => [
      op_id: {:uuid, required: true},
      status: {{:enum, ["ok", "error"]}, required: true},
      result: {:json, default: %{}},
      error: {:text, []}
    ],
    # Live samples only. Missing guests could not be observed. An empty
    # list means the agent observed no running containers in that guest.
    "box.workspaces" => [
      since_join_ms: {:integer, required: true},
      environments: {{:map_of, :uuid, {:list, :string}}, required: true}
    ],
    # Protocol 13: `net_slot`, the address slot the VM holds on this box.
    # Protocol 14: `agent_disk`, the SHA-256 of the agent disk the VM
    # booted with, for a VM that's running or suspended.
    "box.inventory" => [
      environments:
        {{:list,
          {:object,
           env_id: {:uuid, required: true},
           slug: {:slug, required: true},
           state: {{:enum, @env_states}, required: true},
           vm_size:
             {{:object,
               cpus: {:positive_integer, required: true},
               memory_mb: {:positive_integer, required: true}}, []},
           reason: {{:enum, @reasons}, []},
           detail: {:string, []},
           net_slot: {:net_slot, []},
           agent_disk: {:sha256, []},
           containers: {{:list, @container}, default: []}}}, required: true}
    ],
    # The box's firewall, when it changes between joins (see the join's
    # fields of the same names).
    "box.firewall" => [
      firewall: {{:enum, ~w(active outdated missing)}, required: true},
      firewall_block_lan: {:boolean, []},
      firewall_default_bridge: {{:enum, ~w(filtered reaches_tailnet)}, []}
    ],
    # Whether the box needs a reboot (its /run/reboot-required), the
    # packages that asked for it, and whether a livepatch is applied to
    # the running kernel. After every join and when it changes. Protocol
    # 5: whether the agent can reboot the box (box.restart), and the boot
    # it's on (the kernel's boot_id).
    "box.reboot" => [
      required: {:boolean, required: true},
      packages: {{:list, :string}, default: []},
      livepatch: {:boolean, default: false},
      can_restart: {:boolean, default: false},
      boot_id: {:uuid, []}
    ],
    "box.stats" => [
      capacity:
        {{:object,
          cpus: {:number, required: true},
          memory_mb: {:number, required: true},
          disk_mb: {:number, default: 0},
          disk_free_mb: {:number, default: 0}}, required: true},
      environments:
        {{:map_of, :uuid,
          {:object, cpu_percent: {:number, default: 0}, memory_mb: {:number, default: 0}}},
         default: %{}}
    ],
    # The TCP ports listening in each running environment's devcontainer
    # that its tailnet address reaches, when they change and after every
    # join. `process` is the listener's name (its comm) when the agent
    # could find it. An empty list means nothing is listening; an
    # environment that isn't running is left out.
    "box.ports" => [
      environments:
        {{:map_of, :uuid,
          {:list, {:object, port: {:port, required: true}, process: {:process, []}}}},
         required: true}
    ],
    # VM unit exits that systemd attributed to the OOM killer, in Unix seconds.
    "box.vm_oom" => [environments: {{:map_of, :uuid, :integer}, required: true}],
    # Processes the kernel's OOM killer ended inside an environment's VM,
    # which keeps running: when the box saw them on the VM's console (Unix
    # seconds), and the names (comm) it could read there.
    "box.guest_oom" => [
      environments:
        {{:map_of, :uuid,
          {:object, at: {:integer, required: true}, processes: {{:list, :process}, default: []}}},
         required: true}
    ],
    # Host-wide usage, sampled every few seconds. `at` is the agent's
    # Unix time in seconds; cpu_percent is of the whole box (0-100).
    "box.metrics" => [
      at: {:integer, required: true},
      cpu_percent: {:number, required: true},
      load1: {:number, default: 0},
      memory_total_mb: {:integer, required: true},
      memory_used_mb: {:integer, required: true},
      swap_total_mb: {:integer, default: 0},
      swap_used_mb: {:integer, default: 0},
      disk_total_mb: {:integer, required: true},
      disk_used_mb: {:integer, required: true}
    ],
    "env.state" => [
      env_id: {:uuid, required: true},
      state: {{:enum, @env_states}, required: true}
    ]
  }

  def types, do: Map.keys(@specs)
  def env_states, do: @env_states

  @doc "The schema of a container in `box.inventory`, for the box to check a guest's with."
  def container_spec, do: @container

  @spec new(String.t(), map()) :: {:ok, t()} | {:error, term()}
  def new(type, payload) do
    case Map.fetch(@specs, type) do
      {:ok, spec} ->
        with {:ok, payload} <- Schema.cast(payload, spec) do
          {:ok, %__MODULE__{type: type, payload: payload}}
        end

      :error ->
        {:error, {:unknown_type, type}}
    end
  end

  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{type: type, payload: payload}) do
    %{"type" => type, "payload" => Schema.dump(payload, Map.fetch!(@specs, type))}
  end

  @spec from_wire(term()) :: {:ok, t()} | {:error, term()}
  def from_wire(%{"type" => type, "payload" => payload}) when is_binary(type),
    do: new(type, payload)

  def from_wire(_), do: {:error, :malformed}
end
