defmodule Foreman.BoxesRebootPlanTest do
  @moduledoc """
  Rebooting a box with its environments suspended first: each running
  environment is saved to disk, the box reboots once they all are, and
  they resume when it's back, processes and all.
  """
  use Foreman.DataCase

  alias Foreman.{Agents, Boxes, Environments, Operations, Scope}
  alias Foreman.Boxes.Reboots
  alias ForemanProtocol.{Command, Event}

  @boot "0b5a1f0e-7d1c-4c5e-9a43-5f1e2d3c4b5a"
  @next_boot "9f1e2d3c-4b5a-4c5e-9a43-0b5a1f0e7d1c"

  setup do
    owner = user_fixture()
    admin = Scope.for_user(user_fixture(role: "admin"))
    box = box_fixture(owner_user_id: owner.id, name: "desk", can_restart: true, boot_id: @boot)
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    %{admin: admin, owner: owner, box: box}
  end

  defp env(ctx, attrs \\ []),
    do: environment_fixture([user: ctx.owner, box: ctx.box] ++ attrs)

  defp report(box, cmd, payload) do
    {:ok, ev} = Event.new("op.result", Map.put(payload, :op_id, cmd.op_id))
    :ok = Agents.handle_event(box.id, ev)
  end

  defp suspended(box, cmd), do: report(box, cmd, %{status: "ok", result: %{"suspended" => true}})

  defp dispatched(type) do
    receive do
      {:dispatch, %Command{type: ^type} = cmd} -> cmd
    after
      500 -> flunk("no #{type} was sent")
    end
  end

  test "suspends the running environments first, and leaves the rest alone", ctx do
    one = env(ctx)
    two = env(ctx)
    _stopped = env(ctx, desired_state: "stopped", observed_state: "stopped")

    assert {:ok, box} = Reboots.request(ctx.admin, ctx.box, :suspend)
    assert box.reboot_plan["boot_id"] == @boot

    ids = for _ <- 1..2, do: dispatched("env.suspend").payload.env_id
    assert Enum.sort(ids) == Enum.sort([one.id, two.id])
    refute_received {:dispatch, %Command{type: "box.restart"}}

    # They're still meant to be running: the suspend is the box's, not theirs.
    assert Repo.reload!(one).desired_state == "running"
  end

  test "reboots once every suspend has finished", ctx do
    env(ctx)
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    [first, second] = for _ <- 1..2, do: dispatched("env.suspend")

    suspended(ctx.box, first)
    refute_received {:dispatch, %Command{type: "box.restart"}}

    suspended(ctx.box, second)
    restart = dispatched("box.restart")
    assert restart.payload == %{boot_id: @boot}
    assert Boxes.get_box!(ctx.box.id).reboot_plan["op_id"] == restart.op_id
  end

  test "a failed suspend doesn't hold the reboot up", ctx do
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    cmd = dispatched("env.suspend")

    report(ctx.box, cmd, %{status: "error", error: "no room for the snapshot"})
    dispatched("box.restart")
  end

  test "a box with nothing running reboots straight away", ctx do
    env(ctx, desired_state: "stopped", observed_state: "stopped")
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    dispatched("box.restart")
  end

  test "while it waits, the box's inventory doesn't resume what was suspended", ctx do
    env = env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    [cmd] = [dispatched("env.suspend")]

    # Answered by the box, but the reboot itself not yet sent (another
    # environment still suspending, say): the box reports it suspended.
    Operations.get!(cmd.op_id)
    |> Ecto.Changeset.change(status: "running")
    |> Repo.update!()

    Environments.update_env!(Repo.reload!(env), %{observed_state: "suspended"})

    Environments.reconcile_inventory(ctx.box.id, [
      %{env_id: env.id, slug: env.slug, state: "suspended"}
    ])

    refute_received {:dispatch, %Command{type: "env.start"}}
    refute_received {:dispatch, %Command{type: "env.secrets.write"}}
  end

  test "back on a new boot, the suspended environments resume", ctx do
    env = env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    suspended(ctx.box, dispatched("env.suspend"))
    restart = dispatched("box.restart")
    assert Repo.reload!(env).observed_state == "suspended"

    :ok =
      Boxes.record_reboot(ctx.box.id, %{
        required: false,
        packages: [],
        can_restart: true,
        boot_id: @next_boot
      })

    assert Boxes.get_box!(ctx.box.id).reboot_plan == nil
    assert Operations.get!(restart.op_id).status == "succeeded"

    # Secrets first (a reboot empties the box's tmpfs), then the start
    # that resumes it.
    files = dispatched("env.secrets.write")
    assert files.payload.env_id == env.id
    report(ctx.box, files, %{status: "ok"})
    assert dispatched("env.start").payload.env_id == env.id
  end

  test "the same boot again (a reconnect before the reboot) changes nothing", ctx do
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    suspended(ctx.box, dispatched("env.suspend"))
    dispatched("box.restart")

    :ok =
      Boxes.record_reboot(ctx.box.id, %{
        required: false,
        packages: [],
        can_restart: true,
        boot_id: @boot
      })

    assert Boxes.get_box!(ctx.box.id).reboot_plan
    refute_received {:dispatch, %Command{type: "env.start"}}
  end

  test "cancelled before the reboot, nothing reboots and they resume", ctx do
    env = env(ctx)
    two = env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    [first, _second] = for _ <- 1..2, do: dispatched("env.suspend")
    suspended(ctx.box, first)

    assert {:ok, box} = Reboots.cancel(ctx.admin, ctx.box)
    assert box.reboot_plan == nil

    # The one that was suspended comes back.
    resumed = if first.payload.env_id == env.id, do: env, else: two
    files = dispatched("env.secrets.write")
    assert files.payload.env_id == resumed.id
    report(ctx.box, files, %{status: "ok"})
    assert dispatched("env.start").payload.env_id == resumed.id
    refute_received {:dispatch, %Command{type: "box.restart"}}
  end

  test "past its deadline, the box reboots with suspends still going", ctx do
    env(ctx)
    {:ok, box} = Reboots.request(ctx.admin, ctx.box, :suspend)
    dispatched("env.suspend")

    :ok = Reboots.deadline(box.id, box.reboot_plan["requested_at"])
    dispatched("box.restart")
  end

  test "a deadline for an earlier request does nothing", ctx do
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    dispatched("env.suspend")

    :ok = Reboots.deadline(ctx.box.id, "2026-01-01T00:00:00Z")
    refute_received {:dispatch, %Command{type: "box.restart"}}
  end

  test "a box that's offline when the suspends finish reboots when it's back", ctx do
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :suspend)
    cmd = dispatched("env.suspend")

    Registry.unregister(Foreman.Registry, {:agent, ctx.box.id})
    suspended(ctx.box, cmd)
    assert Boxes.get_box!(ctx.box.id).reboot_plan["op_id"] == nil

    {:ok, _} = Registry.register(Foreman.Registry, {:agent, ctx.box.id}, nil)
    :ok = Agents.agent_connected(Boxes.get_box!(ctx.box.id))
    dispatched("box.restart")
  end

  test "reports how many environments it's still waiting for", ctx do
    env(ctx)
    env(ctx)
    {:ok, box} = Reboots.request(ctx.admin, ctx.box, :suspend)
    assert Reboots.waiting_for(box) == 2

    suspended(ctx.box, dispatched("env.suspend"))
    assert Reboots.waiting_for(Boxes.get_box!(box.id)) == 1
  end

  # A VM resumes only under the agent release that suspended it.
  test "an agent update waits until what was suspended has resumed", ctx do
    release!("0.2.0")
    env = env(ctx)

    box =
      ctx.box
      |> Ecto.Changeset.change(desired_agent_version: "0.2.0", arch: "linux-arm64")
      |> Repo.update!()

    {:ok, _} = Reboots.request(ctx.admin, box, :suspend)
    suspended(ctx.box, dispatched("env.suspend"))
    dispatched("box.restart")

    Foreman.Agents.Releases.maybe_update(Boxes.get_box!(box.id))
    refute_received {:dispatch, %Command{type: "agent.update"}}

    :ok =
      Boxes.record_reboot(box.id, %{
        required: false,
        packages: [],
        can_restart: true,
        boot_id: @next_boot
      })

    # Back, but not resumed yet.
    files = dispatched("env.secrets.write")
    Foreman.Agents.Releases.maybe_update(Boxes.get_box!(box.id))
    refute_received {:dispatch, %Command{type: "agent.update"}}

    report(ctx.box, files, %{status: "ok"})
    report(ctx.box, dispatched("env.start"), %{status: "ok", result: %{"resumed" => true}})
    assert Repo.reload!(env).observed_state == "running"

    Foreman.Agents.Releases.maybe_update(Boxes.get_box!(box.id))
    dispatched("agent.update")
  end

  defp release!(version) do
    tmp = Path.join(System.tmp_dir!(), "fr-#{unique()}")
    File.mkdir_p!(tmp)
    {public, private} = ForemanProtocol.Auth.generate_keypair()
    Application.put_env(:foreman, :agent_release_public_key, Base.encode64(public))
    Application.put_env(:foreman, :agent_release_dir, Path.join(tmp, "releases"))

    on_exit(fn ->
      Application.delete_env(:foreman, :agent_release_public_key)
      Application.delete_env(:foreman, :agent_release_dir)
      File.rm_rf!(tmp)
    end)

    tarball = Path.join(tmp, "agent.tar.gz")
    File.write!(tarball, "release bytes")
    sha = :crypto.hash(:sha256, "release bytes") |> Base.encode16(case: :lower)
    sig = ForemanProtocol.Auth.sign_release(version, "linux-arm64", sha, private)
    {:ok, _} = Foreman.Agents.Releases.register(version, "linux-arm64", tarball, sig)
  end

  test "is an admin's to do", ctx do
    assert {:error, :unauthorized} =
             Reboots.request(Scope.for_user(ctx.owner), ctx.box, :suspend)
  end

  test "isn't offered for a box whose agent can't reboot it", ctx do
    box = ctx.box |> Ecto.Changeset.change(can_restart: false) |> Repo.update!()
    assert {:error, :cannot_restart} = Reboots.request(ctx.admin, box, :suspend)
  end

  test "an offline box can't start one", ctx do
    Registry.unregister(Foreman.Registry, {:agent, ctx.box.id})
    assert {:error, :offline} = Reboots.request(ctx.admin, ctx.box, :suspend)
  end

  test "one at a time", ctx do
    env(ctx)
    {:ok, box} = Reboots.request(ctx.admin, ctx.box, :suspend)
    assert {:error, :already} = Reboots.request(ctx.admin, box, :suspend)
  end

  test ":now reboots without suspending anything", ctx do
    env(ctx)
    {:ok, _} = Reboots.request(ctx.admin, ctx.box, :now)
    dispatched("box.restart")
    refute_received {:dispatch, %Command{type: "env.suspend"}}
  end
end
