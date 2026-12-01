defmodule ForemanWeb.EnvironmentNewTest do
  use ForemanWeb.ConnCase

  setup :register_and_log_in_admin

  setup do
    %{repo: repo_fixture(name: "storefront")}
  end

  # Stands in for the agent's channel process.
  defp online(box) do
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    box
  end

  defp selected_box(view) do
    view
    |> element("#new-environment select[name='environment[box_id]'] option[selected]")
    |> render()
  end

  test "the placement notice follows the memory override and clears when it fits", %{
    conn: conn,
    user: user
  } do
    online(
      box_fixture(
        owner_user_id: user.id,
        capacity_policy: "refuse",
        capacity: %{"cpus" => 8, "memory_mb" => 16_000},
        vm: %{
          "ready" => true,
          "default_cpus" => 2,
          "default_memory_mb" => 4096,
          "host_cpus" => 8,
          "host_memory_mb" => 16_000
        }
      )
    )

    {:ok, view, _html} = live(conn, ~p"/environments/new")
    view |> form("#new-environment", environment: %{memory_limit_mb: "15900"}) |> render_change()
    assert has_element?(view, "#placement-refuse")

    view |> form("#new-environment", environment: %{memory_limit_mb: ""}) |> render_change()
    refute has_element?(view, "#placement-refuse")
  end

  # The browser opens the overrides, so the server's markup never says
  # open. Without this a patch from typing in them closes them again.
  test "the resource limits stay open while their fields change", %{conn: conn, user: user} do
    online(box_fixture(owner_user_id: user.id))
    {:ok, view, _html} = live(conn, ~p"/environments/new")

    for value <- ["", "4"] do
      view |> form("#new-environment", environment: %{cpu_limit: value}) |> render_change()
      assert has_element?(view, "details#resource-limits[phx-mounted*='ignore_attrs']")
      assert has_element?(view, "details#resource-limits[phx-mounted*='open']")
    end
  end

  test "a malformed hostRequirements doesn't take the page down", %{conn: conn, user: user} do
    online(box_fixture(owner_user_id: user.id))
    bad = repo_fixture(name: "aaa", host_requirements: %{"cpus" => %{"n" => 1}})
    assert {:ok, _, _} = live(conn, ~p"/environments/new?repo_id=#{bad.id}")
    assert {:ok, _, _} = live(conn, ~p"/repos/#{bad.id}")
  end

  test "an admin starts on their own box, not whichever sorts first", %{conn: conn, user: user} do
    other = user_fixture()
    online(box_fixture(owner_user_id: other.id, name: "alpha"))
    online(box_fixture(owner_user_id: user.id, name: "zeta"))

    {:ok, view, _html} = live(conn, ~p"/environments/new")
    assert selected_box(view) =~ "zeta"
  end

  test "a box shared with you comes before someone else's", %{conn: conn, user: user} do
    other = user_fixture()
    online(box_fixture(owner_user_id: other.id, name: "alpha"))
    online(box_fixture(owner_user_id: other.id, name: "beta", shared_user_ids: [user.id]))

    {:ok, view, _html} = live(conn, ~p"/environments/new")
    assert selected_box(view) =~ "beta"
  end

  test "an online box comes before your own offline one", %{conn: conn, user: user} do
    other = user_fixture()
    online(box_fixture(owner_user_id: other.id, name: "alpha"))
    box_fixture(owner_user_id: user.id, name: "zeta")

    {:ok, view, _html} = live(conn, ~p"/environments/new")
    assert selected_box(view) =~ "alpha"
  end

  test "a repo link for a repo that can't be picked falls back to one that can", %{
    conn: conn,
    user: user,
    repo: repo
  } do
    online(box_fixture(owner_user_id: user.id))
    gone = repo_fixture(name: "legacy", devcontainer_path: nil)

    {:ok, view, html} = live(conn, ~p"/environments/new?repo_id=#{gone.id}")

    # What's selected is what the details under the select describe.
    assert view
           |> element("#new-environment select[name='environment[repo_id]'] option[selected]")
           |> render() =~ repo.name

    assert html =~ repo.devcontainer_path
  end

  describe "box preference" do
    test "is labelled as a preference, with Auto first", %{conn: conn, user: user} do
      online(box_fixture(owner_user_id: user.id, name: "zeta"))
      {:ok, view, _html} = live(conn, ~p"/environments/new")

      assert has_element?(view, "label", "Box preference")

      assert view
             |> element("#new-environment select[name='environment[box_id]'] option:first-child")
             |> render() =~ "Auto"
    end

    test "Auto says where it will go, and why", %{conn: conn, user: user} do
      online(
        box_fixture(
          owner_user_id: user.id,
          name: "small",
          capacity: %{"cpus" => 8, "memory_mb" => 8192}
        )
      )

      online(
        box_fixture(
          owner_user_id: user.id,
          name: "large",
          capacity: %{"cpus" => 8, "memory_mb" => 131_072}
        )
      )

      {:ok, view, _html} = live(conn, ~p"/environments/new")
      view |> form("#new-environment", environment: %{box_id: "auto"}) |> render_change()

      assert has_element?(view, "#auto-pick", "large")
      assert has_element?(view, "#auto-pick", "memory")
    end

    test "a preferred box that can't take it says where it goes instead", %{
      conn: conn,
      user: user,
      repo: repo
    } do
      home = box_fixture(owner_user_id: user.id, name: "home")
      online(box_fixture(owner_user_id: user.id, name: "spare"))

      {:ok, view, _html} = live(conn, ~p"/environments/new")
      view |> form("#new-environment", environment: %{box_id: home.id}) |> render_change()
      assert has_element?(view, "#placed-elsewhere", "home is offline")
      assert has_element?(view, "#placed-elsewhere", "spare")

      view
      |> form("#new-environment", environment: %{repo_id: repo.id, box_id: home.id})
      |> render_submit()

      env = Foreman.Repo.one!(Foreman.Environments.Environment)
      assert env.preferred_box_id == home.id
    end

    test "an environment away from its box says so", %{conn: conn, user: user} do
      home = box_fixture(owner_user_id: user.id, name: "home")
      spare = online(box_fixture(owner_user_id: user.id, name: "spare"))

      env =
        environment_fixture(user: user, box: spare)
        |> Ecto.Changeset.change(preferred_box_id: home.id, return_home: true)
        |> Foreman.Repo.update!()

      {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
      assert has_element?(view, "#away", "Away from home")

      {:ok, view, _html} = live(conn, ~p"/boxes/#{home.id}")
      assert has_element?(view, "#away-from-box", env.slug)
    end
  end
end
