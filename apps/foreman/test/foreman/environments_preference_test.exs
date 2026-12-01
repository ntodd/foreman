defmodule Foreman.EnvironmentsPreferenceTest do
  @moduledoc """
  A new environment's box preference: a box, or Auto. When the box it
  prefers can't take it, it goes on the best box that can and is marked
  away, to go back once its own box can have it.
  """
  use Foreman.DataCase

  alias Foreman.{Environments, Scope}
  alias Foreman.Environments.Environment
  alias ForemanProtocol.Command

  setup do
    user = user_fixture()
    %{user: user, scope: Scope.for_user(user), repo: repo_fixture(name: "storefront")}
  end

  defp online(box) do
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    box
  end

  defp create(ctx, box_id),
    do:
      Environments.create_environment(ctx.scope, %{"repo_id" => ctx.repo.id, "box_id" => box_id})

  test "a box picked by name is the one it prefers and goes on", ctx do
    box = online(box_fixture(owner_user_id: ctx.user.id))
    {:ok, env} = create(ctx, box.id)

    assert env.box_id == box.id
    assert env.preferred_box_id == box.id
    refute Environment.away?(env)
    refute env.return_home
    assert_receive {:dispatch, %Command{type: "env.create"}}
  end

  test "Auto goes on the best box and prefers none", ctx do
    _small =
      online(
        box_fixture(
          owner_user_id: ctx.user.id,
          name: "small",
          capacity: %{"cpus" => 8, "memory_mb" => 16_384}
        )
      )

    big =
      online(
        box_fixture(
          owner_user_id: ctx.user.id,
          name: "big",
          capacity: %{"cpus" => 8, "memory_mb" => 131_072}
        )
      )

    {:ok, env} = create(ctx, "auto")
    assert env.box_id == big.id
    assert env.preferred_box_id == nil
    refute Environment.away?(env)
  end

  test "an empty choice is Auto too", ctx do
    box = online(box_fixture(owner_user_id: ctx.user.id))
    {:ok, env} = create(ctx, "")
    assert {env.box_id, env.preferred_box_id} == {box.id, nil}
  end

  test "preferring an offline box puts it on another one, away, to go back", ctx do
    home = box_fixture(owner_user_id: ctx.user.id, name: "home")
    other = online(box_fixture(owner_user_id: ctx.user.id, name: "other"))

    {:ok, env} = create(ctx, home.id)
    assert env.box_id == other.id
    assert env.preferred_box_id == home.id
    assert Environment.away?(env)
    assert env.return_home
  end

  test "preferring a box that's full does the same", ctx do
    home =
      online(
        box_fixture(
          owner_user_id: ctx.user.id,
          name: "home",
          capacity_policy: "refuse",
          capacity: %{"cpus" => 8, "memory_mb" => 4096},
          vm: %{
            "ready" => true,
            "default_cpus" => 2,
            "default_memory_mb" => 8192,
            "host_cpus" => 8,
            "host_memory_mb" => 4096
          }
        )
      )

    other = online(box_fixture(owner_user_id: ctx.user.id, name: "other"))
    {:ok, env} = create(ctx, home.id)
    assert {env.box_id, env.preferred_box_id, env.return_home} == {other.id, home.id, true}
  end

  test "an offline box with nowhere else to go waits for it, as before", ctx do
    home = box_fixture(owner_user_id: ctx.user.id, name: "home")
    {:ok, env} = create(ctx, home.id)
    assert {env.box_id, env.preferred_box_id} == {home.id, home.id}
    refute Environment.away?(env)
  end

  test "a box that asks to confirm still asks", ctx do
    home =
      online(
        box_fixture(
          owner_user_id: ctx.user.id,
          capacity_policy: "warn",
          capacity: %{"cpus" => 8, "memory_mb" => 4096},
          vm: %{
            "ready" => true,
            "default_cpus" => 2,
            "default_memory_mb" => 8192,
            "host_cpus" => 8,
            "host_memory_mb" => 4096
          }
        )
      )

    assert {:confirm, _} = create(ctx, home.id)
  end

  test "Auto with nowhere to go says why", ctx do
    box_fixture(owner_user_id: ctx.user.id, name: "home")
    assert {:error, message} = create(ctx, "auto")
    assert message =~ "home is offline"
  end

  test "a box you can't use is refused, not swapped for one you can", ctx do
    other = user_fixture()
    theirs = online(box_fixture(owner_user_id: other.id))
    online(box_fixture(owner_user_id: ctx.user.id))
    assert {:error, "you can't use that box"} = create(ctx, theirs.id)
  end
end
