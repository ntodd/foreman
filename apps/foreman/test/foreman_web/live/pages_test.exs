defmodule ForemanWeb.PagesTest do
  use ForemanWeb.ConnCase

  alias Foreman.{Environments, Repo, Scope}

  setup :register_and_log_in_admin

  setup %{user: user} do
    repo = repo_fixture(name: "storefront")
    box = box_fixture(owner_user_id: user.id, name: "desktop")
    %{repo: repo, box: box}
  end

  test "every page renders", %{conn: conn, repo: repo, box: box, user: user} do
    env = environment_fixture(user: user, repo: repo, box: box)

    for path <- [
          "/",
          "/environments/new",
          "/environments/#{env.id}",
          "/repos",
          "/repos/#{repo.id}",
          "/boxes",
          "/boxes/#{box.id}",
          "/secrets",
          "/settings",
          "/admin",
          "/admin/users",
          "/admin/audit"
        ] do
      {:ok, view, html} = live(conn, path)
      assert html =~ "Foreman", "#{path} didn't render"

      # One gutter between a page's sections, and none of the older, wider ones.
      assert has_element?(view, "main > div.card-grid"), "#{path} isn't on the card grid"

      for wide <- ~w(space-y-6 gap-6) do
        refute has_element?(view, "main .#{wide}"), "#{path} still has a #{wide} gutter"
      end
    end
  end

  test "the Deployment page says which version is running", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/admin")
    assert html =~ "Foreman #{Application.spec(:foreman, :vsn)}"
    assert Foreman.Config.version() == to_string(Application.spec(:foreman, :vsn))
  end

  test "the Deployment page says whether this deployment has its own tailnet tag", %{conn: conn} do
    Application.put_env(:foreman, :tailscale, %{client_id: "c", client_secret: "s"})
    on_exit(fn -> Application.delete_env(:foreman, :tailscale) end)

    {:ok, view, _html} = live(conn, "/admin")
    assert has_element?(view, "#tailscale-sweep", "FOREMAN_TAILSCALE_DEPLOYMENT_TAG")

    Application.put_env(:foreman, :tailscale, %{
      client_id: "c",
      client_secret: "s",
      deployment_tag: "tag:foreman-dev"
    })

    {:ok, view, html} = live(conn, "/admin")
    assert html =~ "tag:foreman-env, tag:foreman-dev"
    refute has_element?(view, "#tailscale-sweep")
  end

  test "creating an environment from the form", %{conn: conn, repo: repo, box: box} do
    {:ok, view, _html} = live(conn, ~p"/environments/new")

    {:error, {:live_redirect, %{to: "/environments/" <> _}}} =
      view
      |> form("#new-environment",
        environment: %{repo_id: repo.id, box_id: box.id, branch: "main"}
      )
      |> render_submit()

    assert [%{slug: "storefront-1"}] =
             Environments.list_environments(
               Scope.for_user(Repo.get_by!(Foreman.Accounts.User, role: "admin"))
             )
  end

  test "a warn-policy box asks for confirmation first", %{conn: conn, user: user} do
    big = repo_fixture(name: "monolith", host_requirements: %{"cpus" => 64})
    box = box_fixture(owner_user_id: user.id, capacity_policy: "warn")
    {:ok, view, _html} = live(conn, ~p"/environments/new")

    html =
      view
      |> form("#new-environment", environment: %{repo_id: big.id, box_id: box.id})
      |> render_submit()

    assert html =~ "Create anyway"
    assert html =~ "64 CPUs"
  end

  test "with Tailscale, a started environment shows SSH and Open in VS Code and Zed links", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    Application.put_env(:foreman, :tailscale, %{client_id: "c", client_secret: "s"})
    on_exit(fn -> Application.delete_env(:foreman, :tailscale) end)

    env = environment_fixture(user: user, repo: repo, box: box)

    env =
      Repo.update!(
        Ecto.Changeset.change(env,
          remote_user: "vscode",
          workspace_folder: "/workspaces/storefront",
          devcontainer_service: "app"
        )
      )

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    assert has_element?(view, "#ssh-command", "ssh vscode@#{env.slug}")

    assert has_element?(
             view,
             ~s|a[href="vscode://vscode-remote/ssh-remote+vscode@#{env.slug}/workspaces/storefront"]|,
             "Open in VS Code"
           )

    assert has_element?(
             view,
             ~s|a[href="zed://ssh/vscode@#{env.slug}/workspaces/storefront"]|,
             "Open in Zed"
           )
  end

  test "connection commands quote workspace paths and skip invalid account names", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)

    env =
      env
      |> Ecto.Changeset.change(
        remote_user: "vscode",
        workspace_folder: "/workspaces/My Project",
        devcontainer_service: "app"
      )
      |> Repo.update!()

    {:ok, view, _} = live(conn, ~p"/environments/#{env.id}")
    assert has_element?(view, "#exec-command", "-w '/workspaces/My Project'")
    env |> Ecto.Changeset.change(remote_user: "two words") |> Repo.update!()
    {:ok, next, _} = live(conn, ~p"/environments/#{env.id}")
    refute has_element?(next, "#exec-command")
    refute has_element?(next, "#ssh-command")
  end

  test "without Tailscale, a started environment says why SSH and VS Code are missing", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)

    env =
      Repo.update!(
        Ecto.Changeset.change(env,
          remote_user: "vscode",
          workspace_folder: "/workspaces/storefront",
          devcontainer_service: "app"
        )
      )

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    refute has_element?(view, "#ssh-command")
    assert has_element?(view, "#tailscale-off", "FOREMAN_TAILSCALE_CLIENT_ID")
  end

  test "the environment page offers restart now or later after a secrets change", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)

    Repo.update!(
      Ecto.Changeset.change(env, pending_restart: true, pending_changes: ["NEON_API_KEY"])
    )

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    assert has_element?(view, "#pending-restart", "Secrets changed: NEON_API_KEY")
    assert has_element?(view, "button", "Restart affected")
    assert has_element?(view, "button", "Restart all")

    view |> element("button", "Later") |> render_click()
    refute has_element?(view, "#pending-restart")

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("button", "Restart affected") |> render_click()

    assert [%{action: "restart_affected", args: %{"changed" => ["NEON_API_KEY"]}} | _] =
             Foreman.Operations.list_for_environment(env.id)
  end

  test "a running operation can be cancelled from the environment page", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    {:ok, op} = Foreman.Environments.rebuild(Foreman.Scope.for_user(user), env)
    assert_receive {:dispatch, %{type: "env.rebuild"}}

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#cancel-op", "Cancel rebuild") |> render_click()

    assert_receive {:dispatch, %{type: "op.cancel", payload: %{target_op_id: target}}}
    assert target == op.id
  end

  test "destroying asks git first and requires typing the slug when work would be lost", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions [role=menuitem]", "Destroy") |> render_click()
    assert render(view) =~ "Checking for unsaved work"

    assert_receive {:dispatch, %{type: "env.git_status", op_id: op_id}}

    {:ok, op} =
      Foreman.Operations.finish(
        op_id,
        "ok",
        %{"clean" => false, "changed_files" => 3, "unpushed_commits" => 1, "branch" => "main"},
        nil
      )

    send(view.pid, {:operation, op})

    html = render(view)
    assert html =~ "3 uncommitted changes and 1 unpushed commit"
    assert view |> element("#destroy-modal button", "Destroy") |> render() =~ "disabled"

    view |> form("#destroy-modal form", %{confirm: env.slug}) |> render_change()
    view |> element("#destroy-modal button", "Destroy") |> render_click()
    assert Repo.reload!(env).desired_state == "destroyed"
  end

  test "secrets are added and never shown back", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/secrets")

    view
    |> form("#user-secrets-form", secret: %{name: "OPENAI_API_KEY", value: "sk-very-secret"})
    |> render_submit()

    html = render(view)
    assert html =~ "OPENAI_API_KEY"
    refute html =~ "sk-very-secret"
  end

  test "an environment lists the owner, repo and user secrets it gets", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)
    scope = Scope.for_user(user)
    owner = Repo.preload(repo, :owner).owner

    {:ok, _} = Foreman.Secrets.put_secret(scope, "owner", owner, %{name: "ORG_KEY", value: "o"})
    {:ok, _} = Foreman.Secrets.put_secret(scope, "repo", repo, %{name: "DB_URL", value: "r"})
    {:ok, _} = Foreman.Secrets.put_secret(scope, "user", user, %{name: "MY_TOKEN", value: "u"})
    {:ok, _} = Foreman.Secrets.put_secret(scope, "environment", env, %{name: "OWN", value: "e"})

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")

    assert has_element?(view, "#env-secrets--inherited-owner-ORG_KEY", "Owner")
    assert has_element?(view, "#env-secrets--inherited-repo-DB_URL", "Repo")
    assert has_element?(view, "#env-secrets--inherited-user-MY_TOKEN", "User")
    refute has_element?(view, "#env-secrets--inherited [id$=OWN]")
    assert has_element?(view, "#env-secrets-OWN")
  end

  test "a repo lists its owner's secrets", %{conn: conn, user: user, repo: repo} do
    owner = Repo.preload(repo, :owner).owner

    {:ok, _} =
      Foreman.Secrets.put_secret(Scope.for_user(user), "owner", owner, %{
        name: "ORG_KEY",
        value: "o"
      })

    {:ok, view, _html} = live(conn, ~p"/repos/#{repo.id}")
    assert has_element?(view, "#repo-secrets--inherited-owner-ORG_KEY", "Owner")
  end

  test "a level with nothing above it lists no inherited secrets", %{conn: conn, repo: repo} do
    {:ok, view, _html} = live(conn, ~p"/repos/#{repo.id}")
    refute has_element?(view, "#repo-secrets--inherited")
  end

  test "an environment secret can be moved up to the repo or to your own secrets", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)
    scope = Scope.for_user(user)

    {:ok, _} =
      Foreman.Secrets.put_secret(scope, "environment", env, %{"name" => "A", "value" => "1"})

    {:ok, _} =
      Foreman.Secrets.put_secret(scope, "environment", env, %{"name" => "B", "value" => "2"})

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")

    view |> element("#env-secrets-A-promote-repo") |> render_click()
    assert render(view) =~ "Moved A to #{repo.full_name}&#39;s secrets"
    refute has_element?(view, "#env-secrets-A")

    view |> element("#env-secrets-B-promote-user") |> render_click()
    assert render(view) =~ "Moved B to your secrets"
    refute has_element?(view, "#env-secrets-B")

    assert has_element?(view, "#env-secrets--inherited-repo-A")
    assert has_element?(view, "#env-secrets--inherited-user-B")

    {:ok, [%{name: "A"}]} = Foreman.Secrets.list_secrets(scope, "repo", repo)
    {:ok, [%{name: "B", repo_ids: [repo_id]}]} = Foreman.Secrets.list_secrets(scope, "user", user)
    assert repo_id == repo.id
  end

  test "moving a secret up says why when it can't", %{
    conn: conn,
    user: user,
    repo: repo,
    box: box
  } do
    env = environment_fixture(user: user, repo: repo, box: box)
    scope = Scope.for_user(user)
    {:ok, _} = Foreman.Secrets.put_secret(scope, "repo", repo, %{"name" => "A", "value" => "old"})

    {:ok, _} =
      Foreman.Secrets.put_secret(scope, "environment", env, %{"name" => "A", "value" => "1"})

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")
    view |> element("#env-secrets-A-promote-repo") |> render_click()

    assert render(view) =~ "#{repo.full_name} already has a secret named A"
    assert has_element?(view, "#env-secrets-A")
  end

  test "a member can move an environment secret to their own secrets, not the repo's", %{
    repo: repo
  } do
    member = user_fixture()
    env = environment_fixture(user: member, repo: repo)

    {:ok, _} =
      Foreman.Secrets.put_secret(Scope.for_user(member), "environment", env, %{
        "name" => "A",
        "value" => "1"
      })

    {:ok, view, _html} =
      live(log_in(build_conn(), member), ~p"/environments/#{env.id}?tab=secrets")

    assert has_element?(view, "#env-secrets-A-promote-user")
    refute has_element?(view, "#env-secrets-A-promote-repo")
  end

  test "an admin can't move someone else's environment secret", %{conn: conn, repo: repo} do
    member = user_fixture()
    env = environment_fixture(user: member, repo: repo)

    {:ok, _} =
      Foreman.Secrets.put_secret(Scope.for_user(member), "environment", env, %{
        "name" => "A",
        "value" => "1"
      })

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}?tab=secrets")
    assert has_element?(view, "#env-secrets-A")
    refute has_element?(view, "#env-secrets-A-promote")
  end

  test "a box that needs a reboot says so on its page and its card", %{conn: conn, user: user} do
    box =
      box_fixture(
        owner_user_id: user.id,
        name: "stale",
        reboot_required: true,
        reboot_packages: ["libc6", "linux-image-6.8.0-90-generic"],
        livepatch: true
      )

    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")
    assert has_element?(view, "#box-reboot-alert", "needs a reboot")
    assert has_element?(view, "#box-reboot-alert", "libc6")

    {:ok, view, _html} = live(conn, ~p"/boxes")
    assert has_element?(view, "#box-#{box.id} [data-role=reboot-alert]", "Reboot required")
  end

  # Livepatch is shown, but doesn't make the reboot any less required.
  test "a box with a livepatch still needs its reboot, and says Livepatch is on", %{
    conn: conn,
    user: user
  } do
    box =
      box_fixture(
        owner_user_id: user.id,
        name: "patched",
        reboot_required: true,
        reboot_packages: ["linux-image-6.8.0-90-generic"],
        livepatch: true
      )

    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")
    assert has_element?(view, "#box-reboot-alert", "needs a reboot")
    assert has_element?(view, "#box-reboot-alert", "Livepatch")

    {:ok, view, _html} = live(conn, ~p"/boxes")
    assert has_element?(view, "#box-#{box.id} [data-role=reboot-alert]", "Reboot required")
  end

  test "a box that doesn't need a reboot shows nothing", %{conn: conn, user: user} do
    box = box_fixture(owner_user_id: user.id, name: "fresh", reboot_required: false)
    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")
    refute has_element?(view, "#box-reboot-alert")
  end

  # Without its firewall, code in a box's environments reaches the
  # tailnet as the box, with the box's grants.
  test "a box whose firewall isn't loaded gets an alert everywhere it's shown", %{
    conn: conn,
    user: user
  } do
    bare = box_fixture(owner_user_id: user.id, name: "bare", firewall: "missing")

    {:ok, view, _html} = live(conn, ~p"/boxes/#{bare.id}")
    assert has_element?(view, "#box-firewall-alert", "can't confirm")
    assert has_element?(view, "#box-firewall-alert", "reach the tailnet as this box")
    assert has_element?(view, "#box-firewall-alert", "/agent/install.sh | sudo sh")

    {:ok, view, _html} = live(conn, ~p"/boxes")

    assert has_element?(
             view,
             "#box-#{bare.id} [data-role=firewall-alert]",
             "Firewall unconfirmed"
           )

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#fleet-attention-#{bare.id} [data-role=firewall-alert]",
             "Firewall unconfirmed"
           )
  end

  # Running the install script again without them would reset them.
  test "the command to fix a box's firewall keeps its policy and default bridge", %{
    conn: conn,
    user: user
  } do
    box =
      box_fixture(
        owner_user_id: user.id,
        name: "kept",
        firewall: "outdated",
        firewall_default_bridge: "reaches_tailnet"
      )

    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")

    assert has_element?(
             view,
             "#box-firewall-alert",
             "sudo sh -s -- --default-bridge-reaches-tailnet"
           )
  end

  # The install script blocks private networks unless the box opted in,
  # and the control plane can't tell a choice from the old default.
  test "a box that lets environments reach its LAN is told a re-run can block it", %{
    conn: conn,
    user: user
  } do
    for {name, block_lan, warned} <- [{"open", false, true}, {"shut", true, false}] do
      box =
        box_fixture(
          owner_user_id: user.id,
          name: name,
          firewall: "outdated",
          firewall_block_lan: block_lan
        )

      {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")
      assert has_element?(view, "#box-firewall-alert", "Run the install command")
      assert has_element?(view, "#box-firewall-alert", "--allow-lan") == warned
    end
  end

  test "a box with other firewall rules than its agent's is told to re-run the install", %{
    conn: conn,
    user: user
  } do
    old = box_fixture(owner_user_id: user.id, name: "old", firewall: "outdated")

    {:ok, view, _html} = live(conn, ~p"/boxes/#{old.id}")
    assert has_element?(view, "#box-firewall-alert", "differ from the ones its agent ships with")

    {:ok, view, _html} = live(conn, ~p"/boxes")

    assert has_element?(
             view,
             "#box-#{old.id} [data-role=firewall-alert]",
             "Firewall rules differ"
           )
  end

  test "a box whose default bridge reaches the tailnet says builds can too", %{
    conn: conn,
    user: user
  } do
    open =
      box_fixture(
        owner_user_id: user.id,
        name: "open-bridge",
        firewall: "active",
        firewall_default_bridge: "reaches_tailnet"
      )

    {:ok, view, _html} = live(conn, ~p"/boxes/#{open.id}")
    assert has_element?(view, "#box-firewall-alert", "Image builds")
    assert has_element?(view, "#box-firewall-alert", "--default-bridge-reaches-tailnet")
  end

  test "a box with its firewall loaded, or an agent that doesn't say, has no firewall alert", %{
    conn: conn,
    user: user
  } do
    fine =
      box_fixture(
        owner_user_id: user.id,
        name: "fine",
        firewall: "active",
        firewall_default_bridge: "filtered"
      )

    unknown = box_fixture(owner_user_id: user.id, name: "unknown-fw")

    for b <- [fine, unknown] do
      {:ok, view, _html} = live(conn, ~p"/boxes/#{b.id}")
      refute has_element?(view, "#box-firewall-alert")
    end

    {:ok, view, _html} = live(conn, ~p"/boxes")
    refute has_element?(view, "[data-role=firewall-alert]")
  end

  test "adding a box shows a one-time install command", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/boxes")
    html = view |> form("#join-token-form", box: %{box_name: "work-box"}) |> render_submit()
    assert html =~ "/agent/install.sh | sudo sh -s -- --token fj_"
  end

  test "members can't see other people's environments", %{repo: repo} do
    other = user_fixture()
    env = environment_fixture(user: other, repo: repo)
    member = user_fixture()
    conn = log_in(build_conn(), member)

    assert_raise Ecto.NoResultsError, fn -> live(conn, ~p"/environments/#{env.id}") end
  end
end
