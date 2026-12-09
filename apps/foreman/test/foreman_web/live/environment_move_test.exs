defmodule ForemanWeb.EnvironmentMoveTest do
  @moduledoc "Moving an environment from its page: Move to…, Move back, and a move under way."
  use ForemanWeb.ConnCase

  alias ForemanProtocol.Command

  @move %{
    "address" => "100.74.27.50",
    "port" => 7311,
    "cpu" => "AMD Ryzen Threadripper 9980X 64-Cores",
    "cpu_flags" => String.duplicate("a", 64),
    "kernel" => "6.12.118",
    "guest" => String.duplicate("b", 64),
    "pool" => "10.250",
    "agent_disk" => String.duplicate("d", 64)
  }

  setup :register_and_log_in_admin

  setup %{user: user} do
    home = box_fixture(owner_user_id: user.id, name: "home", move: @move)

    spare =
      box_fixture(
        owner_user_id: user.id,
        name: "spare",
        move: %{@move | "address" => "100.74.27.51"}
      )

    intel =
      box_fixture(
        owner_user_id: user.id,
        name: "intel",
        move: %{@move | "cpu" => "Intel", "address" => "100.74.27.52"}
      )

    for box <- [home, spare, intel],
        do: {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)

    env =
      environment_fixture(
        user: user,
        box: home,
        desired_state: "suspended",
        observed_state: "suspended",
        observed_net_slot: 3,
        observed_agent_disk: String.duplicate("d", 64)
      )

    %{home: home, spare: spare, intel: intel, env: env}
  end

  test "Move to lists the boxes it could go to, and how it would move", %{conn: conn, env: env} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions button", "Move to") |> render_click()

    assert has_element?(view, "#move-modal [data-box=spare]", "Keeps its saved memory")
    assert has_element?(view, "#move-modal [data-box=intel]", "Leaves its saved memory behind")
    refute has_element?(view, "#move-modal [data-box=home]")
  end

  test "Move to says why it can't keep its memory on a box where its address is in use", %{
    conn: conn,
    env: env,
    user: user,
    spare: spare
  } do
    there = environment_fixture(user: user, box: spare, observed_net_slot: 3)
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions button", "Move to") |> render_click()

    assert has_element?(view, "#move-modal [data-box=spare]", "Leaves its saved memory behind")
    assert has_element?(view, "#move-modal [data-box=spare]", "#{there.slug} on spare")
  end

  test "moving it sends it, and the page says it's on its way", %{
    conn: conn,
    env: env,
    spare: spare
  } do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions button", "Move to") |> render_click()
    view |> element("#move-modal [data-box=spare] button", "Move here") |> render_click()

    assert_receive {:dispatch, %Command{type: "env.move_in", payload: %{mode: "suspended"}}}
    assert has_element?(view, "#env-moving", "Moving to spare")
    assert Foreman.Moves.active(env.id).to_box_id == spare.id
  end

  test "it can become the box it prefers too", %{conn: conn, env: env, spare: spare} do
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions button", "Move to") |> render_click()

    view
    |> form("#move-form", move: %{prefer: "true"})
    |> render_change()

    view |> element("#move-modal [data-box=spare] button", "Move here") |> render_click()
    assert Foreman.Moves.active(env.id).prefer
    assert Foreman.Moves.active(env.id).to_box_id == spare.id
  end

  test "an environment that's away has Move back", %{
    conn: conn,
    env: env,
    home: home,
    spare: spare
  } do
    env =
      env
      |> Ecto.Changeset.change(box_id: spare.id, preferred_box_id: home.id)
      |> Foreman.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#move-back", "Move back") |> render_click()

    assert_receive {:dispatch, %Command{type: "env.move_in"}}
    assert Foreman.Moves.active(env.id).reason == "return"
  end

  test "a move that can't happen says why", %{conn: conn, env: env, spare: spare} do
    Registry.unregister(Foreman.Registry, {:agent, spare.id})
    {:ok, view, _html} = live(conn, ~p"/environments/#{env.id}")
    view |> element("#env-actions button", "Move to") |> render_click()
    assert has_element?(view, "#move-modal [data-box=spare]", "offline")
    refute has_element?(view, "#move-modal [data-box=spare] button", "Move here")
  end
end
