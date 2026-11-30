defmodule ForemanProtocol.Command do
  @moduledoc """
  A command the control plane sends to an agent.

  The vocabulary is fixed (see `types/0`). There is no generic `exec`:
  every command maps to one code path on the agent, and every payload is
  validated against its spec on both sides of the socket.
  """

  alias ForemanProtocol.Schema

  @enforce_keys [:op_id, :type, :payload]
  defstruct [:op_id, :type, :payload]

  @type t :: %__MODULE__{op_id: String.t(), type: String.t(), payload: map()}

  @env [env_id: {:uuid, required: true}, slug: {:slug, required: true}]

  @registry_auth {{:list,
                   {:object,
                    host: {:hostname, required: true},
                    username: {:string, required: true},
                    token: {:string, required: true}}}, []}

  @up_spec @env ++
             [
               repo: {:repo, required: true},
               clone_url: {:git_url, required: true},
               branch: {:git_ref, required: true},
               config_path: {:relative_path, default: ".devcontainer/devcontainer.json"},
               files: {:files, default: %{}},
               compose_env: {:env_map, default: %{}},
               limits:
                 {{:object, cpus: {:positive_number, []}, memory_mb: {:integer, []}},
                  default: %{}},
               dotfiles:
                 {{:object,
                   repository: {:https_url, required: true},
                   install_command: {:string, []},
                   target_path: {:string, []}}, []},
               # Protocol 3, and absent unless the user has features.
               features: {ForemanProtocol.Feature.type(), []},
               tailscale:
                 {{:object,
                   enabled: {:boolean, default: false}, tags: {{:list, :ts_tag}, default: []}},
                  default: %{}},
               registry_auth: @registry_auth,
               # Protocol 11: the VM's address slot (see env.start).
               net_slot: {:net_slot, []}
             ]

  # What a prebuild is made from: the repo at a branch, with the Foreman
  # feature (and Tailscale, which joins nothing without a key), and a
  # GitHub token to clone with in `files`. No user's secrets. A repo that
  # gives its prebuilds its secrets (its own and its owner's) sends them
  # as secrets.env in `files` and, from protocol 10, as `compose_env`,
  # which is absent unless set.
  @prebuild_spec [
    prebuild_id: {:uuid, required: true},
    repo: {:repo, required: true},
    clone_url: {:git_url, required: true},
    branch: {:git_ref, required: true},
    config_path: {:relative_path, default: ".devcontainer/devcontainer.json"},
    files: {:files, default: %{}},
    compose_env: {:env_map, []},
    tailscale:
      {{:object, enabled: {:boolean, default: false}, tags: {{:list, :ts_tag}, default: []}},
       default: %{}},
    # The repo's limits, so it builds in a VM the size its environments get.
    limits: {{:object, cpus: {:positive_number, []}, memory_mb: {:integer, []}}, default: %{}},
    registry_auth: @registry_auth
  ]

  @start_limits {{:object, cpus: {:positive_number, []}, memory_mb: {:integer, []}}, []}

  @specs %{
    # Protocol 6: `prebuild_id`, a prebuild on this box to start from;
    # `prebuild`, set by a box for the agent in a VM it's building a
    # prebuild in.
    "env.create" => @up_spec ++ [prebuild_id: {:uuid, []}, prebuild: {:boolean, []}],
    # `pull`: fast-forward the clone to its branch first. Protocol 3, and
    # absent unless set.
    "env.rebuild" => @up_spec ++ [pull: {:boolean, []}],
    # `registry_auth`: devcontainer up resolves the repo's features again.
    # Protocol 4, and absent unless set.
    "env.start" =>
      @env ++
        [
          limits: @start_limits,
          compose_env: {:env_map, default: %{}},
          registry_auth: @registry_auth,
          # Protocol 11. The /30 the VM gets from the box's address pool,
          # the same on every box (the control plane hands them out), so a
          # VM that moves keeps its address. A VM keeps the slot it has
          # while it runs or is suspended; the next cold boot takes this one.
          net_slot: {:net_slot, []}
        ],
    "env.stop" => @env ++ [limits: @start_limits],
    # Protocol 6. Saves the environment's VM's memory to disk and stops
    # it; the next env.start resumes it.
    "env.suspend" => @env,
    "env.restart" =>
      @env ++
        [
          mode: {{:enum, ["affected", "all"]}, required: true},
          changed: {{:list, :env_name}, default: []},
          compose_env: {:env_map, default: %{}},
          # Protocol 4, and absent unless set (see env.start).
          registry_auth: @registry_auth,
          net_slot: {:net_slot, []}
        ],
    "env.destroy" => @env,
    # `keep`: files to leave as they are rather than delete for being
    # missing from `files`. Protocol 2, and absent unless set: a protocol 1
    # agent refuses fields it doesn't know.
    "env.secrets.write" => [
      env_id: {:uuid, required: true},
      files: {:files, required: true},
      keep: {{:list, {:enum, Schema.secret_files()}}, []}
    ],
    "env.logs" => @env ++ [service: {:service_name, []}, tail: {:integer, default: 200}],
    "env.git_status" => @env,
    # Runs an action of a connect hook the environment reported (see
    # `ForemanProtocol.Connect`). Sent only to agents that reported hooks.
    "env.connect" =>
      @env ++ [hook: {:connect_name, required: true}, action: {:connect_name, required: true}],
    # Protocol 11. Moving an environment to another box: the box it goes
    # to gets ready for it (env.move_in), the box it's on sends it there
    # over the tailnet (env.move_out), each with the move's id and secret
    # token. `mode`: cold (its disks, the VM off), suspended (its disks and
    # its saved memory) or live (running, with its memory). When both
    # have answered, each is told how it ended (env.move_done): the box it
    # left deletes its copy, or keeps it when the move was called off.
    "env.move_in" => [
      env_id: {:uuid, required: true},
      slug: {:slug, required: true},
      move_id: {:uuid, required: true},
      token: {:base64, required: true},
      mode: {{:enum, ~w(cold suspended live)}, required: true},
      limits: @start_limits,
      net_slot: {:net_slot, []},
      from: {:slug, []}
    ],
    "env.move_out" => [
      env_id: {:uuid, required: true},
      slug: {:slug, required: true},
      move_id: {:uuid, required: true},
      token: {:base64, required: true},
      mode: {{:enum, ~w(cold suspended live)}, required: true},
      to: {:hostname, required: true}
    ],
    "env.move_done" => [
      env_id: {:uuid, required: true},
      move_id: {:uuid, required: true},
      outcome: {{:enum, ~w(moved aborted)}, required: true}
    ],
    "box.inventory" => [],
    "box.stats" => [],
    # `prebuilds` (protocol 6): the prebuilds the control plane knows on
    # this box; the box deletes any others. Absent, it leaves them alone.
    "box.gc" => [prebuilds: {{:list, :uuid}, []}, check_prebuilds: {{:list, :uuid}, []}],
    # Protocol 6. Builds a prebuild: an environment's disk with the repo
    # cloned and its devcontainer built, that new environments start from.
    "box.prebuild" => @prebuild_spec,
    "box.prebuild.delete" => [prebuild_id: {:uuid, required: true}],
    # Protocol 5. Reboots the box, if it's still on the boot the control
    # plane saw (box.reboot's `boot_id`): a resend after the reboot is
    # done already. Sent only to agents that report `can_restart`.
    "box.restart" => [boot_id: {:uuid, required: true}],
    "op.cancel" => [target_op_id: {:uuid, required: true}],
    "agent.update" => [
      version: {:version, required: true},
      url: {:url, required: true},
      sha256: {:sha256, required: true},
      signature: {:base64, required: true}
    ]
  }

  @redacted [:files, :compose_env, :registry_auth, :token]

  @doc "All command types."
  def types, do: Map.keys(@specs)

  @doc "The payload spec for a command type."
  def spec(type), do: Map.fetch!(@specs, type)

  @spec new(String.t(), map(), keyword()) :: {:ok, t()} | {:error, term()}
  def new(type, payload, opts \\ []) do
    with {:ok, spec} <- fetch_spec(type),
         {:ok, payload} <- Schema.cast(payload, spec) do
      {:ok,
       %__MODULE__{
         op_id: Keyword.get_lazy(opts, :op_id, &ForemanProtocol.uuid/0),
         type: type,
         payload: payload
       }}
    end
  end

  @spec to_wire(t()) :: map()
  def to_wire(%__MODULE__{} = cmd) do
    %{
      "op_id" => cmd.op_id,
      "type" => cmd.type,
      "payload" => Schema.dump(cmd.payload, spec(cmd.type))
    }
  end

  @spec from_wire(term()) :: {:ok, t()} | {:error, term()}
  def from_wire(%{"op_id" => op_id, "type" => type, "payload" => payload})
      when is_binary(op_id) do
    with {:ok, _} <- Schema.cast(%{"op_id" => op_id}, op_id: {:uuid, required: true}) do
      new(type, payload, op_id: op_id)
    end
  end

  def from_wire(_), do: {:error, :malformed}

  defp fetch_spec(type) do
    case Map.fetch(@specs, type) do
      {:ok, spec} -> {:ok, spec}
      :error -> {:error, {:unknown_type, type}}
    end
  end

  @doc false
  def redacted_keys, do: @redacted

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(cmd, opts) do
      payload =
        Enum.reduce(ForemanProtocol.Command.redacted_keys(), cmd.payload, fn key, acc ->
          if Map.has_key?(acc, key), do: Map.put(acc, key, :redacted), else: acc
        end)

      concat([
        "#ForemanProtocol.Command<",
        to_doc(cmd.type, opts),
        " ",
        to_doc(cmd.op_id, opts),
        " ",
        to_doc(payload, opts),
        ">"
      ])
    end
  end
end
