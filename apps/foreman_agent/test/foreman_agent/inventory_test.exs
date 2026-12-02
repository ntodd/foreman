defmodule ForemanAgent.InventoryTest do
  use ExUnit.Case, async: true

  alias ForemanAgent.Inventory

  @e1 "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
  @e2 "0b8e3a6c-5d2f-4e1a-9c7b-3f2e1d0c9b8a"

  defp container(id, env_id, slug, service, state, extra \\ []) do
    %{
      "Id" => id,
      "State" => state,
      "Status" => Keyword.get(extra, :status, ""),
      "Labels" =>
        Map.merge(
          %{
            "foreman.env_id" => env_id,
            "foreman.slug" => slug,
            "com.docker.compose.service" => service
          },
          if(extra[:devcontainer], do: %{"foreman.devcontainer" => "true"}, else: %{})
        )
    }
  end

  defp states(containers),
    do: containers |> Inventory.from_containers() |> Enum.map(& &1.state)

  test "groups containers by environment and derives a state" do
    containers = [
      container("a1", @e1, "storefront-1", "app", "running"),
      container("a2", @e1, "storefront-1", "db", "running"),
      container("b1", @e2, "storefront-2", "app", "exited"),
      container("b2", @e2, "storefront-2", "db", "running")
    ]

    assert [
             %{env_id: @e2, slug: "storefront-2", state: "partial", containers: [_, _]},
             %{env_id: @e1, slug: "storefront-1", state: "running", containers: containers}
           ] = Enum.sort_by(Inventory.from_containers(containers), & &1.slug, :desc)

    assert %{id: "a1", service: "app", state: "running"} in containers
  end

  test "an environment with every container stopped is stopped" do
    containers = [
      container("a1", @e1, "storefront-1", "app", "exited"),
      container("a2", @e1, "storefront-1", "db", "created")
    ]

    assert [%{state: "stopped"}] = Inventory.from_containers(containers)
  end

  describe "a container that ran to completion" do
    test "doesn't make a running environment partial" do
      assert states([
               container("a1", @e1, "clerkcast-1", "app", "running", devcontainer: true),
               container("a2", @e1, "clerkcast-1", "db", "running"),
               container("a3", @e1, "clerkcast-1", "s3-init", "exited",
                 status: "Exited (0) 3 hours ago"
               )
             ]) == ["running"]
    end

    test "is still partial when it failed" do
      assert states([
               container("a1", @e1, "clerkcast-1", "app", "running", devcontainer: true),
               container("a2", @e1, "clerkcast-1", "s3-init", "exited",
                 status: "Exited (1) 3 hours ago"
               )
             ]) == ["partial"]
    end

    test "doesn't count when it's the devcontainer" do
      assert states([
               container("a1", @e1, "clerkcast-1", "app", "exited",
                 devcontainer: true,
                 status: "Exited (0) 2 minutes ago"
               ),
               container("a2", @e1, "clerkcast-1", "db", "running")
             ]) == ["partial"]
    end

    test "leaves a stopped environment stopped" do
      # A stop leaves Postgres at 0 (it exits cleanly on SIGTERM) and the
      # devcontainer killed.
      assert states([
               container("a1", @e1, "clerkcast-1", "app", "exited",
                 devcontainer: true,
                 status: "Exited (137) 1 minute ago"
               ),
               container("a2", @e1, "clerkcast-1", "db", "exited",
                 status: "Exited (0) 1 minute ago"
               ),
               container("a3", @e1, "clerkcast-1", "s3-init", "exited",
                 status: "Exited (0) 3 hours ago"
               )
             ]) == ["stopped"]
    end

    test "is stopped when nothing else is left" do
      assert states([
               container("a1", @e1, "clerkcast-1", "s3-init", "exited",
                 status: "Exited (0) 3 hours ago"
               )
             ]) == ["stopped"]
    end
  end

  # Protocol 12: what's wrong with a container, for the environment's page.
  describe "a container's problem" do
    defp one(container, details \\ %{}) do
      [%{containers: [c]}] = Inventory.from_containers([container], details)
      c
    end

    test "its exit code comes from Docker's status when it stopped or keeps restarting" do
      assert %{state: "exited", exit_code: 1} =
               one(
                 container("a1", @e1, "storefront-3", "neon-local", "exited",
                   status: "Exited (1) 3 minutes ago"
                 )
               )

      assert %{state: "restarting", exit_code: 2} =
               one(
                 container("a1", @e1, "storefront-3", "neon-local", "restarting",
                   status: "Restarting (2) 5 seconds ago"
                 )
               )

      refute Map.has_key?(
               one(container("a1", @e1, "storefront-3", "db", "created", status: "Created")),
               :exit_code
             )
    end

    test "its health check comes from Docker's status" do
      health = fn status ->
        one(container("a1", @e1, "storefront-3", "db", "running", status: status))[:health]
      end

      assert health.("Up 5 minutes (unhealthy)") == "unhealthy"
      assert health.("Up 3 seconds (health: starting)") == "starting"
      assert health.("Up 2 hours (healthy)") == "healthy"
      assert health.("Up 2 hours") == nil
      assert health.("Up 2 hours (Paused)") == nil
    end

    test "a healthy running container has nothing extra" do
      assert one(container("a1", @e1, "storefront-3", "app", "running", status: "Up 2 hours")) ==
               %{id: "a1", service: "app", state: "running"}
    end

    test "Docker's details add an out-of-memory kill, its error, when it stopped and the last health check" do
      details = %{
        "a1" => %{
          "State" => %{
            "OOMKilled" => true,
            "Error" => "  driver failed programming external connectivity\n",
            "FinishedAt" => "2026-12-01T15:21:40.123456789Z",
            "ExitCode" => 137,
            "Health" => %{
              "Status" => "unhealthy",
              "Log" => [%{"Output" => "older"}, %{"Output" => "pg_isready: no response\n"}]
            }
          }
        }
      }

      c =
        one(
          container("a1", @e1, "storefront-3", "db", "exited",
            status: "Exited (137) 1 minute ago"
          ),
          details
        )

      assert c.exit_code == 137
      assert c.oom_killed == true
      assert c.error == "driver failed programming external connectivity"
      assert c.finished_at == DateTime.to_unix(~U[2026-12-01 15:21:40Z])
      assert c.health_output == "pg_isready: no response"
    end

    test "leaves out what Docker doesn't know" do
      details = %{
        "a1" => %{
          "State" => %{
            "OOMKilled" => false,
            "Error" => "",
            "FinishedAt" => "0001-01-01T00:00:00Z",
            "ExitCode" => 0
          }
        }
      }

      assert one(
               container("a1", @e1, "storefront-3", "db", "created", status: "Created"),
               details
             ) ==
               %{id: "a1", service: "db", state: "created"}
    end

    test "takes the exit code from Docker's details when its status has none" do
      details = %{"a1" => %{"State" => %{"ExitCode" => 128, "Error" => "no such file"}}}

      assert %{exit_code: 128, error: "no such file"} =
               one(
                 container("a1", @e1, "storefront-3", "db", "created", status: "Created"),
                 details
               )
    end

    test "a running container's last stop isn't news" do
      details = %{"a1" => %{"State" => %{"FinishedAt" => "2026-12-01T15:21:40Z"}}}

      refute Map.has_key?(
               one(
                 container("a1", @e1, "storefront-3", "db", "running",
                   status: "Up 1 minute (unhealthy)"
                 ),
                 details
               ),
               :finished_at
             )
    end

    test "text from Docker is cut short and has no control characters" do
      details = %{
        "a1" => %{
          "State" => %{
            "Error" => "bad\e[31m thing " <> String.duplicate("x", 5000),
            "Health" => %{"Log" => [%{"Output" => String.duplicate("y", 5000)}]}
          }
        }
      }

      c =
        one(
          container("a1", @e1, "storefront-3", "db", "exited", status: "Exited (1) now"),
          details
        )

      assert byte_size(c.error) <= 1000
      assert String.starts_with?(c.error, "bad[31m thing")
      assert byte_size(c.health_output) <= 1000
    end
  end

  describe "needs_details?/1" do
    test "is true for a container that isn't running, or is failing its health check" do
      needs = fn state, status, extra ->
        Inventory.needs_details?(
          container("a1", @e1, "storefront-3", "db", state, [status: status] ++ extra)
        )
      end

      assert needs.("exited", "Exited (1) 3 minutes ago", [])
      assert needs.("restarting", "Restarting (1) 1 second ago", [])
      assert needs.("created", "Created", [])
      assert needs.("dead", "Dead", [])
      assert needs.("running", "Up 5 minutes (unhealthy)", [])
      # The devcontainer is meant to keep running.
      assert needs.("exited", "Exited (0) 3 minutes ago", devcontainer: true)

      refute needs.("running", "Up 5 minutes", [])
      refute needs.("running", "Up 5 minutes (healthy)", [])
      # A job that did its work.
      refute needs.("exited", "Exited (0) 3 hours ago", [])
    end
  end

  test "skips containers with labels that don't validate" do
    containers = [
      container("x", "../../etc", "storefront-1", "app", "running"),
      container("y", @e1, "Bad Slug", "app", "running")
    ]

    assert Inventory.from_containers(containers) == []
  end
end
