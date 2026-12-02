defmodule ForemanProtocol.ProtocolV13Test do
  @moduledoc """
  Protocol 13: inventory says which address slot each environment's VM
  holds on the box (`net_slot`). A VM started before the control plane
  gave out slots picked its own, so the control plane can't know it any
  other way. It's optional: a protocol 12 report is still valid, and the
  agent leaves it out for a VM that holds none.
  """
  use ExUnit.Case, async: true

  @env_id "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"

  test "this build speaks protocol 13 and still accepts 6" do
    assert ForemanProtocol.version() == 13
    assert ForemanProtocol.compatible?(12)
    assert ForemanProtocol.compatible?(13)
    assert ForemanProtocol.compatible?(6)
    refute ForemanProtocol.compatible?(14)
  end

  defp inventory(extra) do
    ForemanProtocol.Event.new("box.inventory", %{
      environments: [Map.merge(%{env_id: @env_id, slug: "storefront-3", state: "running"}, extra)]
    })
  end

  test "an environment can say which address slot its VM holds" do
    assert {:ok, event} = inventory(%{net_slot: 7})
    assert [%{net_slot: 7}] = event.payload.environments

    assert {:ok, event} = inventory(%{net_slot: 0})
    assert [%{net_slot: 0}] = event.payload.environments
  end

  test "a protocol 12 report leaves it out" do
    assert {:ok, event} = inventory(%{})
    assert [entry] = event.payload.environments
    refute Map.has_key?(entry, :net_slot)
  end

  test "a slot outside the pool is refused" do
    assert {:error, _} = inventory(%{net_slot: 16_384})
    assert {:error, _} = inventory(%{net_slot: -1})
    assert {:error, _} = inventory(%{net_slot: "3"})
  end
end
