defmodule ForemanAgent.HandlerTest do
  use ExUnit.Case, async: false

  import Mox

  alias ForemanAgent.{DockerMock, Handler, RunnerMock}
  alias ForemanProtocol.Command

  setup :set_mox_global

  setup do
    previous =
      {Application.get_env(:foreman_agent, :runner), Application.get_env(:foreman_agent, :docker)}

    Application.put_env(:foreman_agent, :runner, RunnerMock)
    Application.put_env(:foreman_agent, :docker, DockerMock)

    on_exit(fn ->
      {runner, docker} = previous
      restore(:runner, runner)
      restore(:docker, docker)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:foreman_agent, key)
  defp restore(key, value), do: Application.put_env(:foreman_agent, key, value)

  test "a crash in an environment command comes back as a redacted error" do
    # As the agent in a VM runs it.
    previous = ForemanAgent.Config.get()
    on_exit(fn -> ForemanAgent.Config.put(previous) end)
    ForemanAgent.Config.put(%{previous | mode: :guest})
    secret = "sk_live_0123456789abcdef"
    boom = fn _, _, _ -> raise "couldn't use #{secret}" end
    stub(RunnerMock, :run, boom)
    stub(DockerMock, :list_containers, fn _ -> raise "couldn't use #{secret}" end)

    {:ok, cmd} =
      Command.new("env.restart", %{
        env_id: "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f",
        slug: "web-1",
        mode: "all",
        compose_env: %{"STRIPE_KEY" => secret}
      })

    assert {:error, message} = Handler.handle(cmd, fn _, _ -> :ok end)
    assert message =~ "operation crashed"
    refute message =~ secret
  end

  @tag :tmp_dir
  test "a refused pull's message is redacted too, and keeps its result", %{tmp_dir: tmp} do
    secret = "sk_live_0123456789abcdef"
    env_id = "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
    previous = ForemanAgent.Config.get()
    on_exit(fn -> ForemanAgent.Config.put(previous) end)

    # Environment commands as the agent in a VM runs them.
    config = %{
      previous
      | envs_root: Path.join(tmp, "envs"),
        secrets_root: Path.join(tmp, "run"),
        data_dir: Path.join(tmp, "data"),
        mode: :guest
    }

    ForemanAgent.Config.put(config)

    # An environment that has come up before: its clone and saved spec.
    meta = Path.join([config.envs_root, env_id, "meta"])
    File.mkdir_p!(Path.join([config.envs_root, env_id, "workspace", "web", ".git"]))
    File.mkdir_p!(meta)

    File.write!(
      Path.join(meta, "spec.term"),
      :erlang.term_to_binary(%{
        env_id: env_id,
        slug: "web-1",
        repo: "acme/web",
        devcontainer_service: "app",
        remote_user: "vscode",
        remote_workspace_folder: "/workspaces/web"
      })
    )

    stub(DockerMock, :list_containers, fn _ ->
      {:ok,
       [
         %{
           "Id" => "c1",
           "State" => "running",
           "Labels" => %{"com.docker.compose.service" => "app"}
         }
       ]}
    end)

    # Whatever runs in the environment answers for its git.
    stub(RunnerMock, :run, fn "docker", ["exec" | _], _ ->
      {:ok, %{status: 0, output: secret <> "\n"}}
    end)

    {:ok, cmd} =
      Command.new("env.rebuild", %{
        env_id: env_id,
        slug: "web-1",
        repo: "acme/web",
        clone_url: "https://github.com/acme/web.git",
        branch: "main",
        pull: true,
        compose_env: %{"STRIPE_KEY" => secret}
      })

    assert {:error, message, %{"pull_failed" => true}} = Handler.handle(cmd, fn _, _ -> :ok end)
    assert message =~ "checked out, not main"
    refute message =~ secret
  end

  @tag :tmp_dir
  test "box.restart asks the root unit to reboot the box", %{tmp_dir: tmp} do
    previous = ForemanAgent.Config.get()
    on_exit(fn -> ForemanAgent.Config.put(previous) end)

    config = %{
      previous
      | restart_unit: Path.join(tmp, "foreman-restart.path"),
        restart_request: Path.join(tmp, "restart"),
        boot_id: Path.join(tmp, "boot_id")
    }

    ForemanAgent.Config.put(config)
    File.write!(config.restart_unit, "[Path]\n")
    File.write!(config.boot_id, "0b5a1f0e-7d1c-4c5e-9a43-5f1e2d3c4b5a\n")

    {:ok, cmd} = Command.new("box.restart", %{boot_id: "0b5a1f0e-7d1c-4c5e-9a43-5f1e2d3c4b5a"})
    assert {:ok, %{"requested" => true}} = Handler.handle(cmd, fn _, _ -> :ok end)
    assert File.exists?(config.restart_request)
  end

  describe "inventory in a VM" do
    @env_id "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
    @app String.duplicate("a", 64)
    @neon String.duplicate("b", 64)

    setup do
      previous = ForemanAgent.Config.get()
      on_exit(fn -> ForemanAgent.Config.put(previous) end)
      ForemanAgent.Config.put(%{previous | mode: :guest})

      labels = fn service ->
        %{
          "foreman.env_id" => @env_id,
          "foreman.slug" => "storefront-3",
          "com.docker.compose.service" => service
        }
      end

      stub(DockerMock, :list_containers, fn ["foreman.env_id"] ->
        {:ok,
         [
           %{
             "Id" => @app,
             "State" => "running",
             "Status" => "Up 3 minutes",
             "Labels" => labels.("app")
           },
           %{
             "Id" => @neon,
             "State" => "restarting",
             "Status" => "Restarting (1) 4 seconds ago",
             "Labels" => labels.("neon-local")
           }
         ]}
      end)

      :ok
    end

    test "asks Docker about the containers that aren't right, and only those" do
      expect(DockerMock, :inspect_container, fn @neon ->
        {:ok, %{"State" => %{"Error" => "", "FinishedAt" => "2026-12-01T15:21:40Z"}}}
      end)

      assert {:ok, [%{state: "partial", containers: [app, neon]}]} = Handler.inventory()
      assert app == %{id: @app, service: "app", state: "running"}

      assert neon == %{
               id: @neon,
               service: "neon-local",
               state: "restarting",
               exit_code: 1,
               finished_at: DateTime.to_unix(~U[2026-12-01 15:21:40Z])
             }
    end

    test "still reports a container Docker can't say more about" do
      stub(DockerMock, :inspect_container, fn _ -> {:error, {:http, 404, %{}}} end)

      assert {:ok, [%{containers: [_, neon]}]} = Handler.inventory()
      assert neon == %{id: @neon, service: "neon-local", state: "restarting", exit_code: 1}
    end
  end
end
