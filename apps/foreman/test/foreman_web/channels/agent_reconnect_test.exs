defmodule ForemanWeb.AgentReconnectTest do
  @moduledoc """
  What happens when an agent joins again: after a reboot, after a blip,
  and while an agent update is under way. Driven through the real channel.
  """
  use ForemanWeb.ChannelCase

  import Ecto.Query

  alias Foreman.{Agents, Boxes, Environments, Operations, Repo, Scope}
  alias ForemanProtocol.{Auth, Event}
  alias ForemanWeb.AgentSocket

  # The channel does the work an event sets off (recording a result, sending
  # the next operation) before it replies or pushes, and on a loaded runner
  # that can take longer than the default 100ms. These tests are about what
  # comes back, not how fast; refute_push windows are unchanged.
  @timeout 5_000

  setup do
    user = user_fixture()
    repo = repo_fixture(name: "storefront")
    box = box_fixture(owner_user_id: user.id)
    env = environment_fixture(user: user, repo: repo, box: box)
    %{user: user, repo: repo, box: box, env: env, scope: Scope.for_user(user)}
  end

  defp join_box(box, overrides \\ %{}) do
    {:ok, socket} = connect(AgentSocket, %{}, connect_info: signed_connect_info(box))
    {:ok, _, socket} = subscribe_and_join(socket, "agent:#{box.id}", join_payload(overrides))
    socket
  end

  defp drop(socket) do
    Process.unlink(socket.channel_pid)
    ref = Process.monitor(socket.channel_pid)
    close(socket)
    assert_receive {:DOWN, ^ref, _, _, _}, @timeout
  end

  defp send_event(socket, type, payload) do
    {:ok, event} = Event.new(type, payload)
    ref = push(socket, "event", Event.to_wire(event))
    assert_reply ref, :ok, %{}, @timeout
  end

  defp inventory(env, state),
    do: %{environments: [%{env_id: env.id, slug: env.slug, state: state, containers: []}]}

  defp fresh_inventory(socket, env, state) do
    snapshot = inventory(env, state)
    send_event(socket, "box.inventory", snapshot)
    {"box.inventory", probe} = next_command()
    send_event(socket, "op.result", %{op_id: probe, status: "ok", result: snapshot})
  end

  defp next_command do
    assert_push "command", %{"type" => type, "op_id" => op_id}, @timeout
    {type, op_id}
  end

  describe "after a reboot" do
    test "an environment with a queued token refresh is still started", ctx do
      :ok = Environments.push_secrets(older_than: DateTime.utc_now())

      socket = join_box(ctx.box)
      {"env.secrets.write", write_id} = next_command()
      fresh_inventory(socket, ctx.env, "stopped")
      send_event(socket, "op.result", %{op_id: write_id, status: "ok"})

      {"env.start", _} = next_command()
    end

    test "an environment with some other operation in flight still gets its secrets and a start",
         ctx do
      {:ok, _} = Registry.register(Foreman.Registry, {:agent, ctx.box.id}, nil)
      {:ok, _} = Environments.logs(ctx.scope, ctx.env)
      assert_receive {:dispatch, %{type: "env.logs"}}
      Registry.unregister(Foreman.Registry, {:agent, ctx.box.id})

      socket = join_box(ctx.box)
      {"env.logs", logs_id} = next_command()
      fresh_inventory(socket, ctx.env, "stopped")
      assert Repo.reload!(ctx.env).observed_state == "stopped"
      send_event(socket, "op.result", %{op_id: logs_id, status: "error", error: "no container"})

      {"env.secrets.write", write_id} = next_command()
      send_event(socket, "op.result", %{op_id: write_id, status: "ok"})
      {"env.start", _} = next_command()
    end

    test "a start that was in flight gets its secrets rewritten before it's resent", ctx do
      {:ok, _} = Registry.register(Foreman.Registry, {:agent, ctx.box.id}, nil)
      env = Repo.update!(Ecto.Changeset.change(ctx.env, observed_state: "stopped"))

      {:ok, _} = Environments.start(ctx.scope, env)
      assert_receive {:dispatch, %{type: "env.secrets.write"} = write}
      {:ok, ev} = Event.new("op.result", %{op_id: write.op_id, status: "ok"})
      :ok = Agents.handle_event(ctx.box.id, ev)
      assert_receive {:dispatch, %{type: "env.start"} = start}
      Registry.unregister(Foreman.Registry, {:agent, ctx.box.id})

      _socket = join_box(ctx.box)
      {"env.secrets.write", _} = next_command()
      {"env.start", start_id} = next_command()
      assert start_id == start.op_id
    end
  end

  describe "operations across an outage" do
    # Sent while the agent is connected (a registry entry stands in for its
    # channel), then the box goes away before anything comes back.
    defp sent_then_offline(ctx) do
      {:ok, _} = Registry.register(Foreman.Registry, {:agent, ctx.box.id}, nil)
      {:ok, _} = Environments.logs(ctx.scope, ctx.env)
      assert_receive {:dispatch, %{type: "env.logs", op_id: op_id}}
      Operations.get!(op_id)
    end

    defp offline(box), do: Registry.unregister(Foreman.Registry, {:agent, box.id})

    test "a resent operation gets Housekeeping's full three hours", ctx do
      op = sent_then_offline(ctx)
      offline(ctx.box)

      Repo.update!(
        Ecto.Changeset.change(op, dispatched_at: DateTime.add(DateTime.utc_now(), -15 * 3600))
      )

      _socket = join_box(ctx.box)
      {"env.logs", op_id} = next_command()
      assert op_id == op.id

      :ok = Foreman.Jobs.Housekeeping.perform(%Oban.Job{})
      assert Operations.get!(op.id).status == "dispatched"
      refute_push "command", %{"type" => "op.cancel"}
    end

    # A blip, not a restart: the agent says it's still on it, so it's been
    # running all along and a reconnect doesn't buy it more time.
    test "an operation the agent kept running keeps its clock", ctx do
      op = sent_then_offline(ctx)
      offline(ctx.box)

      Repo.update!(
        Ecto.Changeset.change(op, dispatched_at: DateTime.add(DateTime.utc_now(), -4 * 3600))
      )

      _socket = join_box(ctx.box, %{"in_flight" => [op.id]})
      {"env.logs", _} = next_command()

      :ok = Foreman.Jobs.Housekeeping.perform(%Oban.Job{})
      assert Operations.get!(op.id).status == "failed"
    end

    test "a cancel lost in the outage is sent again instead of the operation", ctx do
      op = sent_then_offline(ctx)
      :ok = Agents.cancel_operation(op, ctx.user.id)
      assert_receive {:dispatch, %{type: "op.cancel"}}
      offline(ctx.box)

      _socket = join_box(ctx.box)

      assert_push "command",
                  %{"type" => "op.cancel", "payload" => %{"target_op_id" => target}},
                  @timeout

      assert target == op.id
      refute_push "command", %{"type" => "env.logs"}
    end
  end

  describe "box commands across a reconnect" do
    test "a result that arrives after the agent joins again isn't marked failed", ctx do
      admin = Scope.for_user(user_fixture(role: "admin"))
      socket = join_box(ctx.box)
      {:ok, gc} = Agents.run_box_command(admin, Boxes.get_box!(ctx.box.id), "box.gc")
      {"box.gc", _} = next_command()
      drop(socket)

      socket = join_box(ctx.box)
      send_event(socket, "op.result", %{op_id: gc.id, status: "ok", result: %{}})
      assert Operations.get!(gc.id).status == "succeeded"
    end

    defp sent_box_command(type, ago_seconds) do
      admin = Scope.for_user(user_fixture(role: "admin"))
      box = Boxes.get_box!(Repo.one!(from b in Foreman.Boxes.Box, limit: 1, select: b.id))
      {:ok, op} = Agents.run_box_command(admin, box, type)
      # Offline when sent, so it failed already; make one that was sent.
      Repo.update!(
        Ecto.Changeset.change(op,
          status: "dispatched",
          finished_at: nil,
          dispatched_at: DateTime.add(DateTime.utc_now(), -ago_seconds)
        )
      )
    end

    test "Housekeeping fails box commands that never come back" do
      inventory = sent_box_command("box.inventory", 15 * 60)

      :ok = Foreman.Jobs.Housekeeping.perform(%Oban.Job{})
      assert Operations.get!(inventory.id).status == "failed"
    end

    test "a gc gets longer than other box commands before it's given up on" do
      gc = sent_box_command("box.gc", 60 * 60)
      :ok = Foreman.Jobs.Housekeeping.perform(%Oban.Job{})
      assert Operations.get!(gc.id).status == "dispatched"

      Repo.update!(
        Ecto.Changeset.change(gc, dispatched_at: DateTime.add(DateTime.utc_now(), -3 * 3600))
      )

      :ok = Foreman.Jobs.Housekeeping.perform(%Oban.Job{})
      assert Operations.get!(gc.id).status == "failed"
    end

    test "a result for an operation the control plane doesn't know is acknowledged", ctx do
      socket = join_box(ctx.box)
      send_event(socket, "op.result", %{op_id: Ecto.UUID.generate(), status: "ok"})
    end
  end

  describe "a prebuild across a reconnect" do
    # Sent while the agent is connected (a registry entry stands in for its
    # channel), then the box goes away before anything comes back.
    setup ctx do
      admin = Scope.for_user(user_fixture(role: "admin"))
      box = Repo.update!(Ecto.Changeset.change(ctx.box, vm: %{"ready" => true}))
      {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
      {:ok, prebuild} = Foreman.Prebuilds.build(admin, ctx.repo, box)
      assert_receive {:dispatch, %{type: "box.prebuild", op_id: op_id}}
      Registry.unregister(Foreman.Registry, {:agent, box.id})
      %{prebuild: prebuild, build_id: op_id}
    end

    test "one the agent lost fails at once, rather than hours later", ctx do
      _socket = join_box(ctx.box)

      assert %{status: "failed", error: "the box's agent restarted during the build"} =
               Repo.reload!(ctx.prebuild)

      assert Operations.get!(ctx.build_id).status == "failed"
    end

    test "one the agent still has keeps building", ctx do
      _socket = join_box(ctx.box, %{"in_flight" => [ctx.build_id]})
      assert %{status: "building"} = Repo.reload!(ctx.prebuild)
      assert Operations.get!(ctx.build_id).status == "dispatched"
    end

    # A blip, not a restart: the build finished while the box was away, and
    # its result follows the join from the agent's outbox.
    test "one that finished while the box was away still counts when its result arrives", ctx do
      socket = join_box(ctx.box)

      send_event(socket, "op.result", %{
        op_id: ctx.build_id,
        status: "ok",
        result: %{"size_mb" => 512}
      })

      assert %{status: "ready", size_mb: 512, error: nil} = Repo.reload!(ctx.prebuild)
      assert Operations.get!(ctx.build_id).status == "succeeded"
    end
  end

  describe "agent updates" do
    setup %{box: box} do
      # Short: the release's path is stored in a 255-character column.
      tmp = Path.join(System.tmp_dir!(), "fr-#{unique()}")
      File.mkdir_p!(tmp)
      {public, private} = Auth.generate_keypair()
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
      sig = Auth.sign_release("0.2.0", "linux-arm64", sha, private)
      {:ok, _} = Foreman.Agents.Releases.register("0.2.0", "linux-arm64", tarball, sig)

      Repo.update!(Ecto.Changeset.change(Repo.reload!(box), desired_agent_version: "0.2.0"))
      :ok
    end

    defp updates(box) do
      Repo.all(
        from o in Foreman.Operations.Operation,
          where: o.box_id == ^box.id and o.action == "agent.update",
          order_by: o.inserted_at
      )
    end

    test "checks that run at the same time start one update", ctx do
      box =
        Repo.update!(
          Ecto.Changeset.change(Repo.reload!(ctx.box),
            arch: "linux-arm64",
            agent_version: "0.1.0"
          )
        )

      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Foreman.Agents.Releases.maybe_update(box) end) end)
      |> Task.await_many()

      assert [_] = updates(box)
    end

    test "a blip during an update doesn't start a second one", ctx do
      socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      drop(socket)

      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}
      assert [%{status: "dispatched"}] = updates(ctx.box)
    end

    test "the update succeeds when the agent comes back on the new version", ctx do
      socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      drop(socket)

      _socket = join_box(ctx.box, %{"agent_version" => "0.2.0"})
      assert [%{status: "succeeded"}] = updates(ctx.box)
    end

    # What the agent reports once the new release is in place: it restarts
    # into it when it's idle.
    defp report_restart(socket, update_id) do
      send_event(socket, "op.result", %{
        op_id: update_id,
        status: "ok",
        result: %{"version" => "0.2.0", "restart" => true}
      })
    end

    # As if the update was sent, and reported, long enough ago that the
    # agent should have come back on the new version by now.
    defp age(update) do
      long_ago = DateTime.add(DateTime.utc_now(), -3 * 3600)

      args =
        if update.args["restart_reported_at"],
          do: %{"restart_reported_at" => DateTime.to_iso8601(long_ago)},
          else: %{}

      Repo.update!(
        Ecto.Changeset.change(update,
          dispatched_at: long_ago,
          args: Map.merge(update.args, args)
        )
      )
    end

    test "a reported restart isn't the end of the update", ctx do
      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()
      report_restart(socket, update_id)
      assert [%{status: "running"}] = updates(ctx.box)
      drop(socket)

      # Back on the new version: done, nothing sent again.
      _socket = join_box(ctx.box, %{"agent_version" => "0.2.0"})
      refute_push "command", %{"type" => "agent.update"}
      assert [%{status: "succeeded"}] = updates(ctx.box)
    end

    test "the agent waiting to restart isn't taken for a failure", ctx do
      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()
      report_restart(socket, update_id)
      drop(socket)

      # Still on the old version a few minutes on, after a blip: the agent
      # may be waiting for its operations to finish before it restarts.
      [update] = updates(ctx.box)

      Repo.update!(
        Ecto.Changeset.change(update, dispatched_at: DateTime.add(DateTime.utc_now(), -900))
      )

      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}
      assert [%{status: "running"}] = updates(ctx.box)
    end

    test "a version that didn't come up twice isn't sent again", ctx do
      # The agent reported the new release in place, but came back on the
      # old one: the new one crashed and systemd rolled it back.
      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()
      report_restart(socket, update_id)
      drop(socket)
      [update] = updates(ctx.box)
      age(update)

      # Once could be bad luck (the network down at boot): it's tried again.
      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()
      assert [%{status: "failed"}, %{status: "dispatched"}] = updates(ctx.box)
      assert Repo.reload!(ctx.box).failed_agent_version == nil
      report_restart(socket, update_id)
      drop(socket)
      age(List.last(updates(ctx.box)))

      # Twice isn't.
      socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}
      assert [%{status: "failed"}, %{status: "failed"}] = updates(ctx.box)
      assert Repo.reload!(ctx.box).failed_agent_version == "0.2.0"
      drop(socket)

      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}

      # Changing the box's version (here, unpinning it so it follows the
      # newest agent, which is the same one) tries again.
      admin = Scope.for_user(user_fixture(role: "admin"))
      box = Boxes.get_box!(ctx.box.id)
      {:ok, _} = Boxes.update_box(admin, box, %{"desired_agent_version" => ""})
      {"agent.update", _} = next_command()
    end

    test "an update the agent couldn't install is tried again once", ctx do
      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()

      send_event(socket, "op.result", %{
        op_id: update_id,
        status: "error",
        error: "download failed"
      })

      assert Repo.reload!(ctx.box).failed_agent_version == nil
      drop(socket)

      socket = join_box(ctx.box)
      {"agent.update", update_id} = next_command()

      send_event(socket, "op.result", %{
        op_id: update_id,
        status: "error",
        error: "download failed"
      })

      assert Repo.reload!(ctx.box).failed_agent_version == "0.2.0"
      drop(socket)

      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}
    end

    test "waits for the box's environments to finish what they're doing", ctx do
      {:ok, _} = Environments.stop(ctx.scope, ctx.env)
      socket = join_box(ctx.box)
      {"env.stop", stop_id} = next_command()
      refute_push "command", %{"type" => "agent.update"}

      send_event(socket, "op.result", %{op_id: stop_id, status: "ok"})
      :ok = Foreman.Jobs.Dispatch.perform(%Oban.Job{})
      {"agent.update", _} = next_command()
    end

    test "waits for a prebuild the box is building", ctx do
      build =
        Operations.create!(%{
          id: Ecto.UUID.generate(),
          box_id: ctx.box.id,
          action: "box.prebuild",
          command: "box.prebuild",
          args: %{"prebuild_id" => Ecto.UUID.generate()},
          status: "running",
          dispatched_at: DateTime.utc_now()
        })

      socket = join_box(ctx.box, %{"in_flight" => [build.id]})
      refute_push "command", %{"type" => "agent.update"}

      send_event(socket, "op.result", %{op_id: build.id, status: "error", error: "failed"})
      :ok = Foreman.Jobs.Dispatch.perform(%Oban.Job{})
      {"agent.update", _} = next_command()
    end
  end

  describe "following the agent the control plane carries" do
    setup do
      tmp = Path.join(System.tmp_dir!(), "fr-#{unique()}")
      bundle = Path.join(tmp, "bundle")
      File.mkdir_p!(bundle)
      {public, private} = Auth.generate_keypair()
      Application.put_env(:foreman, :agent_release_public_key, Base.encode64(public))
      Application.put_env(:foreman, :agent_release_dir, Path.join(tmp, "releases"))
      Application.put_env(:foreman, :bundled_agent_dir, bundle)

      on_exit(fn ->
        Application.delete_env(:foreman, :agent_release_public_key)
        Application.delete_env(:foreman, :agent_release_dir)
        Application.delete_env(:foreman, :bundled_agent_dir)
        File.rm_rf!(tmp)
      end)

      tarball = Path.join(bundle, "foreman_agent-0.2.0-linux-arm64.tar.gz")
      File.write!(tarball, "release bytes")
      sha = :crypto.hash(:sha256, "release bytes") |> Base.encode16(case: :lower)
      File.write!(tarball <> ".sig", Auth.sign_release("0.2.0", "linux-arm64", sha, private))
      Foreman.Agents.Releases.register_bundled(bundle)
      %{bundle: bundle, sha: sha, private: private}
    end

    test "a box that isn't pinned to a version updates to it", ctx do
      _socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      assert [%{args: %{"version" => "0.2.0"}}] = updates(ctx.box)
    end

    test "a pinned box stays on its version", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.box, desired_agent_version: "0.1.0"))
      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}
    end

    test "on a control plane that carries no agents, boxes follow the newest registered", ctx do
      Application.put_env(:foreman, :bundled_agent_dir, Path.join(ctx.bundle, "missing"))
      _socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      assert [%{args: %{"version" => "0.2.0"}}] = updates(ctx.box)
    end

    test "boxes follow what the image carries over a newer one registered by hand", ctx do
      register!(ctx, "0.3.0")
      _socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      assert [%{args: %{"version" => "0.2.0"}}] = updates(ctx.box)
    end

    test "boxes that are already connected get it from the minutely check", ctx do
      Repo.delete_all(Foreman.Agents.Release)
      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}

      Foreman.Agents.Releases.register_bundled(ctx.bundle)
      :ok = Foreman.Jobs.Dispatch.perform(%Oban.Job{})
      {"agent.update", _} = next_command()
    end

    test "getting onto a version clears an older one that failed", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.box, failed_agent_version: "0.1.5"))
      socket = join_box(ctx.box)
      {"agent.update", _} = next_command()
      drop(socket)

      _socket = join_box(ctx.box, %{"agent_version" => "0.2.0"})
      assert [%{status: "succeeded"}] = updates(ctx.box)
      assert Repo.reload!(ctx.box).failed_agent_version == nil
    end

    test "a version that failed is sent again when an admin retries it", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.box, failed_agent_version: "0.2.0"))
      _socket = join_box(ctx.box)
      refute_push "command", %{"type" => "agent.update"}

      admin = Scope.for_user(user_fixture(role: "admin"))
      box = Boxes.get_box!(ctx.box.id)
      assert {:error, :unauthorized} = Boxes.retry_agent_update(ctx.scope, box)
      assert {:ok, box} = Boxes.retry_agent_update(admin, box)
      assert box.failed_agent_version == nil
      {"agent.update", _} = next_command()
    end

    test "a retried version gets two more tries, like a new one", ctx do
      fail_update = fn ->
        socket = join_box(ctx.box)
        {"agent.update", id} = next_command()
        send_event(socket, "op.result", %{op_id: id, status: "error", error: "download failed"})
        drop(socket)
      end

      fail_update.()
      fail_update.()
      assert Repo.reload!(ctx.box).failed_agent_version == "0.2.0"

      admin = Scope.for_user(user_fixture(role: "admin"))
      {:ok, _} = Boxes.retry_agent_update(admin, Boxes.get_box!(ctx.box.id))

      # Once could still be bad luck.
      fail_update.()
      assert Repo.reload!(ctx.box).failed_agent_version == nil
      fail_update.()
      assert Repo.reload!(ctx.box).failed_agent_version == "0.2.0"
    end

    test "a box can only be pinned to a version registered for its architecture", ctx do
      admin = Scope.for_user(user_fixture(role: "admin"))
      _socket = join_box(ctx.box)
      box = Boxes.get_box!(ctx.box.id)

      assert {:error, changeset} =
               Boxes.update_box(admin, box, %{"desired_agent_version" => "0.9.0"})

      assert %{desired_agent_version: ["no release 0.9.0 for linux-arm64"]} =
               Foreman.DataCase.errors_on(changeset)

      assert {:ok, _} = Boxes.update_box(admin, box, %{"desired_agent_version" => "0.2.0"})
    end
  end

  defp register!(ctx, version) do
    tarball = Path.join(Path.dirname(ctx.bundle), "agent-#{version}.tar.gz")
    File.write!(tarball, "release bytes")
    sig = Auth.sign_release(version, "linux-arm64", ctx.sha, ctx.private)
    {:ok, release} = Foreman.Agents.Releases.register(version, "linux-arm64", tarball, sig)
    release
  end
end
