defmodule ForemanWeb.EnvironmentContainersTest do
  # Why an environment is partly running: which containers aren't, what
  # Docker said about them, and their logs a click away.
  use ForemanWeb.ConnCase, async: false

  alias Foreman.{Containers, Operations}

  setup :register_and_log_in

  setup %{user: user} do
    box = box_fixture(owner_user_id: user.id, name: "fwbox2")
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    env = environment_fixture(user: user, box: box, observed_state: "partial")
    %{box: box, env: env}
  end

  defp c(service, state, extra \\ %{}),
    do: Map.merge(%{id: "id-#{service}", service: service, state: state}, extra)

  defp report(box, env, containers, extra \\ %{}) do
    Containers.record(box.id, %{
      env.id => Map.merge(%{state: "partial", containers: containers}, extra)
    })
  end

  test "names each container that isn't running and says what Docker said about it", %{
    conn: conn,
    box: box,
    env: env
  } do
    report(box, env, [
      c("app", "running"),
      c("cache", "created", %{error: "Bind for 0.0.0.0:6379 failed: port is already allocated"}),
      c("migrate", "exited", %{exit_code: 0}),
      c("neon-local", "restarting", %{exit_code: 1}),
      c("worker", "exited", %{exit_code: 2, finished_at: 1_798_800_000})
    ])

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(
             view,
             "#container-problems",
             "Not everything in this environment is running"
           )

    assert has_element?(view, "#container-neon-local", "neon-local")
    assert has_element?(view, "#container-neon-local", "keeps restarting")
    assert has_element?(view, "#container-neon-local", "exit code 1")
    assert has_element?(view, "#container-worker", "stopped with exit code 2")
    assert has_element?(view, "#container-worker time")
    assert has_element?(view, "#container-cache", "was created but never started")
    assert has_element?(view, "#container-cache", "port is already allocated")

    # Running, and a job that did its work.
    refute has_element?(view, "#container-app")
    refute has_element?(view, "#container-migrate")
  end

  test "says when Linux killed a container for memory", %{conn: conn, box: box, env: env} do
    report(box, env, [c("db", "exited", %{exit_code: 137, oom_killed: true})])
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    assert has_element?(view, "#container-db", "ran out of memory")
  end

  test "a running environment with a failing health check says which and why", %{
    conn: conn,
    box: box,
    env: env
  } do
    env |> Ecto.Changeset.change(observed_state: "running") |> Foreman.Repo.update!()

    report(
      box,
      env,
      [
        c("app", "running"),
        c("db", "running", %{health: "unhealthy", health_output: "pg_isready: no response"})
      ],
      %{state: "running"}
    )

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(
             view,
             "#container-problems",
             "Not everything in this environment is healthy"
           )

    assert has_element?(view, "#container-db", "failing its health check")
    assert has_element?(view, "#container-db", "pg_isready: no response")
  end

  test "a running environment with nothing wrong shows nothing", %{conn: conn, box: box, env: env} do
    env |> Ecto.Changeset.change(observed_state: "running") |> Foreman.Repo.update!()
    report(box, env, [c("app", "running"), c("db", "running", %{health: "healthy"})])

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    refute has_element?(view, "#container-problems")
  end

  test "says why the box couldn't see inside the VM", %{conn: conn, box: box, env: env} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    for {extra, text} <- [
          {%{reason: "vm_unknown"}, "fwbox2 couldn't tell whether the VM is running"},
          {%{reason: "guest_unreachable", detail: "timeout"}, "didn't answer fwbox2 in time"},
          {%{reason: "guest_unreachable", detail: "not_connected"}, "isn't connected to fwbox2"},
          {%{reason: "guest_unreachable", detail: "disconnected"},
           "fwbox2 can't reach the agent"},
          {%{reason: "guest_error", detail: "couldn't list containers: :econnrefused"},
           "couldn't list containers: :econnrefused"},
          {%{reason: "guest_invalid"}, "a report fwbox2 couldn't read"}
        ] do
      report(box, env, [], extra)
      assert has_element?(view, "#container-problems", text)
    end
  end

  test "a partly running environment the box hasn't explained still says where to look", %{
    conn: conn,
    box: box,
    env: env
  } do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    assert has_element?(view, "#container-problems", "fwbox2 hasn't said which containers")

    report(box, env, [c("neon-local", "exited", %{exit_code: 1})])
    assert has_element?(view, "#container-neon-local", "stopped with exit code 1")
    refute has_element?(view, "#container-problems", "hasn't said")
  end

  test "Logs fetches that container's logs", %{conn: conn, box: box, env: env} do
    report(box, env, [c("neon-local", "restarting", %{exit_code: 1})])
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    view |> element("#container-neon-local button", "Logs") |> render_click()

    assert [%{action: "logs", args: %{"service" => "neon-local"}} | _] =
             Operations.list_for_environment(env.id)
  end

  test "won't fetch logs for a service the box didn't report", %{conn: conn, box: box, env: env} do
    report(box, env, [c("neon-local", "restarting")])
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    render_hook(view, "service_logs", %{"service" => "--help"})
    assert Operations.list_for_environment(env.id) == []
  end
end
