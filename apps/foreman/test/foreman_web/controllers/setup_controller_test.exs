defmodule ForemanWeb.SetupControllerTest do
  use ForemanWeb.ConnCase
  alias Foreman.Jobs.SyncRepos

  @installed "/setup/github/installed"

  describe "coming back from installing the GitHub App" do
    test "queues a new sync for whoever is setting Foreman up, after a recent periodic scan",
         %{conn: conn} do
      completed_scan()
      conn = conn |> init_test_session(%{setup_ok: true}) |> get(@installed)

      assert redirected_to(conn) == ~p"/sign-in"
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "syncing your repos"
      assert syncs() == 2
    end

    test "queues a new sync for an admin", %{conn: conn} do
      completed_scan()
      %{conn: conn} = register_and_log_in_admin(%{conn: conn})

      assert redirected_to(get(conn, @installed)) == ~p"/"
      assert syncs() == 2
    end

    test "queues nothing for a visitor, who comes back to it after signing in", %{conn: conn} do
      conn = get(conn, @installed)

      assert redirected_to(conn) == ~p"/sign-in"
      assert syncs() == 0

      signed_in =
        build_conn()
        |> init_test_session(get_session(conn))
        |> ForemanWeb.UserAuth.sign_in(user_fixture(role: "admin"))

      assert redirected_to(signed_in) == @installed
    end

    test "queues nothing for a member, who can't sync by hand either", %{conn: conn} do
      %{conn: conn} = register_and_log_in(%{conn: conn})
      conn = get(conn, @installed)

      assert redirected_to(conn) == ~p"/"
      refute Phoenix.Flash.get(conn.assigns.flash, :info) =~ "syncing"
      assert syncs() == 0
    end
  end

  defp completed_scan do
    {:ok, prior} = SyncRepos.new(%{}) |> Oban.insert()
    prior |> Ecto.Changeset.change(state: "completed") |> Foreman.Repo.update!()
  end

  defp syncs, do: Foreman.Repo.aggregate(Oban.Job, :count)
end
