defmodule ForemanProtocol.ProtocolV12Test do
  @moduledoc """
  Protocol 12: inventory says what's wrong with a container that isn't
  running (or is failing its health check), and why the box couldn't see
  inside a VM. Every field is optional, so a protocol 11 report is still
  valid, and the agent leaves out what it doesn't know.
  """
  use ExUnit.Case, async: true

  @env_id "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"

  test "this build speaks protocol 12 and still accepts 6" do
    assert ForemanProtocol.version() == 12
    assert ForemanProtocol.compatible?(11)
    assert ForemanProtocol.compatible?(12)
    assert ForemanProtocol.compatible?(6)
    refute ForemanProtocol.compatible?(13)
  end

  describe "box.inventory's problem details" do
    defp inventory(entry_extra, container_extra \\ %{}) do
      container = Map.merge(%{id: "abc", service: "neon-local", state: "exited"}, container_extra)

      ForemanProtocol.Event.new("box.inventory", %{
        environments: [
          Map.merge(
            %{env_id: @env_id, slug: "storefront-3", state: "partial", containers: [container]},
            entry_extra
          )
        ]
      })
    end

    test "a container can say how it stopped and how its health check is doing" do
      details = %{
        exit_code: 1,
        finished_at: 1_798_800_000,
        oom_killed: true,
        error: "driver failed programming external connectivity",
        health: "unhealthy",
        health_output: "pg_isready: no response"
      }

      assert {:ok, event} = inventory(%{}, details)
      assert [%{containers: [container]}] = event.payload.environments
      assert Map.take(container, Map.keys(details)) == details
    end

    test "a protocol 11 report leaves them all out" do
      assert {:ok, event} = inventory(%{})
      assert [%{containers: [container]} = entry] = event.payload.environments
      assert container == %{id: "abc", service: "neon-local", state: "exited"}
      refute Map.has_key?(entry, :reason)
      refute Map.has_key?(entry, :detail)
    end

    test "an environment can say why the box couldn't see inside its VM" do
      for reason <- ~w(vm_unknown guest_unreachable guest_error guest_invalid) do
        assert {:ok, event} = inventory(%{reason: reason, detail: "timeout", containers: []})
        assert [%{reason: ^reason, detail: "timeout"}] = event.payload.environments
      end

      assert {:error, _} = inventory(%{reason: "gremlins"})
    end

    test "refuses what can't be right" do
      assert {:error, _} = inventory(%{}, %{exit_code: -1})
      assert {:error, _} = inventory(%{}, %{health: "fine"})
      assert {:error, _} = inventory(%{}, %{error: String.duplicate("x", 5000)})
      assert {:error, _} = inventory(%{}, %{health_output: String.duplicate("x", 5000)})
      assert {:error, _} = inventory(%{detail: String.duplicate("x", 5000)})
      assert {:error, _} = inventory(%{}, %{finished_at: "yesterday"})
    end
  end
end
