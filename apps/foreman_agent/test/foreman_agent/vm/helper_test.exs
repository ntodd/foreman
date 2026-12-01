defmodule ForemanAgent.VM.HelperTest do
  # The agent's side of foreman-vmctl, against a stand-in on a unix socket
  # that answers each request line from a table (Test.FakeVmctl).
  use ExUnit.Case, async: true

  alias ForemanAgent.Config
  alias ForemanAgent.Test.FakeVmctl
  alias ForemanAgent.VM.Helper

  @too_old "the VM helper is missing or too old; re-run the install script"
  @no_landlock "this box's kernel has no Landlock: environment VMs need Linux 6.2 or later with landlock in its LSM list"

  setup do
    # Unix socket paths are short on macOS; System.tmp_dir/0 is long there.
    dir = Path.join("/tmp", "fmh-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{socket: Path.join(dir, "vmctl.sock")}
  end

  defp helper(ctx, answers), do: FakeVmctl.start(ctx.socket, answers)

  describe "ready/1" do
    test "a current helper on a kernel with Landlock is ready", ctx do
      config = helper(ctx, %{"version" => "ok 4", "landlock" => "ok"})
      assert Helper.ready(config) == :ok
    end

    test "a helper that immediately recycles addresses cannot release a lease", ctx do
      config = helper(ctx, %{"version" => "ok 3"})
      assert Helper.ready(config) == {:error, @too_old}
      assert Helper.release(config, "env") == {:error, @too_old}
    end

    test "a helper with shared-ownership VM taps is too old", ctx do
      config = helper(ctx, %{"version" => "ok 2"})
      assert Helper.ready(config) == {:error, @too_old}
    end

    test "a box whose kernel has no Landlock says so, in the helper's words", ctx do
      config = helper(ctx, %{"version" => "ok 4", "landlock" => "error " <> @no_landlock})
      assert Helper.ready(config) == {:error, @no_landlock}
    end

    test "a box with no helper isn't ready", ctx do
      assert Helper.ready(%Config{vmctl_socket: ctx.socket}) == {:error, @too_old}
    end
  end

  describe "tap/2" do
    test "names the tap the helper gave the VM", ctx do
      config = helper(ctx, %{"tap" => "ok fm-vm3"})
      assert Helper.tap(config, "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f") == {:ok, "fm-vm3"}
      assert_received {:vmctl, "tap 6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"}
    end

    test "says so when the VM has none", ctx do
      config = helper(ctx, %{"tap" => "error the environment has no address"})

      assert Helper.tap(config, "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f") ==
               {:error, "the environment has no address"}
    end
  end

  describe "start/3" do
    @env "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"
    @vm_spec %{cpus: 2, memory_mb: 2048, guest: String.duplicate("a", 64), agent_version: "1.2.3"}

    test "names the address slot to a helper that takes one", ctx do
      config = helper(ctx, %{"version" => "ok 5", "start" => "ok started fm-vm300 10.250.4.178"})
      assert {:ok, _} = Helper.start(config, @env, Map.put(@vm_spec, :net_slot, 300))
      assert_received {:vmctl, "start " <> args}
      assert String.ends_with?(args, " 1.2.3 300")
    end

    test "leaves it out for an older helper, which picks one itself", ctx do
      config = helper(ctx, %{"version" => "ok 4", "start" => "ok started fm-vm0 10.250.0.2"})
      assert {:ok, _} = Helper.start(config, @env, Map.put(@vm_spec, :net_slot, 300))
      assert_received {:vmctl, "start " <> args}
      assert String.ends_with?(args, " 1.2.3")
    end

    test "and without one", ctx do
      config = helper(ctx, %{"version" => "ok 5", "start" => "ok started fm-vm0 10.250.0.2"})
      assert {:ok, _} = Helper.start(config, @env, @vm_spec)
      assert_received {:vmctl, "start " <> args}
      assert String.ends_with?(args, " 1.2.3")
    end
  end

  describe "pool/1" do
    test "says the box's address pool", ctx do
      config = helper(ctx, %{"version" => "ok 5", "pool" => "ok 10.250"})
      assert Helper.pool(config) == {:ok, "10.250"}
    end

    test "an older helper can't say", ctx do
      config = helper(ctx, %{"version" => "ok 4"})
      assert Helper.pool(config) == :error
    end
  end

  describe "limit/4" do
    @env "6f1c1d1e-9a3b-4c1f-8f5e-2d7a9b0c1e2f"

    test "makes room for a VM's snapshot, and puts its limit back", ctx do
      config = helper(ctx, %{"version" => "ok 6", "limit" => "ok 4608"})

      assert Helper.limit(config, @env, 2048, :saving) == :ok
      assert_received {:vmctl, "limit " <> @env <> " 2048 saving"}

      assert Helper.limit(config, @env, 2048, :running) == :ok
      assert_received {:vmctl, "limit " <> @env <> " 2048"}
    end

    test "says why the helper wouldn't", ctx do
      config =
        helper(ctx, %{"version" => "ok 6", "limit" => "error the environment's VM isn't running"})

      assert Helper.limit(config, @env, 2048, :saving) ==
               {:error, "the environment's VM isn't running"}
    end

    test "an older helper can't, and isn't asked", ctx do
      config = helper(ctx, %{"version" => "ok 5"})
      assert Helper.limit(config, @env, 2048, :saving) == :unsupported
      refute_received {:vmctl, "limit " <> _}
    end
  end
end
