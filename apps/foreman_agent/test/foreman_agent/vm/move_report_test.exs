defmodule ForemanAgent.VM.MoveReportTest do
  @moduledoc """
  What the join says about moves: where environments moving here come in,
  and what a VM moving with its memory would have to match.
  """
  use ExUnit.Case, async: true

  alias ForemanAgent.Config
  alias ForemanAgent.Test.FakeVmctl
  alias ForemanAgent.VM.MoveReport

  setup do
    dir = Path.join("/tmp", "fmr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "proc/sys/kernel"))
    on_exit(fn -> File.rm_rf(dir) end)

    File.write!(Path.join(dir, "proc/cpuinfo"), """
    processor\t: 0
    vendor_id\t: AuthenticAMD
    model name\t: AMD Ryzen Threadripper 9980X 64-Cores
    flags\t\t: fpu vme sse2 avx2 svm

    processor\t: 1
    vendor_id\t: AuthenticAMD
    model name\t: AMD Ryzen Threadripper 9980X 64-Cores
    flags\t\t: fpu vme sse2 avx2 svm
    """)

    File.write!(Path.join(dir, "proc/sys/kernel/osrelease"), "6.12.118+deb13-amd64\n")

    config =
      FakeVmctl.start(Path.join(dir, "vmctl.sock"), %{"version" => "ok 5", "pool" => "ok 10.250"})

    %{
      config: %{
        config
        | proc: Path.join(dir, "proc"),
          guest_sha256: String.duplicate("c", 64),
          move_address: "100.74.27.50"
      }
    }
  end

  test "says where moves come in and what they need to match", ctx do
    report = MoveReport.report(ctx.config)

    assert report.address == "100.74.27.50"
    assert report.port == 7311
    assert report.cpu == "AMD Ryzen Threadripper 9980X 64-Cores"
    assert report.kernel == "6.12.118+deb13-amd64"
    assert report.guest == String.duplicate("c", 64)
    assert report.pool == "10.250"
    assert report.cpu_flags =~ ~r/\A[0-9a-f]{64}\z/
  end

  test "says the SHA-256 of the box's agent disk", ctx do
    disks = Path.join(Path.dirname(ctx.config.proc), "agent-disks")
    File.mkdir_p!(disks)
    File.write!(Path.join(disks, "#{ForemanAgent.Identity.version()}.img"), "disk")

    report = MoveReport.report(%{ctx.config | agent_disks: disks})
    assert report.agent_disk == Base.encode16(:crypto.hash(:sha256, "disk"), case: :lower)
  end

  test "an agent that can't make its agent disk leaves it out", ctx do
    # Not running from a release, as in these tests.
    disks = Path.join(Path.dirname(ctx.config.proc), "agent-disks")
    refute Map.has_key?(MoveReport.report(%{ctx.config | agent_disks: disks}), :agent_disk)
  end

  test "the flags' digest doesn't depend on their order", ctx do
    a = MoveReport.report(ctx.config).cpu_flags
    path = Path.join(ctx.config.proc, "cpuinfo")

    File.write!(
      path,
      String.replace(File.read!(path), "fpu vme sse2 avx2 svm", "svm avx2 sse2 vme fpu")
    )

    assert MoveReport.report(ctx.config).cpu_flags == a
  end

  test "it's cast by the protocol's join spec", ctx do
    assert {:ok, %{move: move}} =
             ForemanProtocol.cast_join(%{
               "agent_version" => "1.0.0",
               "protocol_version" => ForemanProtocol.version(),
               "hostname" => "box",
               "os" => "linux",
               "arch" => "linux-amd64",
               "move" => ForemanProtocol.dump_join(%{move: MoveReport.report(ctx.config)})["move"]
             })

    assert move.address == "100.74.27.50"
  end

  test "with no address for moves, leaves it out", ctx do
    config = %{ctx.config | move_address: nil, move_interface: "no-such-interface0"}
    report = MoveReport.report(config)
    refute Map.has_key?(report, :address)
    refute Map.has_key?(report, :port)
    assert report.cpu
  end

  test "an older VM helper can't say its pool", ctx do
    config =
      FakeVmctl.start(Path.join(Path.dirname(ctx.config.proc), "old.sock"), %{"version" => "ok 4"})

    report = MoveReport.report(%{ctx.config | vmctl_socket: config.vmctl_socket})
    refute Map.has_key?(report, :pool)
  end
end
