defmodule ForemanAgent.VMMoveTest do
  # Moving an environment's VM between two boxes, both in this VM: each
  # box has its own VM directory, and the disks go across through
  # ForemanAgent.Test.FakeTransfer. Changes the cached config, so not
  # async.
  use ExUnit.Case, async: false

  alias ForemanAgent.{Config, VM}
  alias ForemanAgent.Test.{FakeMachine, FakeTransfer}
  alias ForemanAgent.VM.Move

  @env "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
  @move "9b8a7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d"
  @token Base.encode64(:binary.copy(<<7>>, 32))

  setup do
    dir = Path.join("/tmp", "fmm-#{System.unique_integer([:positive])}")
    saved = Config.get()

    on_exit(fn ->
      Config.put(saved)
      File.rm_rf(dir)
    end)

    sha = String.duplicate("c", 64)

    box = fn name ->
      root = Path.join(dir, name)
      File.mkdir_p!(Path.join([root, "guest", sha]))
      File.write!(Path.join([root, "guest", sha, "root.raw"]), "pristine root")

      %{
        saved
        | mode: :host,
          vm_root: Path.join(root, "vms"),
          guest_root: Path.join(root, "guest"),
          secrets_root: Path.join(root, "run"),
          machine: FakeMachine,
          move_transfer: FakeTransfer,
          guest_sha256: sha
      }
    end

    from = box.("from")
    to = box.("to")
    test = self()
    FakeMachine.configure(test: test, handler: fn _cmd, _log -> {:ok, %{}} end)

    ctx = fn config ->
      %{
        config: config,
        runner: ForemanAgent.RunnerMock,
        log: fn s, d -> send(test, {:log, s, d}) end
      }
    end

    %{from: from, to: to, from_ctx: ctx.(from), to_ctx: ctx.(to), sha: sha}
  end

  # An environment's VM on the box `config` is: its disks and record, and,
  # suspended, its snapshot.
  defp vm(config, opts \\ []) do
    paths = VM.paths(config, @env)
    File.mkdir_p!(paths.dir)
    File.write!(paths.data, "the environment's data")
    File.write!(paths.root, "root, as the guest left it")

    booted = %{
      "agent" => ForemanAgent.Identity.version(),
      "guest" => config.guest_sha256,
      "cpus" => 2,
      "memory_mb" => 4096
    }

    VM.write_meta(config, @env, %{
      "slug" => "hello-1",
      "guest" => config.guest_sha256,
      "cpus" => 2,
      "memory_mb" => 4096,
      "agent" => ForemanAgent.Identity.version(),
      "booted" => booted
    })

    if opts[:suspended] do
      File.mkdir_p!(paths.snapshot)

      for name <- ~w(config.json state.json memory-ranges),
          do: File.write!(Path.join(paths.snapshot, name), "saved #{name}")
    end

    paths
  end

  defp payload(mode, extra \\ %{}) do
    Map.merge(
      %{env_id: @env, slug: "hello-1", move_id: @move, token: @token, mode: mode},
      extra
    )
  end

  defp move(ctx, mode, in_extra \\ %{}) do
    log = ctx.to_ctx.log
    receiver = Task.async(fn -> Move.move_in(payload(mode, in_extra), log, ctx.to_ctx) end)

    sent =
      Move.move_out(payload(mode, %{to: "100.74.27.51:7311"}), ctx.from_ctx.log, ctx.from_ctx)

    {sent, Task.await(receiver, 5_000)}
  end

  describe "cold" do
    test "the disk goes across, and the VM is on the other box, stopped", ctx do
      vm(ctx.from)
      assert {{:ok, %{"sent" => true}}, {:ok, %{"state" => "stopped"}}} = move(ctx, "cold")

      to = VM.paths(ctx.to, @env)
      assert File.read!(to.data) == "the environment's data"
      # Its root disk is made again from this box's guest image.
      refute File.exists?(to.root)

      assert {:ok, %{"slug" => "hello-1", "arrived_by" => @move} = meta} =
               VM.read_meta(ctx.to, @env)

      refute Map.has_key?(meta, "booted")
      assert VM.list(ctx.to) == [@env]
    end

    test "the box it left keeps it until it's told the move is done", ctx do
      vm(ctx.from)
      move(ctx, "cold")
      assert {:ok, %{"moving" => @move}} = VM.read_meta(ctx.from, @env)
      assert File.exists?(VM.paths(ctx.from, @env).data)

      assert {:ok, _} =
               Move.done(
                 %{env_id: @env, move_id: @move, outcome: "moved"},
                 ctx.from_ctx.log,
                 ctx.from_ctx
               )

      refute File.exists?(VM.paths(ctx.from, @env).dir)
      assert VM.read_meta(ctx.from, @env) == {:error, :none}
      assert_received {:machine, :release, @env}
    end

    test "while it's moving, nothing boots it here", ctx do
      vm(ctx.from)
      move(ctx, "cold")
      assert {:error, message} = Move.check_not_moving(ctx.from, @env)
      assert message =~ "moving to another box"
    end

    test "called off, the box it left carries on with it", ctx do
      vm(ctx.from)
      move(ctx, "cold")

      assert {:ok, _} =
               Move.done(
                 %{env_id: @env, move_id: @move, outcome: "aborted"},
                 ctx.from_ctx.log,
                 ctx.from_ctx
               )

      assert {:ok, meta} = VM.read_meta(ctx.from, @env)
      refute Map.has_key?(meta, "moving")
      assert Move.check_not_moving(ctx.from, @env) == :ok
    end

    test "called off, the box it went to deletes what it got", ctx do
      vm(ctx.from)
      move(ctx, "cold")

      assert {:ok, _} =
               Move.done(
                 %{env_id: @env, move_id: @move, outcome: "aborted"},
                 ctx.to_ctx.log,
                 ctx.to_ctx
               )

      refute File.exists?(VM.paths(ctx.to, @env).dir)
      assert VM.read_meta(ctx.to, @env) == {:error, :none}
    end

    test "a done for another move leaves a VM alone", ctx do
      vm(ctx.from)
      move(ctx, "cold")
      other = "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"

      assert {:ok, %{"kept" => true}} =
               Move.done(
                 %{env_id: @env, move_id: other, outcome: "moved"},
                 ctx.from_ctx.log,
                 ctx.from_ctx
               )

      assert File.exists?(VM.paths(ctx.from, @env).data)
    end

    test "a VM that's running isn't sent cold", ctx do
      vm(ctx.from)
      :ets.insert(FakeMachine, {{:vm, @env}, self()})

      assert {:error, message} =
               Move.move_out(payload("cold", %{to: "a:1"}), ctx.from_ctx.log, ctx.from_ctx)

      assert message =~ "running"
    after
      :ets.delete(FakeMachine, {:vm, @env})
    end

    test "a failed send leaves it where it was, and the other box with nothing", ctx do
      vm(ctx.from)
      FakeTransfer.fail_next("the connection dropped")
      assert {{:error, "the connection dropped"}, {:error, _}} = move(ctx, "cold")

      assert {:ok, meta} = VM.read_meta(ctx.from, @env)
      refute Map.has_key?(meta, "moving")
      refute File.exists?(VM.paths(ctx.to, @env).dir)
      assert File.ls!(ctx.to.vm_root) |> Enum.reject(&(&1 == ".records")) == []
    end

    test "a box that already has a VM for it refuses another", ctx do
      vm(ctx.from)
      vm(ctx.to)

      assert {:error, message} = Move.move_in(payload("cold"), ctx.to_ctx.log, ctx.to_ctx)
      assert message =~ "already"
    end
  end

  describe "suspended" do
    test "its disks and saved memory go across, and it's suspended on the other box", ctx do
      vm(ctx.from, suspended: true)

      assert {{:ok, _},
              {:ok, %{"state" => "suspended", "vm_size" => %{"cpus" => 2, "memory_mb" => 4096}}}} =
               move(ctx, "suspended", %{net_slot: 300})

      to = VM.paths(ctx.to, @env)
      assert File.read!(to.root) == "root, as the guest left it"
      assert File.read!(Path.join(to.snapshot, "memory-ranges")) == "saved memory-ranges"
      assert VM.suspended?(ctx.to, @env)
      assert_received {:machine, {:reserve, 300}, @env}
    end

    test "it has to be suspended", ctx do
      vm(ctx.from)

      assert {:error, message} =
               Move.move_out(payload("suspended", %{to: "a:1"}), ctx.from_ctx.log, ctx.from_ctx)

      assert message =~ "isn't suspended"
    end

    test "a box on another guest image can't resume it", ctx do
      vm(ctx.from, suspended: true)
      to = %{ctx.to | guest_sha256: String.duplicate("d", 64)}
      File.mkdir_p!(Path.join(to.guest_root, to.guest_sha256))
      File.write!(Path.join([to.guest_root, to.guest_sha256, "root.raw"]), "other root")
      ctx = %{ctx | to: to, to_ctx: %{ctx.to_ctx | config: to}}

      assert {{:ok, _}, {:error, message}} = move(ctx, "suspended", %{net_slot: 3})
      assert message =~ "guest image"
      refute File.exists?(VM.paths(to, @env).dir)
    end
  end
end
