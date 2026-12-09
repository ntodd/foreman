defmodule ForemanAgent.Application do
  @moduledoc false
  use Application

  alias ForemanAgent.VM.{Image, Links}

  require Logger

  @impl true
  def start(_type, _args) do
    config = ForemanAgent.Config.load()
    ForemanAgent.Config.put(config)
    ForemanAgent.Env.sweep_docker_configs(config)

    # Ops holds the running operations and Outbox their unsent results, so
    # they sit apart from the link to the control plane: a socket or
    # reporting fault that keeps restarting exhausts the link's supervisor
    # (which then restarts, as one restart up here) rather than this one,
    # which would stop the agent and every operation with it.
    link = %{
      id: ForemanAgent.LinkSupervisor,
      type: :supervisor,
      start:
        {Supervisor, :start_link,
         [
           [ForemanAgent.Reporter, ForemanAgent.Connection],
           [
             strategy: :one_for_one,
             max_restarts: 10,
             max_seconds: 60,
             name: ForemanAgent.LinkSupervisor
           ]
         ]}
    }

    children =
      case config.mode do
        # In an environment's VM: commands come from the box's agent.
        :guest ->
          [
            ForemanAgent.Outbox,
            {ForemanAgent.Ops, handler: &ForemanAgent.Guest.handle/2},
            {ForemanAgent.Guest.Server, path: config.guest_socket},
            # The public API for the environment's own containers, asked
            # of the box over that connection.
            ForemanAgent.Guest.API
          ]

        # Before connecting: what a suspend cut short by the agent's own
        # stop left is put right before any command can reach it.
        :host ->
          recover = %{
            id: :vm_recover,
            start: {__MODULE__, :recover_vms, [config]},
            restart: :temporary
          }

          Links.child_specs() ++
            [ForemanAgent.Outbox, ForemanAgent.Ops, ForemanAgent.VM.Move.Server] ++
            if(config.connect, do: [recover, link, ForemanAgent.VM.Reclaimer], else: [])
      end

    Supervisor.start_link(children,
      strategy: :one_for_one,
      max_restarts: 5,
      max_seconds: 60,
      name: ForemanAgent.Supervisor
    )
  end

  @doc false
  def recover_vms(config) do
    ForemanAgent.VM.Env.recover(config)
    make_agent_disk(config)
    :ignore
  rescue
    e ->
      Logger.error("couldn't check the VMs at start: #{Exception.message(e)}")
      :ignore
  end

  # The join says which agent disk the box has (protocol 14), so it's made
  # now, once per release, rather than while joining.
  defp make_agent_disk(config) do
    case Image.ensure_agent_disk(config, ForemanAgent.Runner, fn _, _ -> :ok end) do
      {:ok, _disk} -> :ok
      {:error, message} -> Logger.info("no agent disk yet: #{message}")
    end
  end
end
