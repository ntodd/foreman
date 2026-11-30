defmodule Foreman.BoxesCordonTest do
  @moduledoc """
  Cordoning a box: no new environments go on it while it's being looked
  after, and what's on it carries on. And which boxes take environments
  moved off other people's boxes.
  """
  use Foreman.DataCase

  alias Foreman.{Boxes, Environments, Placement, Scope}
  alias Foreman.Environments.Environment

  setup do
    user = user_fixture()
    admin = Scope.for_user(user_fixture(role: "admin"))

    %{
      user: user,
      scope: Scope.for_user(user),
      admin: admin,
      repo: repo_fixture(name: "storefront")
    }
  end

  defp online(box) do
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    box
  end

  test "an admin cordons and uncordons a box", ctx do
    box = box_fixture(owner_user_id: ctx.user.id)

    assert {:ok, box} = Boxes.cordon(ctx.admin, box)
    assert box.placement_state == "cordoned"
    assert Boxes.cordoned?(box)

    assert {:ok, box} = Boxes.uncordon(ctx.admin, box)
    assert box.placement_state == "active"
    refute Boxes.cordoned?(box)
  end

  test "only an admin can", ctx do
    box = box_fixture(owner_user_id: ctx.user.id)
    assert {:error, :unauthorized} = Boxes.cordon(ctx.scope, box)
  end

  test "Auto doesn't place anything on a cordoned box", ctx do
    cordoned = online(box_fixture(owner_user_id: ctx.user.id, name: "aaa"))
    other = online(box_fixture(owner_user_id: ctx.user.id, name: "zzz"))
    {:ok, _} = Boxes.cordon(ctx.admin, cordoned)

    assert {:ok, %{id: id}, _} = Placement.pick(ctx.user, ctx.repo, %{}, "main")
    assert id == other.id

    cordoned_id = cordoned.id

    assert [{_, :ok, _}, {%{id: ^cordoned_id}, {:no, why}, _}] =
             Placement.rank(ctx.user, ctx.repo, %{}, "main")

    assert why =~ "cordoned"
  end

  test "a new environment that prefers a cordoned box goes elsewhere, away", ctx do
    home = online(box_fixture(owner_user_id: ctx.user.id, name: "home"))
    spare = online(box_fixture(owner_user_id: ctx.user.id, name: "spare"))
    {:ok, _} = Boxes.cordon(ctx.admin, home)

    {:ok, env} =
      Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => home.id})

    assert {env.box_id, env.preferred_box_id} == {spare.id, home.id}
    assert Environment.away?(env)
  end

  test "what's on a cordoned box still starts", ctx do
    box = online(box_fixture(owner_user_id: ctx.user.id))

    env =
      environment_fixture(
        user: ctx.user,
        box: box,
        desired_state: "stopped",
        observed_state: "stopped"
      )

    {:ok, _} = Boxes.cordon(ctx.admin, box)

    assert {:ok, _op} = Environments.start(ctx.scope, Environments.get!(env.id))
  end

  test "a box that takes moved environments is a target for anyone's, when moving", ctx do
    other = user_fixture()
    spare = online(box_fixture(owner_user_id: other.id, name: "spare", accepts_moves: true))
    _private = online(box_fixture(owner_user_id: other.id, name: "private"))

    assert {:error, _} = Placement.pick(ctx.user, ctx.repo, %{}, "main")

    assert {:ok, %{id: id}, _} = Placement.pick(ctx.user, ctx.repo, %{}, "main", for: :move)
    assert id == spare.id
  end

  test "whether a box takes moved environments is a setting", ctx do
    box = box_fixture(owner_user_id: ctx.user.id)

    {:ok, box} =
      Boxes.update_box(ctx.admin, box, %{"name" => box.name, "accepts_moves" => "true"})

    assert box.accepts_moves
  end
end
