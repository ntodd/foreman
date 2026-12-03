defmodule ForemanWeb.EnvironmentTabsTest do
  use ForemanWeb.ConnCase

  alias Foreman.{Repo, Scope, Secrets}

  setup :register_and_log_in_admin

  setup %{user: user} do
    box = box_fixture(owner_user_id: user.id)
    %{env: environment_fixture(user: user, box: box)}
  end

  defp put_env_secret(user, env, name),
    do:
      {:ok, _} =
        Secrets.put_secret(Scope.for_user(user), "environment", env, %{name: name, value: "v"})

  test "the overview has connecting and activity, and leaves secrets to their own tab", %{
    conn: conn,
    env: env
  } do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(view, "#env-tabs a[aria-current=page]", "Overview")
    assert has_element?(view, "#connect")
    assert has_element?(view, "#activity")
    refute has_element?(view, "#env-secrets")
  end

  test "the overview leads with the live log, above connecting", %{conn: conn, env: env} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(view, "#env-overview > div:first-child > #activity:first-child")
    assert has_element?(view, "#env-overview > div:first-child > #activity + #connect")
  end

  test "the Secrets tab has the environment's secrets and nothing from the overview", %{
    conn: conn,
    user: user,
    env: env
  } do
    put_env_secret(user, env, "API_KEY")

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-tab-secrets") |> render_click()
    assert_patch(view, ~p"/environments/#{env.id}?tab=secrets")

    assert has_element?(view, "#env-tabs a[aria-current=page]", "Secrets")
    assert has_element?(view, "#env-secrets-API_KEY")
    refute has_element?(view, "#connect")
    refute has_element?(view, "#activity")

    view |> element("#env-tab-overview") |> render_click()
    assert_patch(view, ~p"/environments/#{env.id}")
    assert has_element?(view, "#activity")
  end

  test "the Secrets tab counts the environment's own secrets as they change", %{
    conn: conn,
    user: user,
    env: env
  } do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")
    refute has_element?(view, "#env-tab-secrets [data-role=count]")

    view
    |> form("#env-secrets-form", secret: %{name: "ONE", value: "1"})
    |> render_submit()

    assert has_element?(view, "#env-tab-secrets [data-role=count]", "1")

    put_env_secret(user, env, "TWO")

    view
    |> form("#env-secrets-form", secret: %{name: "THREE", value: "3"})
    |> render_submit()

    assert has_element?(view, "#env-tab-secrets [data-role=count]", "3")

    view |> element("#env-secrets-ONE button[phx-click=delete]") |> render_click()
    assert has_element?(view, "#env-tab-secrets [data-role=count]", "2")
  end

  test "an unknown tab shows the overview", %{conn: conn, env: env} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=nope")
    assert has_element?(view, "#env-tabs a[aria-current=page]", "Overview")
    assert has_element?(view, "#activity")
  end

  test "a long list of changed secrets names the first few and the rest on request", %{
    conn: conn,
    env: env
  } do
    names = for n <- 1..14, do: "SECRET_#{n}"
    Repo.update!(Ecto.Changeset.change(env, pending_restart: true, pending_changes: names))

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(view, "#pending-restart", "SECRET_1, SECRET_2, SECRET_3")
    assert has_element?(view, "#pending-restart-more[aria-expanded=false]", "and 11 more")
    refute has_element?(view, "#pending-restart", "SECRET_4")

    view |> element("#pending-restart-more") |> render_click()
    assert has_element?(view, "#pending-restart", "SECRET_13, SECRET_14")
    assert has_element?(view, "#pending-restart-more[aria-expanded=true]", "Show fewer")

    view |> element("#pending-restart-more") |> render_click()
    refute has_element?(view, "#pending-restart", "SECRET_4")
  end

  test "a short list of changed secrets is named in full", %{conn: conn, env: env} do
    Repo.update!(Ecto.Changeset.change(env, pending_restart: true, pending_changes: ~w(A B C)))

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")

    assert has_element?(view, "#pending-restart", "A, B, C")
    refute has_element?(view, "#pending-restart-more")
  end

  test "the Secrets tab marks an inherited secret the environment overrides", %{
    conn: conn,
    user: user,
    env: env
  } do
    scope = Scope.for_user(user)
    %{repo: repo} = Repo.preload(env, repo: :owner)
    {:ok, _} = Secrets.put_secret(scope, "owner", repo.owner, %{name: "SENTRY_DSN", value: "o"})
    {:ok, _} = Secrets.put_secret(scope, "repo", repo, %{name: "DB_URL", value: "r"})
    put_env_secret(user, env, "SENTRY_DSN")

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")

    assert has_element?(
             view,
             "#env-secrets--inherited-owner-SENTRY_DSN [data-role=overridden]",
             "Overridden"
           )

    refute has_element?(view, "#env-secrets--inherited-repo-DB_URL [data-role=overridden]")
  end

  test "the Secrets tab says when the environment inherits nothing", %{conn: conn, env: env} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")
    assert has_element?(view, "#env-secrets--inherited", "doesn't inherit any secrets")
  end
end
