defmodule Foreman.PrebuildsRebuildTest do
  @moduledoc """
  Prebuilds are built again without anyone asking: when a change on the
  default branch since the prebuild's commit touches what its build
  depends on, and every night.
  """
  use Foreman.DataCase

  import Mox

  alias Foreman.{Agents, Prebuilds}
  alias Foreman.GitHub.ClientMock
  alias Foreman.Operations.Operation
  alias Foreman.Prebuilds.Prebuild
  alias ForemanProtocol.{Command, Event}

  setup :verify_on_exit!

  @commit "1111111111111111111111111111111111111111"
  # The nightly rebuilds start at 08:00 UTC by default.
  @afternoon ~U[2026-12-03 15:00:00.000000Z]
  @night ~U[2026-12-03 08:30:00.000000Z]

  setup do
    Application.put_env(:foreman, :github_app, %{
      app_id: "1",
      client_id: "Iv1.x",
      client_secret: "s",
      private_key: "k"
    })

    on_exit(fn -> Application.delete_env(:foreman, :github_app) end)
    stub(ClientMock, :installation_token, fn _app, _id -> {:ok, "ghs_install"} end)
    stub(ClientMock, :repo_read_token, fn _app, _id, _repos -> {:ok, "ghs_read"} end)

    box = box_fixture(vm: %{"ready" => true})
    online(box)
    %{box: box, repo: pushed(repo_fixture(), ~U[2026-12-03 14:00:00Z])}
  end

  defp online(box), do: {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)

  # When GitHub last said the repo was pushed to, as the repo sync saves it.
  defp pushed(repo, at) do
    repo
    |> Ecto.Changeset.change(devcontainer_pushed_at: at && DateTime.to_iso8601(at))
    |> Repo.update!()
  end

  # A ready prebuild of the repo's default branch, built from `@commit`
  # yesterday morning.
  defp ready(repo, box, attrs \\ %{}) do
    %Prebuild{
      repo_id: repo.id,
      box_id: box.id,
      branch: repo.default_branch,
      config_path: repo.devcontainer_path,
      repos: [repo.name],
      status: "ready",
      commit_sha: @commit,
      built_at: ~U[2026-12-02 10:20:00.000000Z],
      inserted_at: ~U[2026-12-02 10:00:00.000000Z]
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  defp changed(files, extra \\ %{}) do
    Map.merge(%{status: "ahead", ahead_by: 2, behind_by: 0, files: files}, extra)
  end

  defp expect_compare(repo, answer) do
    full_name = repo.full_name

    expect(ClientMock, :compare, fn "ghs_install", ^full_name, @commit, "main" -> answer end)
  end

  defp builds do
    receive do
      {:dispatch, %Command{type: "box.prebuild"} = cmd} -> [cmd | builds()]
    after
      0 -> []
    end
  end

  defp building(repo),
    do: Repo.all(from p in Prebuild, where: p.repo_id == ^repo.id and p.status == "building")

  describe "a change on the default branch" do
    test "to the devcontainer builds the prebuild again, and the old one stays in use", ctx do
      old = ready(ctx.repo, ctx.box)
      expect_compare(ctx.repo, {:ok, changed(["lib/app.ex", ".devcontainer/Dockerfile"])})

      Prebuilds.rebuild_due(@afternoon)

      assert [%Command{payload: %{branch: "main"}}] = builds()
      assert [_new] = building(ctx.repo)
      assert Prebuilds.ready_id(ctx.repo, ctx.box.id, "main") == old.id
    end

    test "to a lock file anywhere in the repo builds it again", ctx do
      ready(ctx.repo, ctx.box)
      expect_compare(ctx.repo, {:ok, changed(["apps/web/assets/package-lock.json"])})
      Prebuilds.rebuild_due(@afternoon)
      assert [_] = builds()
    end

    test "to source files only doesn't", ctx do
      ready(ctx.repo, ctx.box)
      expect_compare(ctx.repo, {:ok, changed(["lib/app.ex", "README.md", "mix.exs"])})
      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []
      assert building(ctx.repo) == []
    end

    test "that GitHub can't fully describe builds it again", ctx do
      ready(ctx.repo, ctx.box)

      many = for n <- 1..300, do: "lib/file#{n}.ex"

      for answer <- [
            {:error, :timeout},
            {:error, :not_found},
            {:ok, changed(nil)},
            {:ok, changed(many)},
            # The branch was rewritten: the prebuild's commit isn't in it.
            {:ok, changed(["lib/app.ex"], %{status: "diverged", behind_by: 3})}
          ] do
        expect_compare(ctx.repo, answer)
        Prebuilds.rebuild_due(@afternoon)
        assert [_] = builds(), "for #{inspect(answer, limit: 3)}"
        Repo.delete_all(from p in Prebuild, where: p.status == "building")
      end
    end

    test "isn't looked for when the repo hasn't been pushed since the prebuild", ctx do
      # No compare is expected: Mox fails the test if there's one.
      ready(ctx.repo, ctx.box, %{inserted_at: ~U[2026-12-03 14:30:00.000000Z]})
      Prebuilds.rebuild_due(@afternoon)

      pushed(ctx.repo, nil)
      ready(repo_fixture(), ctx.box)
      Prebuilds.rebuild_due(@afternoon)

      assert builds() == []
    end

    test "builds one without a commit again, once the repo has been pushed since", ctx do
      ready(ctx.repo, ctx.box, %{commit_sha: nil})
      Prebuilds.rebuild_due(@afternoon)
      assert [_] = builds()
    end

    test "without GitHub, waits for the nightly build", ctx do
      Application.delete_env(:foreman, :github_app)
      ready(ctx.repo, ctx.box)

      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []

      Prebuilds.rebuild_due(@night)
      assert [_] = builds()
    end
  end

  describe "every night" do
    test "a prebuild from before tonight's hour is built again", ctx do
      ready(ctx.repo, ctx.box)
      pushed(ctx.repo, nil)

      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []

      Prebuilds.rebuild_due(@night)
      assert [_] = builds()
    end

    test "one built since tonight's hour isn't", ctx do
      pushed(ctx.repo, nil)

      ready(ctx.repo, ctx.box, %{
        inserted_at: ~U[2026-12-03 08:10:00.000000Z],
        built_at: ~U[2026-12-03 08:20:00.000000Z]
      })

      Prebuilds.rebuild_due(@night)
      assert builds() == []
    end

    test "after a failed build, waits for the next night", ctx do
      ready(ctx.repo, ctx.box)

      Repo.insert!(%Prebuild{
        repo_id: ctx.repo.id,
        box_id: ctx.box.id,
        branch: "main",
        config_path: ctx.repo.devcontainer_path,
        status: "failed",
        error: "devcontainer up failed",
        inserted_at: ~U[2026-12-03 08:40:00.000000Z]
      })

      # Pushed since, but not compared: the build that failed was newer.
      Prebuilds.rebuild_due(@afternoon)
      Prebuilds.rebuild_due(~U[2026-12-03 09:00:00.000000Z])
      assert builds() == []

      Prebuilds.rebuild_due(~U[2026-12-04 08:15:00.000000Z])
      assert [_] = builds()
    end
  end

  describe "which" do
    test "only repos with a ready prebuild in use on the box", ctx do
      pushed(ctx.repo, nil)
      # Another repo with none here, and one whose prebuild is of a branch
      # it no longer uses.
      _none = repo_fixture()
      moved = repo_fixture()
      ready(moved, ctx.box, %{branch: "old-main"})

      Prebuilds.rebuild_due(@night)
      assert builds() == []
    end

    test "one automatic build at a time on a box", ctx do
      pushed(ctx.repo, nil)
      other = repo_fixture()
      ready(ctx.repo, ctx.box)
      ready(other, ctx.box)
      box2 = box_fixture(vm: %{"ready" => true})
      online(box2)
      ready(ctx.repo, box2)

      Prebuilds.rebuild_due(@night)
      assert [_, _] = builds()

      assert Repo.aggregate(
               from(p in Prebuild, where: p.box_id == ^ctx.box.id and p.status == "building"),
               :count
             ) == 1

      Prebuilds.rebuild_due(~U[2026-12-03 08:45:00.000000Z])
      assert builds() == []
    end

    test "not on a box that's offline, cordoned, or low on disk or hasn't said", ctx do
      pushed(ctx.repo, nil)

      boxes = [
        box_fixture(vm: %{"ready" => true}),
        box_fixture(vm: %{"ready" => true}, placement_state: "cordoned"),
        box_fixture(
          vm: %{"ready" => true},
          capacity: %{"disk_mb" => 200_000, "disk_free_mb" => 40_000}
        ),
        box_fixture(vm: %{"ready" => true}, capacity: nil)
      ]

      for box <- tl(boxes), do: online(box)
      for box <- boxes, do: ready(ctx.repo, box)
      Repo.delete_all(from p in Prebuild, where: p.box_id == ^ctx.box.id)

      Prebuilds.rebuild_due(@night)
      assert builds() == []
    end

    test "they belong to no one", ctx do
      ready(ctx.repo, ctx.box)
      pushed(ctx.repo, nil)
      Prebuilds.rebuild_due(@night)
      assert [cmd] = builds()

      assert %Operation{
               user_id: nil,
               action: "box.prebuild",
               trigger: "automatic",
               args: %{"reason" => "nightly"}
             } = Repo.get!(Operation, cmd.op_id)
    end
  end

  describe "edge cases" do
    test "a nightly hour late in the evening carries on past midnight", ctx do
      Application.put_env(:foreman, :prebuild_rebuild_hour, 23)
      on_exit(fn -> Application.put_env(:foreman, :prebuild_rebuild_hour, 8) end)
      ready(ctx.repo, ctx.box)
      pushed(ctx.repo, nil)

      Prebuilds.rebuild_due(~U[2026-12-04 00:30:00.000000Z])
      assert [_] = builds()
    end

    test "builds of another branch or config don't hold back the one in use", ctx do
      ready(ctx.repo, ctx.box)

      Repo.insert!(%Prebuild{
        repo_id: ctx.repo.id,
        box_id: ctx.box.id,
        branch: "release",
        config_path: ctx.repo.devcontainer_path,
        status: "failed",
        inserted_at: ~U[2026-12-03 12:00:00.000000Z]
      })

      expect_compare(ctx.repo, {:ok, changed([".devcontainer/Dockerfile"])})
      Prebuilds.rebuild_due(@afternoon)
      assert [_] = builds()
    end

    test "a repo whose build can't be made doesn't hold up the others on the box", ctx do
      pushed(ctx.repo, nil)

      broken =
        repo_fixture() |> Ecto.Changeset.change(default_branch: "not a branch") |> Repo.update!()

      ready(broken, ctx.box, %{built_at: ~U[2026-12-01 10:00:00.000000Z]})
      ready(ctx.repo, ctx.box)

      Prebuilds.rebuild_due(@night)
      assert [%Command{payload: %{repo: repo}}] = builds()
      assert repo == ctx.repo.full_name
    end

    test "a prebuild replaced or removed since it was found due isn't built again", ctx do
      old = ready(ctx.repo, ctx.box)
      Repo.delete!(old)

      assert {:skip, _} =
               Prebuilds.build_for_system(ctx.repo, ctx.box, :nightly, seen: {old.id, old.id})

      newer = ready(ctx.repo, ctx.box)

      assert {:skip, _} =
               Prebuilds.build_for_system(ctx.repo, ctx.box, :nightly, seen: {newer.id, old.id})

      assert builds() == []
    end

    test "an admin can't start a build on a box while an automatic one runs there", ctx do
      ready(ctx.repo, ctx.box)
      pushed(ctx.repo, nil)
      Prebuilds.rebuild_due(@night)
      assert [_] = builds()

      admin = user_fixture(role: "admin")

      assert {:error, "An automatic prebuild is building on this box. Try again once it's done."} =
               Prebuilds.build(Foreman.Scope.for_user(admin), repo_fixture(), ctx.box)
    end

    test "when GitHub can't say what changed, it's built again at most every 6 hours", ctx do
      recent = %{inserted_at: ~U[2026-12-03 12:00:00.000000Z]}
      ready(ctx.repo, ctx.box, Map.put(recent, :commit_sha, nil))
      other = pushed(repo_fixture(), ~U[2026-12-03 14:00:00Z])
      ready(other, box_fixture(vm: %{"ready" => true}) |> tap(&online/1), recent)
      expect_compare(other, {:error, :timeout})

      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []
    end

    test "renames count once toward GitHub's limit on files", ctx do
      ready(ctx.repo, ctx.box)
      renames = for n <- 1..150, path <- ["lib/new#{n}.ex", "lib/old#{n}.ex"], do: path
      expect_compare(ctx.repo, {:ok, changed(renames, %{file_count: 150})})
      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []
    end

    test "commits that change no files don't build it again", ctx do
      ready(ctx.repo, ctx.box)
      expect_compare(ctx.repo, {:ok, changed([], %{file_count: 0})})
      Prebuilds.rebuild_due(@afternoon)
      assert builds() == []
    end

    test "a list GitHub cut short that already shows a build input builds it now", ctx do
      # Built two hours ago: the fallback for an unknown change would wait.
      ready(ctx.repo, ctx.box, %{inserted_at: ~U[2026-12-03 13:00:00.000000Z]})
      many = ["mix.lock" | for(n <- 1..299, do: "lib/file#{n}.ex")]
      expect_compare(ctx.repo, {:ok, changed(many, %{file_count: 300})})
      Prebuilds.rebuild_due(@afternoon)
      assert [_] = builds()
    end
  end

  test "the new one replaces the old once it's ready, with the commit it was built from", ctx do
    old = ready(ctx.repo, ctx.box)
    pushed(ctx.repo, nil)
    Prebuilds.rebuild_due(@night)
    assert [cmd] = builds()
    [new] = building(ctx.repo)
    head = String.duplicate("2", 40)

    {:ok, ev} =
      Event.new("op.result", %{
        op_id: cmd.op_id,
        status: "ok",
        result: %{"prebuild_id" => new.id, "size_mb" => 10, "commit" => head}
      })

    :ok = Agents.handle_event(ctx.box.id, ev)

    assert %Prebuild{status: "ready", commit_sha: ^head} = Repo.reload!(new)
    refute Repo.get(Prebuild, old.id)
    assert Prebuilds.ready_id(ctx.repo, ctx.box.id, "main") == new.id
  end

  test "the job runs them, a few minutes after each repo sync" do
    crontab =
      Enum.find_value(Application.fetch_env!(:foreman, Oban)[:plugins], fn
        {Oban.Plugins.Cron, opts} -> opts[:crontab]
        _ -> nil
      end)

    assert {"5,20,35,50 * * * *", Foreman.Jobs.RebuildPrebuilds} in crontab
    assert :ok = Foreman.Jobs.RebuildPrebuilds.perform(%Oban.Job{})
  end
end
