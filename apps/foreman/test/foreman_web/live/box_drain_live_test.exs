defmodule ForemanWeb.BoxDrainLiveTest do
  @moduledoc "Draining a box from its page, and taking it out of the drain."
  use ForemanWeb.ConnCase

  alias ForemanProtocol.Command

  @move %{
    "address" => "100.74.27.50",
    "port" => 7311,
    "cpu" => "x",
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

    for box <- [home, spare],
        do: {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)

    %{home: home, spare: spare}
  end

  test "Drain moves its environments off and shows how far it's got", %{
    conn: conn,
    user: user,
    home: home
  } do
    environment_fixture(
      user: user,
      box: home,
      desired_state: "stopped",
      observed_state: "stopped"
    )

    {:ok, view, _html} = live(conn, ~p"/boxes/#{home.id}")

    view |> element("#box-operations button", "Drain") |> render_click()
    assert_receive {:dispatch, %Command{type: "env.move_in"}}
    assert has_element?(view, "#box-draining", "1 environment left")
  end

  test "an empty drained box says it's safe to work on, and can be taken out of the drain", %{
    conn: conn,
    home: home
  } do
    {:ok, view, _html} = live(conn, ~p"/boxes/#{home.id}")
    view |> element("#box-operations button", "Drain") |> render_click()
    assert has_element?(view, "#box-draining", "Nothing is on home")

    view |> element("#box-draining button", "End the drain") |> render_click()
    refute has_element?(view, "#box-draining")
    assert Foreman.Boxes.get_box!(home.id).placement_state == "active"
  end
end
