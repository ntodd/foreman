defmodule Foreman.ContainersTest do
  use Foreman.DataCase, async: false

  alias Foreman.{Containers, Environments}

  setup do
    box = box_fixture()
    env = environment_fixture(box: box)
    other = environment_fixture(box: box)
    %{box: box, env: env, other: other}
  end

  defp entry(env, state, containers, extra \\ %{}) do
    Map.merge(
      %{env_id: env.id, slug: env.slug, state: state, containers: containers},
      extra
    )
  end

  defp c(service, state, extra \\ %{}),
    do: Map.merge(%{id: "id-#{service}", service: service, state: state}, extra)

  test "keeps each environment's latest report", %{box: box, env: env, other: other} do
    # Not reported yet: unknown.
    assert Containers.for_environment(env.id) == nil

    :ok =
      Containers.record(box.id, %{
        env.id =>
          entry(env, "partial", [c("app", "running"), c("neon-local", "exited", %{exit_code: 1})]),
        other.id => entry(other, "running", [c("app", "running")])
      })

    assert %{state: "partial", containers: [_, %{service: "neon-local", exit_code: 1}]} =
             Containers.for_environment(env.id)

    assert %{state: "running", containers: [%{service: "app"}]} =
             Containers.for_environment(other.id)

    :ok =
      Containers.record(box.id, %{
        env.id => entry(env, "partial", [], %{reason: "guest_unreachable", detail: "timeout"}),
        other.id => entry(other, "running", [c("app", "running")])
      })

    assert Containers.for_environment(env.id) ==
             %{state: "partial", containers: [], reason: "guest_unreachable", detail: "timeout"}
  end

  test "an environment left out of a report is unknown again",
       %{box: box, env: env, other: other} do
    :ok =
      Containers.record(box.id, %{
        env.id => entry(env, "running", []),
        other.id => entry(other, "running", [])
      })

    :ok = Containers.record(box.id, %{other.id => entry(other, "running", [])})

    assert Containers.for_environment(env.id) == nil
    assert Containers.for_environment(other.id)
  end

  test "a report from one box doesn't clear another box's", %{box: box, env: env} do
    elsewhere = environment_fixture(box: box_fixture())
    :ok = Containers.record(elsewhere.box_id, %{elsewhere.id => entry(elsewhere, "running", [])})
    :ok = Containers.record(box.id, %{env.id => entry(env, "running", [])})
    :ok = Containers.record(box.id, %{})

    assert Containers.for_environment(elsewhere.id)
    assert Containers.for_environment(env.id) == nil
  end

  test "tells the environment's page when its report changes, and only then",
       %{box: box, env: env, other: other} do
    Environments.subscribe(env.id)
    Environments.subscribe(other.id)
    env_id = env.id

    :ok = Containers.record(box.id, %{env.id => entry(env, "partial", [c("db", "exited")])})
    assert_receive {:containers, ^env_id, %{state: "partial"}}
    refute_receive {:containers, _, _}, 50

    :ok = Containers.record(box.id, %{env.id => entry(env, "partial", [c("db", "exited")])})
    refute_receive {:containers, _, _}, 50

    :ok = Containers.record(box.id, %{})
    assert_receive {:containers, ^env_id, nil}
  end

  test "caps the containers it keeps, whatever the agent sends", %{box: box, env: env} do
    containers = for n <- 1..500, do: c("svc-#{n}", "running")
    :ok = Containers.record(box.id, %{env.id => entry(env, "running", containers)})
    assert length(Containers.for_environment(env.id).containers) == 50
  end

  describe "problems/2" do
    defp problems(containers), do: Containers.problems(%{containers: containers}, "app")

    test "lists what isn't running, or is failing its health check" do
      assert problems([
               c("app", "running"),
               c("db", "running", %{health: "healthy"}),
               c("cache", "running", %{health: "starting"})
             ]) == []

      unhealthy = c("db", "running", %{health: "unhealthy"})
      assert problems([c("app", "running"), unhealthy]) == [unhealthy]

      stopped = [
        c("neon-local", "restarting", %{exit_code: 1}),
        c("worker", "exited", %{exit_code: 2}),
        c("cache", "created"),
        c("old", "dead")
      ]

      assert problems([c("app", "running") | stopped]) == stopped
    end

    test "a job that did its work isn't a problem, but the devcontainer stopping is" do
      assert problems([c("migrate", "exited", %{exit_code: 0})]) == []

      app = c("app", "exited", %{exit_code: 0})
      assert problems([app]) == [app]
    end

    test "nothing reported has nothing listed" do
      assert Containers.problems(nil, "app") == []
    end
  end
end
