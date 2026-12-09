defmodule ForemanProtocol.ProtocolV14Test do
  @moduledoc """
  Protocol 14: the SHA-256 of the box's agent disk, in the join
  (`move.agent_disk`), and of the agent disk each VM booted with, in
  inventory (`agent_disk`). A VM that moves with its memory keeps the
  agent disk it mounted, so it can only go to a box whose disk has the
  same bytes. Both are optional: an older box says neither, and its VMs
  move without their memory.
  """
  use ExUnit.Case, async: true

  @env_id "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
  @digest String.duplicate("ab", 32)

  test "this build speaks protocol 14 and still accepts 6" do
    assert ForemanProtocol.version() == 14
    assert ForemanProtocol.compatible?(13)
    assert ForemanProtocol.compatible?(14)
    assert ForemanProtocol.compatible?(6)
    refute ForemanProtocol.compatible?(15)
  end

  defp join(move) do
    ForemanProtocol.cast_join(%{
      "agent_version" => "1.0.0",
      "protocol_version" => 14,
      "hostname" => "box",
      "os" => "linux",
      "arch" => "linux-amd64",
      "move" => move
    })
  end

  test "the join can say the box's agent disk" do
    assert {:ok, %{move: %{agent_disk: @digest}}} = join(%{"agent_disk" => @digest})
    assert {:ok, %{move: move}} = join(%{"cpu" => "x"})
    refute Map.has_key?(move, :agent_disk)
    assert {:error, _} = join(%{"agent_disk" => "not a digest"})
  end

  defp inventory(extra) do
    ForemanProtocol.Event.new("box.inventory", %{
      environments: [Map.merge(%{env_id: @env_id, slug: "storefront-3", state: "running"}, extra)]
    })
  end

  test "an environment can say the agent disk its VM booted with" do
    assert {:ok, event} = inventory(%{agent_disk: @digest})
    assert [%{agent_disk: @digest}] = event.payload.environments
  end

  test "a protocol 13 report leaves it out" do
    assert {:ok, event} = inventory(%{})
    assert [entry] = event.payload.environments
    refute Map.has_key?(entry, :agent_disk)
  end

  test "anything but a SHA-256 is refused" do
    assert {:error, _} = inventory(%{agent_disk: "abc"})
    assert {:error, _} = inventory(%{agent_disk: String.duplicate("AB", 32)})
  end
end
