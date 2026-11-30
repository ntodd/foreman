defmodule ForemanWeb.BoxCordonLiveTest do
  @moduledoc "Cordoning a box from its page, and the setting for taking moved environments."
  use ForemanWeb.ConnCase

  setup :register_and_log_in_admin

  test "an admin cordons a box and uncordons it", %{conn: conn, user: user} do
    box = box_fixture(owner_user_id: user.id, name: "desk")
    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")

    view |> element("#box-operations button", "Cordon") |> render_click()
    assert has_element?(view, "#box-cordoned", "No new environments go on desk")
    assert Foreman.Boxes.get_box!(box.id).placement_state == "cordoned"

    view |> element("#box-cordoned button", "Uncordon") |> render_click()
    refute has_element?(view, "#box-cordoned")
    assert Foreman.Boxes.get_box!(box.id).placement_state == "active"
  end

  test "the boxes page shows which are cordoned", %{conn: conn, user: user} do
    box_fixture(owner_user_id: user.id, name: "desk", placement_state: "cordoned")
    {:ok, view, _html} = live(conn, ~p"/boxes")
    assert render(view) =~ "Cordoned"
  end

  test "taking moved environments is one of its settings", %{conn: conn, user: user} do
    box = box_fixture(owner_user_id: user.id, name: "desk")
    {:ok, view, _html} = live(conn, ~p"/boxes/#{box.id}")

    view
    |> form("#box-settings", box: %{accepts_moves: "true"})
    |> render_submit()

    assert Foreman.Boxes.get_box!(box.id).accepts_moves
  end

  test "a member sees it's cordoned, but no buttons", %{user: _admin} do
    member = user_fixture()
    box = box_fixture(owner_user_id: member.id, placement_state: "cordoned")
    {:ok, view, _html} = live(log_in(build_conn(), member), ~p"/boxes/#{box.id}")

    assert has_element?(view, "#box-cordoned")
    refute has_element?(view, "button", "Uncordon")
  end
end
