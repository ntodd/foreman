defmodule ForemanAgent.VM.Move do
  @moduledoc """
  Moving an environment's VM to another box (protocol 11).

  - `env.move_in`, on the box it goes to: waits for the VM to arrive in a
    directory of its own (`.move-<move_id>` under the VM root, which isn't
    listed as an environment), checks what came, and puts it in place.
  - `env.move_out`, on the box it's on: marks it moving, so nothing boots
    it here meanwhile, and sends it.
  - `env.move_done`, once the control plane has both answers: the box it
    left deletes its copy (`moved`), or carries on with it, and the box it
    was going to deletes what it got (`aborted`).

  What goes across depends on the mode:

  - `cold`: the data disk and the VM's record. Its root disk, which holds
    nothing of the environment's, is made again from this box's guest
    image at its next boot.
  - `suspended`: the root disk too (sent as what differs from the guest
    image, which both boxes have), and the snapshot. The box it goes to
    has to run the same guest image and agent release, or it couldn't
    resume it, and holds its address slot so it resumes on the same tap.
  - `live`: the same disks while the VM runs, then its memory.

  A VM that keeps its memory (suspended or live) also keeps the agent
  disk's filesystem it mounted: the guest has its superblock, inodes and
  directories cached, and reads anything else from the disk this box
  gives it. Each box makes its own agent disk, so this box's has to be
  the same bytes as the one the VM booted with, which its record says
  (`booted.agent_disk`). One that isn't, or a VM with no record of it,
  moves cold.

  The two boxes prove themselves to each other with the move's token
  (`ForemanAgent.VM.Move.Transfer`). What arrives is from a box this
  control plane trusts, but it's checked anyway: only the files the mode
  expects, and a record that names this environment.
  """

  alias ForemanAgent.VM
  alias ForemanAgent.VM.{Image, Links, Machine}
  alias ForemanAgent.VM.Move.Transfer

  @record "record.json"
  @snapshot ~w(snapshot/config.json snapshot/state.json snapshot/memory-ranges)
  # What of the VM's record moves with it.
  @record_keys ~w(slug guest agent cpus memory_mb booted)

  # -- the box it goes to --------------------------------------------------

  @doc "Takes in a VM moving here: `{:ok, %{\"state\" => ...}}` once it's in place."
  def move_in(%{mode: "live"} = p, log, ctx), do: live_in(p, log, ctx)

  def move_in(p, log, ctx) do
    config = ctx.config
    paths = VM.paths(config, p.env_id)
    stage = stage_dir(config, p.move_id)

    with :ok <- not_here(config, p.env_id, paths),
         {:ok, files} <- expected_files(p.mode, config, log),
         {:ok, agent} <- agent_disk(p.mode, ctx, log),
         :ok <- fresh_stage(stage) do
      expect = %{
        move_id: p.move_id,
        token: p.token,
        dir: stage,
        files: files,
        mode: p.mode
      }

      log.("info", "Waiting for #{p.slug} to arrive#{from(p)}\n")

      result =
        with :ok <-
               Transfer.impl(config).receive_move(
                 config,
                 expect,
                 progress(log),
                 config.move_timeout
               ),
             {:ok, record} <- arrived_record(stage, p),
             :ok <- resumable(p.mode, record, config, agent),
             :ok <- place(stage, paths, record, p, config) do
          log.("info", "#{p.slug} is here\n")
          {:ok, arrival(p.mode, record)}
        end

      case result do
        {:ok, _} = ok ->
          ok

        {:error, _} = error ->
          VM.remove_tree(stage)
          error
      end
    end
  end

  # The agent disk a VM arriving with its memory has to have booted with.
  defp agent_disk("cold", _ctx, _log), do: {:ok, nil}
  defp agent_disk(_mode, ctx, log), do: Image.ensure_agent_disk(ctx.config, ctx.runner, log)

  defp from(%{from: from}) when is_binary(from), do: " from #{from}"
  defp from(_p), do: ""

  defp not_here(config, env_id, paths) do
    if match?({:ok, _}, VM.read_meta(config, env_id)) or File.exists?(paths.dir),
      do: {:error, "this box already has a VM for the environment"},
      else: :ok
  end

  defp expected_files("cold", _config, _log), do: {:ok, [%{name: "data.raw"}, %{name: @record}]}

  defp expected_files(mode, config, log) when mode in ["suspended", "live"] do
    with {:ok, base} <- guest_root_disk(config, log) do
      root = %{name: "root.raw", base: base}
      snapshot = if mode == "suspended", do: Enum.map(@snapshot, &%{name: &1}), else: []
      {:ok, [%{name: "data.raw"}, root, %{name: @record} | snapshot]}
    end
  end

  # The guest image's root disk, which a moving VM's root disk is sent as
  # the difference from: the one this box has, or downloaded first.
  defp guest_root_disk(config, log) do
    have = config.guest_sha256 && Path.join([config.guest_root, config.guest_sha256, "root.raw"])

    if have && File.regular?(have) do
      {:ok, have}
    else
      with {:ok, guest} <- Image.ensure_guest(config, log),
           do: {:ok, Path.join(guest.dir, "root.raw")}
    end
  end

  defp fresh_stage(stage) do
    with :ok <- VM.remove_tree(stage),
         :ok <- File.mkdir_p(stage),
         do: File.chmod(stage, 0o700)
  end

  defp arrived_record(stage, p) do
    path = Path.join(stage, @record)

    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, json} <- File.read(path),
         {:ok, %{"slug" => slug} = record} when slug == p.slug <- JSON.decode(json) do
      {:ok, Map.take(record, @record_keys)}
    else
      _ -> {:error, "what arrived isn't this environment's VM"}
    end
  end

  # Saved memory resumes only under the guest image, agent release and
  # agent disk it was saved with.
  defp resumable("cold", _record, _config, _agent), do: :ok

  defp resumable(_mode, %{"booted" => booted}, config, agent) when is_map(booted) do
    cond do
      booted["guest"] != config.guest_sha256 ->
        {:error, "this box runs another guest image, so it can't resume the environment"}

      booted["agent"] != ForemanAgent.Identity.version() ->
        {:error, "this box runs another agent release, so it can't resume the environment"}

      true ->
        same_agent_disk(booted, agent, "it can't resume the environment")
    end
  end

  defp resumable(_mode, _record, _config, _agent),
    do: {:error, "what arrived has no saved memory to resume"}

  defp same_agent_disk(%{"agent_disk" => digest}, %{digest: digest}, _consequence)
       when is_binary(digest),
       do: :ok

  defp same_agent_disk(%{"agent_disk" => digest}, _agent, consequence) when is_binary(digest),
    do:
      {:error,
       "this box's agent disk isn't the same as the one the environment's VM started with, " <>
         "so " <> consequence}

  defp same_agent_disk(_booted, _agent, consequence),
    do:
      {:error,
       "the environment's VM has no record of the agent disk it started with, so " <> consequence}

  defp place(stage, paths, record, p, config) do
    File.rm(Path.join(stage, @record))

    meta =
      case p.mode do
        # Its root disk is made again here, so nothing about it carries over.
        "cold" -> Map.drop(record, ["guest", "booted"])
        _ -> record
      end

    with :ok <- reserve(p, config),
         :ok <- File.mkdir_p(Path.dirname(paths.meta)),
         :ok <- File.rename(stage, paths.dir) do
      VM.write_meta(config, p.env_id, Map.put(meta, "arrived_by", p.move_id))
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "couldn't put the VM in place: #{inspect(reason)}"}
    end
  end

  defp reserve(%{mode: mode, net_slot: slot} = p, config)
       when mode in ["suspended", "live"] and is_integer(slot),
       do: Machine.impl(config).reserve(p.env_id, slot, config)

  defp reserve(%{mode: mode}, _config) when mode in ["suspended", "live"],
    do: {:error, "the move didn't say the environment's address slot"}

  defp reserve(_p, _config), do: :ok

  defp arrival("cold", _record), do: %{"state" => "stopped"}

  defp arrival("suspended", %{"booted" => booted}),
    do: %{
      "state" => "suspended",
      "vm_size" => %{"cpus" => booted["cpus"], "memory_mb" => booted["memory_mb"]}
    }

  # -- the box it's on -----------------------------------------------------

  @doc "Sends a VM on this box to another: `{:ok, %{\"sent\" => true}}`."
  def move_out(%{mode: "live"} = p, log, ctx), do: live_out(p, log, ctx)

  def move_out(p, log, ctx) do
    config = ctx.config
    paths = VM.paths(config, p.env_id)

    with {:ok, meta} <- existing(config, p.env_id),
         :ok <- sendable(p.mode, meta, config, p.env_id),
         {:ok, files} <- files_to_send(p.mode, meta, config),
         :ok <- VM.write_meta(config, p.env_id, Map.put(meta, "moving", p.move_id)),
         :ok <- write_record(paths, meta) do
      plan = %{
        connect: p.to,
        move_id: p.move_id,
        token: p.token,
        dir: paths.dir,
        files: files,
        mode: p.mode
      }

      log.("info", "Sending #{p.slug} to #{p.to}\n")
      result = Transfer.impl(config).send_move(config, plan, progress(log))
      File.rm(Path.join(paths.dir, @record))

      case result do
        :ok ->
          log.("info", "Sent\n")
          {:ok, %{"sent" => true}}

        {:error, message} ->
          clear_moving(config, p.env_id, p.move_id)
          {:error, message}
      end
    end
  end

  defp existing(config, env_id) do
    case VM.read_meta(config, env_id) do
      {:ok, meta} -> {:ok, Map.drop(meta, ["moving", "arrived_by"])}
      {:error, :none} -> {:error, "this box has no VM for the environment"}
    end
  end

  defp sendable(mode, config, env_id) do
    running? = Machine.impl(config).running?(env_id, config)

    cond do
      mode in ["cold", "suspended"] and running? ->
        {:error,
         "the environment's VM is running; it has to be stopped or suspended to move #{mode}"}

      mode == "suspended" and not VM.suspended?(config, env_id) ->
        {:error, "the environment isn't suspended"}

      true ->
        :ok
    end
  end

  defp sendable(mode, meta, config, env_id) do
    with :ok <- sendable(mode, config, env_id) do
      if mode == "suspended", do: recorded_agent_disk(meta), else: :ok
    end
  end

  defp files_to_send("cold", _meta, _config), do: {:ok, [%{name: "data.raw"}, %{name: @record}]}

  defp files_to_send("suspended", meta, config) do
    guest = get_in(meta, ["booted", "guest"]) || meta["guest"]
    base = Path.join([config.guest_root, guest || "", "root.raw"])
    root = if guest, do: %{name: "root.raw", base: base}, else: %{name: "root.raw"}
    {:ok, [%{name: "data.raw"}, root, %{name: @record} | Enum.map(@snapshot, &%{name: &1})]}
  end

  defp write_record(paths, meta) do
    record = meta |> Map.take(@record_keys) |> JSON.encode!()
    path = Path.join(paths.dir, @record)

    with :ok <- File.write(path, record), do: File.chmod(path, 0o600)
  end

  @doc """
  `:ok`, or why the environment's VM mustn't be booted here: it's on its
  way to another box.
  """
  def check_not_moving(config, env_id) do
    case VM.read_meta(config, env_id) do
      {:ok, %{"moving" => id}} when is_binary(id) ->
        {:error, "the environment is moving to another box"}

      _ ->
        :ok
    end
  end

  defp clear_moving(config, env_id, move_id) do
    case VM.read_meta(config, env_id) do
      {:ok, %{"moving" => ^move_id} = meta} ->
        VM.write_meta(config, env_id, Map.delete(meta, "moving"))

      _ ->
        :ok
    end
  end

  # -- how it ended --------------------------------------------------------

  @doc """
  How the move ended. `moved`, on the box it left: its copy goes. `aborted`:
  the box it left carries on with it, and the box it was going to deletes
  what it got. Anything for another move leaves the VM alone.
  """
  def done(%{outcome: "moved"} = p, _log, ctx) do
    config = ctx.config

    case VM.read_meta(config, p.env_id) do
      {:ok, %{"moving" => id}} when id == p.move_id -> delete(p.env_id, ctx)
      {:ok, _other} -> {:ok, %{"kept" => true}}
      {:error, :none} -> {:ok, %{}}
    end
  end

  def done(%{outcome: "aborted"} = p, _log, ctx) do
    config = ctx.config
    Transfer.impl(config).cancel(config, p.move_id)
    VM.remove_tree(stage_dir(config, p.move_id))

    case VM.read_meta(config, p.env_id) do
      {:ok, %{"moving" => id} = meta} when id == p.move_id ->
        VM.write_meta(config, p.env_id, Map.delete(meta, "moving"))
        {:ok, %{}}

      {:ok, %{"arrived_by" => id}} when id == p.move_id ->
        if Machine.impl(config).running?(p.env_id, config),
          do: {:ok, %{"kept" => true}},
          else: delete(p.env_id, ctx)

      _ ->
        {:ok, %{}}
    end
  end

  defp delete(env_id, ctx) do
    config = ctx.config
    Links.stop(env_id)

    with :ok <- Machine.impl(config).release(env_id, config),
         :ok <- VM.remove_tree(Path.join(config.secrets_root, env_id)),
         :ok <- VM.remove_tree(VM.paths(config, env_id).dir),
         :ok <- VM.remove_tree(VM.paths(config, env_id).meta) do
      {:ok, %{}}
    end
  end

  defp stage_dir(config, move_id), do: Path.join(config.vm_root, ".move-" <> move_id)

  # -- live ------------------------------------------------------------------

  # A VM arriving running: its disks come into its own directory (Cloud
  # Hypervisor opens them there when the migration's State arrives, which
  # foreman-move holds back until they're synced), a VMM waits for the
  # migration, and the config the other VMM sends is checked the way a
  # snapshot's is before a restore: it names what this VM's disks, kernel,
  # tap and Landlock rules would be here, and nothing else.
  defp live_in(p, log, ctx) do
    config = ctx.config
    paths = VM.paths(config, p.env_id)

    with :ok <- not_here(config, p.env_id, paths),
         {:ok, slot} <- slot(p),
         {:ok, base} <- guest_root_disk(config, log),
         {:ok, agent} <- Image.ensure_agent_disk(config, ctx.runner, log),
         :ok <- File.mkdir_p(paths.dir),
         :ok <- File.chmod(paths.dir, 0o700) do
      spec = live_spec(p, config, agent, slot)
      want = config_want(paths, config, agent, slot, spec)

      expect = %{
        move_id: p.move_id,
        token: p.token,
        dir: paths.dir,
        files: [%{name: "data.raw"}, %{name: "root.raw", base: base}, %{name: @record}],
        mode: "live",
        extra: %{"live" => %{"migrate_socket" => Path.join(paths.dir, "migrate.sock")}},
        on_config: fn vm_config ->
          with :ok <- arrived_agent_disk(paths, agent), do: check_config(vm_config, want)
        end
      }

      log.("info", "Waiting for #{p.slug} to arrive running#{from(p)}\n")

      # A link left from an earlier stay here would be to a VM that's gone.
      Links.stop(p.env_id)

      result =
        with :ok <- Machine.impl(config).receive(p.env_id, spec, config),
             :ok <-
               Transfer.impl(config).receive_move(
                 config,
                 expect,
                 progress(log),
                 config.move_timeout
               ),
             :ok <- arrived(p.env_id, config) do
          File.rm(Path.join(paths.dir, @record))

          booted = %{
            "agent" => agent.version,
            "agent_disk" => agent.digest,
            "guest" => config.guest_sha256,
            "cpus" => spec.cpus,
            "memory_mb" => spec.memory_mb
          }

          VM.write_meta(config, p.env_id, %{
            "slug" => p.slug,
            "guest" => config.guest_sha256,
            "agent" => agent.version,
            "cpus" => spec.cpus,
            "memory_mb" => spec.memory_mb,
            "booted" => booted,
            "arrived_by" => p.move_id
          })

          log.("info", "#{p.slug} is running here\n")
          {:ok, %{"state" => "running", "vm_size" => Map.take(booted, ["cpus", "memory_mb"])}}
        end

      case result do
        {:ok, _} = ok ->
          ok

        {:error, _} = error ->
          # Whatever it got, it never runs here.
          Links.stop(p.env_id)
          Machine.impl(config).release(p.env_id, config)
          VM.remove_tree(paths.dir)
          error
      end
    end
  end

  defp slot(%{net_slot: slot}) when is_integer(slot), do: {:ok, slot}
  defp slot(_p), do: {:error, "the move didn't say the environment's address slot"}

  defp live_spec(p, config, agent, slot) do
    limits = Map.get(p, :limits) || %{}

    %{
      cpus: Map.get(limits, :cpus) || config.vm_cpus,
      memory_mb: Map.get(limits, :memory_mb) || config.vm_memory_mb,
      guest: config.guest_sha256,
      agent_version: agent.version,
      net_slot: slot
    }
  end

  defp config_want(paths, config, agent, slot, spec) do
    %{
      dir: paths.dir,
      guest: Path.join(config.guest_root, config.guest_sha256),
      agent_disk: agent.path,
      tap: "fm-vm#{slot}",
      cpus: round(spec.cpus),
      memory_mb: spec.memory_mb
    }
  end

  # The VM's record came with its disks, which are all here before Cloud
  # Hypervisor sends the config, and before any of its memory.
  defp arrived_agent_disk(paths, agent) do
    path = Path.join(paths.dir, @record)

    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, json} <- File.read(path),
         {:ok, %{"booted" => %{} = booted}} <- JSON.decode(json) do
      same_agent_disk(booted, agent, "the VM can't move here with its memory")
    else
      _ -> same_agent_disk(%{}, agent, "the VM can't move here with its memory")
    end
  end

  defp check_config(%{"vm_config" => %{} = vm_config}, want),
    do: VM.SnapshotConfig.check(JSON.encode!(vm_config), want)

  defp check_config(_config, _want),
    do: {:error, "the moving VM's config isn't one Cloud Hypervisor sends"}

  # Running here, and its guest agent answers.
  defp arrived(env_id, config) do
    case Links.await(env_id, config, config.vm_boot_timeout) do
      :ok -> :ok
      :timeout -> {:error, "the VM arrived, but its guest agent didn't answer"}
    end
  end

  # A VM started before boxes recorded its agent disk: no box can tell
  # whether its own is the same.
  defp recorded_agent_disk(%{"booted" => %{"agent_disk" => digest}}) when is_binary(digest),
    do: :ok

  defp recorded_agent_disk(_meta),
    do:
      {:error,
       "the environment's VM started before its box recorded which agent disk it uses, so it " <>
         "can't move with its memory until it's stopped and started"}

  defp live_out(p, log, ctx) do
    config = ctx.config
    paths = VM.paths(config, p.env_id)
    machine = Machine.impl(config)

    with {:ok, meta} <- existing(config, p.env_id),
         :ok <-
           if(machine.running?(p.env_id, config),
             do: :ok,
             else: {:error, "the environment's VM isn't running"}
           ),
         :ok <- recorded_agent_disk(meta),
         :ok <- VM.write_meta(config, p.env_id, Map.put(meta, "moving", p.move_id)),
         :ok <- write_record(paths, meta) do
      guest = get_in(meta, ["booted", "guest"]) || meta["guest"]

      plan = %{
        connect: p.to,
        move_id: p.move_id,
        token: p.token,
        dir: paths.dir,
        files: [
          %{name: "data.raw"},
          %{name: "root.raw", base: Path.join([config.guest_root, guest || "", "root.raw"])},
          %{name: @record}
        ],
        mode: "live",
        extra: %{
          "live" => %{
            "api_socket" => paths.api,
            "migrate_socket" => Path.join(paths.dir, "migrate-out.sock"),
            "downtime_ms" => 300
          }
        }
      }

      log.("info", "Moving #{p.slug} to #{p.to}, running\n")
      result = Transfer.impl(config).send_move(config, plan, progress(log))
      File.rm(Path.join(paths.dir, @record))
      live_sent(result, p, log, ctx)
    end
  end

  # Gone to the other box: its VMM here exits by itself, and is stopped to
  # be sure. Lost after the switch, it's stopped too, never resumed: the
  # control plane asks the other box whether it runs there.
  defp live_sent(result, p, log, ctx) do
    config = ctx.config
    machine = Machine.impl(config)

    case result do
      {:ok, timing} ->
        machine.kill(p.env_id, config)
        log.("info", "Moved; paused #{timing["pause_ms"]} ms at the switch\n")
        {:ok, Map.merge(%{"sent" => true}, Map.take(timing, ["pause_ms", "final_sync_ms"]))}

      :ok ->
        machine.kill(p.env_id, config)
        {:ok, %{"sent" => true}}

      {:error, message, %{"handover" => true}} ->
        machine.kill(p.env_id, config)
        clear_moving(config, p.env_id, p.move_id)
        {:error, message, %{"handover" => true}}

      {:error, message, _} ->
        clear_moving(config, p.env_id, p.move_id)
        {:error, message}

      {:error, message} ->
        clear_moving(config, p.env_id, p.move_id)
        {:error, message}
    end
  end

  # At most every few seconds: how much has gone across.
  defp progress(log) do
    last = :counters.new(1, [])

    fn bytes ->
      now = System.monotonic_time(:second)

      if now - :counters.get(last, 1) >= 5 do
        :counters.put(last, 1, now)
        log.("info", "#{Float.round(bytes / 1_073_741_824, 2)} GiB so far\n")
      end
    end
  end
end
