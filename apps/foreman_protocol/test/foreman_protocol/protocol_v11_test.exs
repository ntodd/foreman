defmodule ForemanProtocol.ProtocolV11Test do
  @moduledoc """
  Protocol 11: environments can move between boxes. The join says where
  a box takes moves in and what a moving VM would need to match there
  (its CPU, kernel and guest image); commands that boot a VM name the
  address slot the control plane gave the environment, the same on every
  box, so a VM keeps its address when it moves.
  """
  use ExUnit.Case, async: true

  alias ForemanProtocol.Command

  @join %{
    "agent_version" => "0.9.0",
    "protocol_version" => 11,
    "hostname" => "box",
    "os" => "linux",
    "arch" => "linux-amd64"
  }

  @move %{
    "address" => "100.74.27.50",
    "port" => 7311,
    "cpu" => "AMD Ryzen Threadripper 9980X 64-Cores",
    "cpu_flags" => String.duplicate("a", 64),
    "kernel" => "6.12.118+deb13-amd64",
    "guest" => String.duplicate("b", 64),
    "pool" => "10.250"
  }

  test "this build speaks protocol 11 and still accepts 6" do
    assert ForemanProtocol.version() == 11
    assert ForemanProtocol.compatible?(10)
    assert ForemanProtocol.compatible?(11)
    assert ForemanProtocol.compatible?(6)
    refute ForemanProtocol.compatible?(12)
  end

  test "the join says where moves come in and what they need to match" do
    assert {:ok, join} = ForemanProtocol.cast_join(Map.put(@join, "move", @move))
    assert join.move.address == "100.74.27.50"
    assert join.move.port == 7311
    assert join.move.cpu_flags == String.duplicate("a", 64)
  end

  test "a box with no address for moves leaves it out, and still says what it runs" do
    move = Map.drop(@move, ["address", "port"])
    assert {:ok, join} = ForemanProtocol.cast_join(Map.put(@join, "move", move))
    refute Map.has_key?(join.move, :address)
  end

  test "the address has to be an IPv4 address" do
    for bad <- ["box.example", "100.74.27.256", "1.2.3", "::1", "1.2.3.4; rm"] do
      assert {:error, _} =
               ForemanProtocol.cast_join(Map.put(@join, "move", %{@move | "address" => bad})),
             bad
    end
  end

  test "commands that boot a VM can name its address slot" do
    env = %{env_id: ForemanProtocol.uuid(), slug: "hello-1"}

    assert {:ok, %{payload: %{net_slot: 42}}} =
             Command.new("env.start", Map.put(env, :net_slot, 42))

    up =
      Map.merge(env, %{
        repo: "acme/hello",
        clone_url: "https://github.com/acme/hello.git",
        branch: "main",
        net_slot: 0
      })

    for type <- ["env.create", "env.rebuild"] do
      assert {:ok, %{payload: %{net_slot: 0}}} = Command.new(type, up)
    end

    assert {:ok, %{payload: %{net_slot: 16_383}}} =
             Command.new("env.restart", Map.merge(env, %{mode: "all", net_slot: 16_383}))
  end

  test "a slot is one of the 16,384 /30s of a /16" do
    env = %{env_id: ForemanProtocol.uuid(), slug: "hello-1"}
    assert {:error, _} = Command.new("env.start", Map.put(env, :net_slot, 16_384))
    assert {:error, _} = Command.new("env.start", Map.put(env, :net_slot, -1))
  end

  describe "moves" do
    @token Base.encode64(:crypto.strong_rand_bytes(32))

    defp move(extra) do
      Map.merge(
        %{
          env_id: ForemanProtocol.uuid(),
          slug: "hello-1",
          move_id: ForemanProtocol.uuid(),
          token: @token,
          mode: "suspended"
        },
        extra
      )
    end

    test "env.move_in has the box that takes it get ready for it" do
      assert {:ok, cmd} =
               Command.new(
                 "env.move_in",
                 move(%{limits: %{cpus: 2, memory_mb: 4096}, net_slot: 7, from: "desk"})
               )

      assert cmd.payload.mode == "suspended"
      assert cmd.payload.net_slot == 7
    end

    test "env.move_out sends it to where the other box takes moves" do
      assert {:ok, cmd} = Command.new("env.move_out", move(%{to: "100.74.27.51:7311"}))
      assert cmd.payload.to == "100.74.27.51:7311"
      assert {:error, _} = Command.new("env.move_out", move(%{to: "not a host; rm"}))
    end

    test "a move is cold, suspended or live" do
      assert {:error, _} = Command.new("env.move_out", move(%{mode: "teleport", to: "a:1"}))
    end

    test "the token is a secret, and never shown" do
      {:ok, cmd} = Command.new("env.move_out", move(%{to: "100.74.27.51:7311"}))
      refute inspect(cmd) =~ @token
    end

    test "env.move_done tells each box how it ended" do
      for outcome <- ["moved", "aborted"] do
        assert {:ok, _} =
                 Command.new("env.move_done", %{
                   env_id: ForemanProtocol.uuid(),
                   move_id: ForemanProtocol.uuid(),
                   outcome: outcome
                 })
      end
    end
  end
end
