defmodule ForemanAgent.Handler do
  @moduledoc "Maps each command type to the code that runs it."

  alias ForemanAgent.{
    Config,
    Docker,
    Env,
    Inventory,
    Ops,
    Outbox,
    Redactor,
    Restart,
    Runner,
    Stats,
    Updater,
    VM
  }

  alias ForemanProtocol.Command

  require Logger

  # Pruning a big build cache can take a while; a hung daemon shouldn't
  # hold the command forever.
  @gc_timeout :timer.minutes(30)

  @spec handle(Command.t(), (String.t(), String.t() -> any())) ::
          {:ok, map()} | {:error, String.t()} | {:error, String.t(), map()}
  def handle(%Command{type: "env." <> _} = cmd, log) do
    redactor = Redactor.new(cmd)

    case run_env(cmd, ctx(Redactor.wrap_log(redactor, log)), redactor) do
      {:error, message} -> {:error, Redactor.redact(redactor, message)}
      {:error, message, result} -> {:error, Redactor.redact(redactor, message), result}
      ok -> ok
    end
  end

  # A prebuild's command carries a token to clone with: redacted like an
  # environment command's secrets.
  def handle(%Command{type: "box.prebuild"} = cmd, log) do
    redactor = Redactor.new(cmd)
    ctx = ctx(Redactor.wrap_log(redactor, log))

    case host_only(ctx, fn -> VM.Prebuild.build(cmd, ctx.log, ctx) end, redactor) do
      {:error, message} -> {:error, Redactor.redact(redactor, message)}
      ok -> ok
    end
  end

  def handle(%Command{type: "box.prebuild.delete", payload: p} = cmd, log) do
    ctx = ctx(log)
    host_only(ctx, fn -> VM.Prebuild.delete(p.prebuild_id, ctx) end, Redactor.new(cmd))
  end

  def handle(%Command{type: "box.inventory"}, _log) do
    with {:ok, envs} <- inventory() do
      {:ok, %{"environments" => Enum.map(envs, &stringify/1)}}
    end
  end

  def handle(%Command{type: "box.stats"}, _log) do
    with {:ok, stats} <- stats(ctx(fn _, _ -> :ok end)) do
      {:ok, stringify(stats)}
    end
  end

  def handle(%Command{type: "box.gc", payload: p}, log) do
    ctx = ctx(log)
    if ctx.config.mode == :host, do: VM.Status.gc(ctx, p), else: gc(ctx)
  end

  def handle(%Command{type: "box.restart", payload: %{boot_id: boot_id}}, _log),
    do: Restart.request(Config.get(), boot_id)

  def handle(%Command{type: "agent.update", payload: payload} = cmd, log) do
    with {:ok, result} <- Updater.run(payload, Config.get(), log) do
      if result["restart"] and Application.get_env(:foreman_agent, :exit_after_update, true) do
        restart_when_idle(cmd.op_id)
      end

      {:ok, result}
    end
  end

  # Exits once this update's result and every other operation are done, so
  # systemd (or the box's loop) starts the new release. Exiting sooner
  # would kill builds in progress and lose their results. A box that's
  # never idle (a stream of commands) restarts anyway after an hour.
  defp restart_when_idle(op_id) do
    spawn(fn ->
      Process.sleep(3_000)

      busy? = fn ->
        Enum.any?(Ops.in_flight(), &(&1 != op_id)) or not Outbox.settled?()
      end

      if await_idle(busy?, 2_000, :timer.hours(1)) == :timeout do
        Logger.warning("restarting for the update with operations still running")
      end

      System.stop(0)
    end)
  end

  @doc false
  @spec await_idle((-> boolean()), pos_integer(), non_neg_integer()) :: :idle | :timeout
  def await_idle(busy?, poll, remaining) do
    cond do
      not busy?.() ->
        :idle

      remaining <= 0 ->
        :timeout

      true ->
        Process.sleep(poll)
        await_idle(busy?, poll, remaining - poll)
    end
  end

  # A crash comes back as an error the caller redacts: the exception's
  # message can hold anything the command carried.
  # On a box, every environment runs in a VM of its own, and the agent in
  # it runs the command (ForemanAgent.VM.Env); in a VM, this is that agent.
  defp run_env(cmd, ctx, redactor) do
    if ctx.config.mode == :host,
      do: VM.Env.run(cmd, ctx.log, ctx),
      else: Env.run(cmd.type, cmd.payload, ctx)
  rescue
    e ->
      Logger.error(Redactor.redact(redactor, Exception.format(:error, e, __STACKTRACE__)))
      {:error, "operation crashed: #{Exception.message(e)}"}
  catch
    kind, reason ->
      Logger.error(Redactor.redact(redactor, Exception.format(kind, reason, __STACKTRACE__)))
      {:error, "operation crashed (#{kind})"}
  end

  defp host_only(ctx, fun, redactor) do
    if ctx.config.mode == :host,
      do: fun.(),
      else: {:error, "prebuilds are made on the box, not in an environment's VM"}
  rescue
    e ->
      Logger.error(Redactor.redact(redactor, Exception.format(:error, e, __STACKTRACE__)))
      {:error, "operation crashed: #{Exception.message(e)}"}
  end

  def inventory do
    if Config.get().mode == :host, do: VM.Status.inventory(Config.get()), else: docker_inventory()
  end

  def stats(ctx) do
    if ctx.config.mode == :host, do: VM.Status.stats(ctx), else: Stats.collect(ctx)
  end

  # Docker's list says a container stopped; its details say why. Only
  # those with something wrong are inspected, and not without limit.
  @max_inspected 16

  defp docker_inventory do
    case Docker.list_containers(["foreman.env_id"]) do
      {:ok, containers} -> {:ok, Inventory.from_containers(containers, details(containers))}
      {:error, reason} -> {:error, "couldn't list containers: #{inspect(reason)}"}
    end
  end

  defp details(containers) do
    for %{"Id" => id} = container <- containers,
        is_binary(id) and Inventory.needs_details?(container),
        reduce: %{} do
      acc when map_size(acc) >= @max_inspected ->
        acc

      acc ->
        case Docker.inspect_container(id) do
          {:ok, %{} = info} -> Map.put(acc, id, info)
          _ -> acc
        end
    end
  end

  def ctx(log) do
    %{config: Config.get(), runner: Runner.impl(), docker: Docker.impl(), log: log}
  end

  defp gc(ctx) do
    commands = [
      ["image", "prune", "--force"],
      ["builder", "prune", "--force", "--filter", "until=168h"],
      ["volume", "prune", "--force"]
    ]

    env = %{"DOCKER_HOST" => "unix://" <> ctx.config.docker_socket}

    Enum.reduce_while(commands, {:ok, %{}}, fn args, acc ->
      ctx.log.("info", "docker #{Enum.join(args, " ")}\n")

      opts = [env: env, on_output: &ctx.log.("stdout", &1), timeout: @gc_timeout]

      case ctx.runner.run(ctx.config.docker, args, opts) do
        {:ok, %{status: 0}} ->
          {:cont, acc}

        {:ok, %{status: :timeout}} ->
          {:halt, {:error, "docker #{hd(args)} prune timed out"}}

        {:ok, %{output: output}} ->
          {:halt, {:error, "docker #{hd(args)} prune failed: #{output}"}}

        {:error, reason} ->
          {:halt, {:error, inspect(reason)}}
      end
    end)
  end

  defp stringify(map) when is_map(map) and not is_struct(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  end

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
