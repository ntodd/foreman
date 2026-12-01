defmodule Foreman.PlacementTest do
  @moduledoc """
  Auto placement: which of the boxes someone can use a new environment
  goes on, and why.
  """
  use Foreman.DataCase

  alias Foreman.Placement

  setup do
    user = user_fixture()
    %{user: user, repo: repo_fixture(name: "storefront")}
  end

  defp online(box) do
    {:ok, _} = Registry.register(Foreman.Registry, {:agent, box.id}, nil)
    box
  end

  defp box(ctx, attrs) do
    [owner_user_id: ctx.user.id, capacity: %{"cpus" => 16, "memory_mb" => 65_536}]
    |> Keyword.merge(attrs)
    |> box_fixture()
  end

  defp vm(memory_mb, extra \\ %{}) do
    Map.merge(
      %{
        "ready" => true,
        "default_cpus" => 4,
        "default_memory_mb" => 8192,
        "host_cpus" => 16,
        "host_memory_mb" => memory_mb
      },
      extra
    )
  end

  defp pick(ctx, opts \\ []), do: Placement.pick(ctx.user, ctx.repo, %{}, "main", opts)

  test "picks a box with a ready prebuild of the repo's branch first", ctx do
    plain = online(box(ctx, name: "plain"))
    prebuilt = online(box(ctx, name: "prebuilt"))
    _ = plain

    Foreman.Repo.insert!(%Foreman.Prebuilds.Prebuild{
      repo_id: ctx.repo.id,
      box_id: prebuilt.id,
      branch: "main",
      config_path: ctx.repo.devcontainer_path,
      status: "ready",
      built_at: DateTime.utc_now()
    })

    assert {:ok, %{id: id}, reason} = pick(ctx)
    assert id == prebuilt.id
    assert reason =~ "prebuild"
  end

  test "then the one with the most memory left", ctx do
    small =
      online(
        box(ctx,
          name: "small",
          capacity: %{"cpus" => 16, "memory_mb" => 32_768},
          vm: vm(32_768)
        )
      )

    big =
      online(
        box(ctx,
          name: "big",
          capacity: %{"cpus" => 16, "memory_mb" => 131_072},
          vm: vm(131_072)
        )
      )

    _ = small
    assert {:ok, %{id: id}, reason} = pick(ctx)
    assert id == big.id
    assert reason =~ "memory"
  end

  test "memory already given to running environments counts", ctx do
    busy = online(box(ctx, name: "busy", vm: vm(65_536)))
    quiet = online(box(ctx, name: "quiet", vm: vm(65_536)))

    for _ <- 1..3, do: environment_fixture(user: ctx.user, box: busy, repo: ctx.repo)

    assert {:ok, %{id: id}, _} = pick(ctx)
    assert id == quiet.id
  end

  test "your own box before one shared with you, all else equal", ctx do
    other = user_fixture()

    _shared =
      online(box(ctx, name: "aaa", owner_user_id: other.id, shared_user_ids: [ctx.user.id]))

    own = online(box(ctx, name: "zzz"))

    assert {:ok, %{id: id}, _} = pick(ctx)
    assert id == own.id
  end

  test "a box on bare metal before a nested one, all else equal", ctx do
    _nested = online(box(ctx, name: "aaa", vm: vm(65_536, %{"nested" => true})))
    metal = online(box(ctx, name: "zzz", vm: vm(65_536, %{"nested" => false})))

    assert {:ok, %{id: id}, _} = pick(ctx)
    assert id == metal.id
  end

  test "leaves out boxes that can't take it", ctx do
    _offline = box(ctx, name: "offline")
    _not_vm = online(box(ctx, name: "novm", vm: %{"ready" => false, "reason" => "no KVM"}))
    other = user_fixture()
    _not_theirs = online(box(ctx, name: "theirs", owner_user_id: other.id))

    _full =
      online(
        box(ctx,
          name: "full",
          capacity_policy: "refuse",
          capacity: %{"cpus" => 16, "memory_mb" => 4096},
          vm: vm(4096)
        )
      )

    assert {:error, message} = pick(ctx)
    assert message =~ "No box can take"
  end

  test "skips the boxes it's told to", ctx do
    first = online(box(ctx, name: "first"))
    second = online(box(ctx, name: "second"))

    assert {:ok, %{id: id}, _} = pick(ctx, except: [first.id])
    assert id == second.id
  end

  test "ranks every box with its reason, best first", ctx do
    online(box(ctx, name: "a"))
    box(ctx, name: "b")

    [{%{name: "a"}, :ok, _}, {%{name: "b"}, {:no, why}, _}] =
      Placement.rank(ctx.user, ctx.repo, %{}, "main")

    assert why =~ "offline"
  end
end
