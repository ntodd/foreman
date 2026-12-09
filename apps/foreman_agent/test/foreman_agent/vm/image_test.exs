defmodule ForemanAgent.VM.ImageTest do
  # The agent disk: a VM that moves with its memory keeps the filesystem
  # it mounted, so every box has to make the same bytes for a release.
  use ExUnit.Case, async: true

  import Mox

  alias ForemanAgent.{Config, Identity, RunnerMock}
  alias ForemanAgent.VM.Image

  setup :verify_on_exit!

  setup do
    dir = Path.join(System.tmp_dir!(), "fm-image-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    %{
      dir: dir,
      release: release(Path.join(dir, "release"), 1..5),
      config: %{Config.get() | agent_disks: Path.join(dir, "agent-disks")}
    }
  end

  # A release with the agent's start script and some modules, written in
  # the order given.
  defp release(dir, order) do
    File.mkdir_p!(Path.join(dir, "bin"))
    File.mkdir_p!(Path.join([dir, "lib", "app", "ebin"]))
    File.write!(Path.join([dir, "bin", "foreman_agent"]), "#!/bin/sh\n")
    File.chmod!(Path.join([dir, "bin", "foreman_agent"]), 0o755)

    for i <- order do
      path = Path.join([dir, "lib", "app", "ebin", "mod_#{i}.beam"])
      File.write!(path, "module #{i}\n")
      File.touch!(path, 1_700_000_000)
    end

    dir
  end

  defp ok, do: {:ok, %{status: 0, output: ""}}
  defp sha256(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)
  defp quiet(_stream, _data), do: :ok

  describe "making the agent disk" do
    test "it's made from a copy of the release with fixed times, a fixed filesystem id and a fixed hash seed",
         ctx do
      id = Image.filesystem_id(Identity.version())
      parent = self()

      expect(RunnerMock, :run, fn "cp", ["-a", source, copy], _opts ->
        assert source == ctx.release
        # In a dot-named directory of its own, whose time is left alone:
        # box.gc takes an old dot-name for abandoned work.
        stage = Path.dirname(copy)
        assert Path.dirname(stage) == ctx.config.agent_disks
        assert String.starts_with?(Path.basename(stage), ".")
        File.cp_r!(source, copy)
        ok()
      end)

      expect(RunnerMock, :run, fn "find", [copy | touch], _opts ->
        assert touch == ["-exec", "touch", "-h", "-d", "@946684800", "{}", "+"]
        send(parent, {:copy, copy})
        ok()
      end)

      expect(RunnerMock, :run, fn "mkfs.ext4", args, opts ->
        assert_received {:copy, copy}

        assert ["-q", "-F", "-L", "fm-agent", "-U", ^id, "-E", extended, "-d", ^copy, tmp, _size] =
                 args

        assert extended == "hash_seed=#{id},root_owner=0:0"

        assert opts[:env] == %{
                 "SOURCE_DATE_EPOCH" => "946684800",
                 "E2FSPROGS_FAKE_TIME" => "946684800"
               }

        File.write!(tmp, "the image")
        ok()
      end)

      assert {:ok, disk} = Image.ensure_agent_disk(ctx.config, RunnerMock, &quiet/2, ctx.release)
      assert disk.version == Identity.version()
      assert disk.path == Path.join(ctx.config.agent_disks, "#{Identity.version()}.img")
      assert File.read!(disk.path) == "the image"
      assert disk.digest == sha256("the image")
      # Only the image is left.
      assert File.ls!(ctx.config.agent_disks) == ["#{Identity.version()}.img"]
    end

    test "a failed build leaves nothing behind", ctx do
      expect(RunnerMock, :run, fn "cp", ["-a", _source, copy], _opts ->
        File.mkdir_p!(copy)
        ok()
      end)

      expect(RunnerMock, :run, fn "find", _args, _opts -> ok() end)

      expect(RunnerMock, :run, fn "mkfs.ext4", _args, _opts ->
        {:ok, %{status: 1, output: "mkfs.ext4: no space left"}}
      end)

      assert {:error, message} =
               Image.ensure_agent_disk(ctx.config, RunnerMock, &quiet/2, ctx.release)

      assert message =~ "no space left"
      assert File.ls!(ctx.config.agent_disks) == []
    end

    test "the filesystem id is the same for a version on every box, and differs between versions" do
      id = Image.filesystem_id("0.9.5")
      assert id =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
      assert Image.filesystem_id("0.9.5") == id
      refute Image.filesystem_id("0.9.6") == id
    end
  end

  describe "an agent disk's digest" do
    test "one already made is given with its SHA-256", ctx do
      File.mkdir_p!(ctx.config.agent_disks)
      File.write!(Path.join(ctx.config.agent_disks, "#{Identity.version()}.img"), "disk")

      assert {:ok, %{digest: digest}} =
               Image.ensure_agent_disk(ctx.config, RunnerMock, &quiet/2, ctx.release)

      assert digest == sha256("disk")
      assert Image.current_agent_disk_digest(ctx.config) == sha256("disk")
    end

    test "a disk replaced since is hashed again", ctx do
      path = Path.join(ctx.config.agent_disks, "#{Identity.version()}.img")
      File.mkdir_p!(ctx.config.agent_disks)
      File.write!(path, "first")
      assert Image.current_agent_disk_digest(ctx.config) == sha256("first")

      File.write!(path <> ".new", "second")
      File.rename!(path <> ".new", path)
      assert Image.current_agent_disk_digest(ctx.config) == sha256("second")
    end

    test "there's none for a box that hasn't made its disk", ctx do
      assert Image.current_agent_disk_digest(ctx.config) == nil
    end
  end

  # The real thing, where mkfs.ext4 is new enough to set every time to
  # SOURCE_DATE_EPOCH (1.47.1). Older ones copy each file's ctime, which
  # nothing but the clock sets, so two boxes on one never make the same
  # disk, and their VMs move cold.
  mke2fs_version =
    with path when is_binary(path) <- System.find_executable("mkfs.ext4"),
         {out, _} <- System.cmd(path, ["-V"], stderr_to_stdout: true),
         [_, version] <- Regex.run(~r/mke2fs (\d+\.\d+(?:\.\d+)?)/, out) do
      version |> String.split(".") |> Enum.map(&String.to_integer/1)
    else
      _ -> nil
    end

  if mke2fs_version == nil or mke2fs_version < [1, 47, 1],
    do: @tag(skip: "needs mkfs.ext4 1.47.1 or later")

  test "two boxes make the same bytes from the same release, unpacked differently", ctx do
    second = release(Path.join(ctx.dir, "second-release"), 5..1//-1)
    # Unpacked at another time: the directories' times differ.
    for dir <- [second, Path.join(second, "lib"), Path.join(second, "bin")],
        do: File.touch!(dir, 1_600_000_000)

    runner = ForemanAgent.Runner.Local
    box_a = %{ctx.config | agent_disks: Path.join(ctx.dir, "box-a")}
    box_b = %{ctx.config | agent_disks: Path.join(ctx.dir, "box-b")}

    assert {:ok, a} = Image.ensure_agent_disk(box_a, runner, &quiet/2, ctx.release)
    # Made at another time, too.
    Process.sleep(1_100)
    assert {:ok, b} = Image.ensure_agent_disk(box_b, runner, &quiet/2, second)
    assert a.digest == b.digest
    assert File.read!(a.path) == File.read!(b.path)
  end
end
