defmodule Foreman.Prebuilds do
  @moduledoc """
  Prebuilds (`Foreman.Prebuilds.Prebuild`): an admin has a box build one
  for a repo's default branch and devcontainer config, and new
  environments of the repo on that box, on that branch, start from it
  instead of cloning and building from nothing. Another build replaces it
  once it's ready.

  A prebuild belongs to no one: it clones with an installation token that
  reads the repo and nothing else, and has no user's secrets. A repo can
  turn on giving it the repo's and its owner's secrets
  (`Foreman.Repos.set_prebuild_secrets/3`), which its environments get
  anyway. So an environment starts from one only once its user's own
  token has shown it reads the repo (`Foreman.Environments.Commands`).
  """
  import Ecto.Query

  alias Foreman.{Agents, Boxes, GitHub, Operations, Repo, Repos, Scope, Secrets, Tailscale}
  alias Foreman.Operations.{Operation, Redactions}
  alias Foreman.Prebuilds.{Inputs, Prebuild}
  alias ForemanProtocol.{Command, Redaction}

  require Logger

  @default_config ".devcontainer/devcontainer.json"

  def subscribe(repo_id), do: Phoenix.PubSub.subscribe(Foreman.PubSub, topic(repo_id))

  defp topic(repo_id), do: "prebuilds:#{repo_id}"

  defp broadcast(%Prebuild{} = prebuild) do
    Phoenix.PubSub.broadcast(Foreman.PubSub, topic(prebuild.repo_id), {:prebuild, prebuild.id})
  end

  @doc """
  A repo's prebuilds on each box, by box id, as its page shows them: the
  ready ones, the one new environments start from (`ready_id/3`) first,
  then the latest attempt when it isn't one of those (it's building, or
  failed).
  """
  def by_box(repo) do
    from(p in Prebuild, where: p.repo_id == ^repo.id, order_by: [desc: p.inserted_at])
    |> Repo.all()
    |> Enum.group_by(& &1.box_id)
    |> Map.new(fn {box_id, [latest | _] = prebuilds} ->
      ready =
        prebuilds
        |> Enum.filter(&(&1.status == "ready"))
        |> Enum.sort_by(&(&1.built_at || &1.inserted_at), {:desc, DateTime})
        |> Enum.sort_by(&(unused_because(repo, &1) != nil))

      {box_id, if(latest.status == "ready", do: ready, else: ready ++ [latest])}
    end)
  end

  @doc """
  For each of `repos`, on how many of the boxes `box_ids` a new
  environment of its default branch starts from a prebuild, by repo id.
  A repo with none is left out.
  """
  def ready_box_counts([], _box_ids), do: %{}

  def ready_box_counts(repos, box_ids) do
    by_id = Map.new(repos, &{&1.id, &1})

    from(p in Prebuild,
      where: p.repo_id in ^Map.keys(by_id) and p.box_id in ^box_ids and p.status == "ready"
    )
    |> Repo.all()
    |> Enum.filter(&is_nil(unused_because(by_id[&1.repo_id], &1)))
    |> Enum.uniq_by(&{&1.repo_id, &1.box_id})
    |> Enum.frequencies_by(& &1.repo_id)
  end

  @doc """
  Why new environments of `repo`'s default branch won't start from a
  prebuild: `{:config, path}` when it's of a devcontainer config the repo
  no longer uses, `{:branch, branch}` when it's of another branch, and nil
  when they will.
  """
  def unused_because(repo, %Prebuild{} = prebuild) do
    cond do
      prebuild.config_path != config_path(repo) -> {:config, prebuild.config_path}
      prebuild.branch != repo.default_branch -> {:branch, prebuild.branch}
      true -> nil
    end
  end

  @doc "One of a repo's prebuilds."
  def get(repo, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.one(from p in Prebuild, where: p.id == ^id and p.repo_id == ^repo.id)
      :error -> nil
    end
  end

  @doc "The ids of every prebuild the control plane knows on a box, whatever its status."
  def ids_on_box(box_id),
    do: Repo.all(from p in Prebuild, where: p.box_id == ^box_id, select: p.id)

  @doc "The id of the ready prebuild a new environment of `repo` on a box and branch starts from."
  def ready_id(repo, box_id, branch) do
    with %Prebuild{id: id} <- ready(repo, box_id, branch), do: id
  end

  @doc "The ready prebuild a new environment of `repo` on a box and branch starts from."
  def ready(repo, box_id, branch) do
    config_path = config_path(repo)

    Repo.one(
      from p in Prebuild,
        where:
          p.repo_id == ^repo.id and p.box_id == ^box_id and p.branch == ^branch and
            p.config_path == ^config_path and p.status == "ready",
        order_by: [desc: p.built_at],
        limit: 1
    )
  end

  @doc """
  Has `box` build a prebuild of `repo`'s default branch. The prebuild is
  `building` until the box reports back (`record_result/1`).
  """
  def build(%Scope{} = scope, repo, box) do
    box = Boxes.get_box(box.id) || box
    repo = Repo.preload(repo, :owner)

    with :ok <- check_build(scope, repo, box),
         do: start_build(scope, repo, box, nil)
  end

  @doc """
  Has `box` build a prebuild of `repo` again, on no one's behalf, for
  `reason` (`:changed` or `:nightly`, see `rebuild_due/1`). Unlike a build
  an admin asks for, it doesn't start while anything else is building on
  the box, or when the box is low on disk or hasn't said how much it has
  free: `{:skip, why}`.

  `seen: {ready_id, latest_id}` is what made it due: the ready prebuild
  and the latest attempt for the repo on the box. When either has changed
  by the time the build would start (another build finished, or an admin
  deleted it), it doesn't start.
  """
  def build_for_system(repo, box, reason, opts \\ []) when reason in [:changed, :nightly] do
    box = Boxes.get_box(box.id) || box
    repo = Repo.preload(repo, :owner)

    with :ok <- check_automatic(repo, box),
         do: start_build(%Scope{}, repo, box, %{reason: reason, seen: opts[:seen]})
  end

  @nightly_hours 4
  # How often a prebuild is built again when GitHub can't say what changed
  # since it (or the box didn't report its commit), at most.
  @unknown_change_hours 6

  @doc """
  Starts the automatic builds that are due, at most one on each box, and
  returns `{repo_id, box_id, reason}` for each it started. Only a repo
  with a ready prebuild in use on a box is built again there (building
  one by hand opts it in), and the prebuild stays in use until the new
  one is ready.

  A prebuild is due when:

    * `:changed`: the default branch has changed since the prebuild's
      commit in a file its build depends on (`Foreman.Prebuilds.Inputs`).
      GitHub is only asked once the repo sync has seen a push since the
      prebuild was started. When GitHub can't say what changed, or the
      box didn't report the prebuild's commit, it's built again anyway,
      but no more than every #{@unknown_change_hours} hours.
    * `:nightly`: its last build started before the latest nightly hour
      (`:prebuild_rebuild_hour`, UTC), and that was no more than
      #{@nightly_hours} hours ago. This picks up feature tags and base
      images that moved without a commit.

  On each box, the repo whose last build is oldest goes first. After a
  build fails, its repo waits on that box for the next night.
  """
  def rebuild_due(now \\ DateTime.utc_now()) do
    candidates = in_use()
    run = %{nightly: nightly_start(now), now: now, latest: latest_attempts(candidates)}

    try do
      candidates
      |> Enum.group_by(& &1.box_id)
      |> Enum.flat_map(fn {box_id, prebuilds} -> rebuild_one(box_id, prebuilds, run) end)
    after
      for {{__MODULE__, :compare, _, _} = key, _} <- Process.get(), do: Process.delete(key)
    end
  end

  # The ready prebuild each repo's new environments start from on each box.
  defp in_use do
    from(p in Prebuild,
      join: r in assoc(p, :repo),
      where:
        p.status == "ready" and is_nil(r.removed_at) and not r.archived and
          not is_nil(r.devcontainer_path),
      preload: [repo: r]
    )
    |> Repo.all()
    |> Enum.filter(&is_nil(unused_because(&1.repo, &1)))
    |> Enum.group_by(&{&1.repo_id, &1.box_id})
    |> Enum.map(fn {_pair, ready} ->
      Enum.max_by(ready, &(&1.built_at || &1.inserted_at), DateTime)
    end)
  end

  # The latest attempt for each repo, box, branch and config: one query.
  defp latest_attempts([]), do: %{}

  defp latest_attempts(candidates) do
    repo_ids = candidates |> Enum.map(& &1.repo_id) |> Enum.uniq()

    from(p in Prebuild, where: p.repo_id in ^repo_ids)
    |> Repo.all()
    |> Enum.group_by(&attempt_key/1)
    |> Map.new(fn {key, attempts} -> {key, Enum.max_by(attempts, & &1.inserted_at, DateTime)} end)
  end

  defp attempt_key(p), do: {p.repo_id, p.box_id, p.branch, p.config_path}

  # The box is checked before anything is asked of GitHub. A repo whose
  # build can't be made is passed over for the next; a box that's busy or
  # low on disk ends it.
  defp rebuild_one(box_id, prebuilds, run) do
    with %Boxes.Box{} = box <- Boxes.get_box(box_id),
         :ok <- check_automatic_box(box) do
      prebuilds
      |> Enum.flat_map(fn p ->
        case run.latest[attempt_key(p)] do
          nil -> []
          latest -> [{p, latest}]
        end
      end)
      |> Enum.sort_by(fn {_prebuild, latest} -> latest.inserted_at end, DateTime)
      |> Enum.reduce_while([], fn {prebuild, latest}, [] ->
        case due(prebuild, latest, run) do
          nil -> {:cont, []}
          reason -> start_due(prebuild, latest, box, reason)
        end
      end)
    else
      {:skip, why} ->
        Logger.debug("No automatic prebuilds on box #{box_id}: #{why}")
        []

      _ ->
        []
    end
  end

  defp start_due(prebuild, latest, box, reason) do
    name = prebuild.repo.full_name

    case build_for_system(prebuild.repo, box, reason, seen: {prebuild.id, latest.id}) do
      {:ok, _} ->
        Logger.info("Building the prebuild of #{name} on #{box.name} again (#{reason})")
        {:halt, [{prebuild.repo_id, box.id, reason}]}

      {:skip, why} ->
        Logger.info("Not building the prebuild of #{name} on #{box.name} again: #{why}")
        {:halt, []}

      {:error, why} ->
        Logger.warning(
          "Couldn't build the prebuild of #{name} on #{box.name} again: #{inspect(why)}"
        )

        {:cont, []}
    end
  end

  defp check_automatic_box(box) do
    cond do
      box.placement_state != "active" -> {:skip, "the box is #{box.placement_state}"}
      not Boxes.online?(box.id) -> {:skip, "the box is offline"}
      building_on?(box) -> {:skip, "another prebuild is building on the box"}
      true -> check_automatic_disk(box)
    end
  end

  defp due(prebuild, latest, run) do
    cond do
      latest.status == "building" -> nil
      run.nightly && DateTime.before?(latest.inserted_at, run.nightly) -> :nightly
      # A build since this one failed: wait for the night.
      latest.id != prebuild.id -> nil
      changed?(prebuild, run.now) -> :changed
      true -> nil
    end
  end

  # The latest nightly hour, while it's no more than a few hours ago (past
  # midnight too); nil otherwise.
  defp nightly_start(now) do
    hour = Application.get_env(:foreman, :prebuild_rebuild_hour, 8)
    now = DateTime.shift_zone!(now, "Etc/UTC")
    today = DateTime.new!(DateTime.to_date(now), Time.new!(hour, 0, 0, {0, 6}))
    start = if DateTime.before?(now, today), do: DateTime.add(today, -1, :day), else: today
    if DateTime.diff(now, start, :second) < @nightly_hours * 3600, do: start
  end

  defp changed?(%{repo: repo} = prebuild, now) do
    with pushed when is_binary(pushed) <- repo.devcontainer_pushed_at,
         {:ok, pushed, _} <- DateTime.from_iso8601(pushed),
         true <- DateTime.after?(pushed, prebuild.inserted_at) do
      case inputs_changed(repo, prebuild) do
        :unknown -> DateTime.diff(now, prebuild.inserted_at, :hour) >= @unknown_change_hours
        changed -> changed
      end
    else
      _ -> false
    end
  end

  # GitHub lists 300 changed files at most.
  @max_files 300

  defp inputs_changed(_repo, %{commit_sha: nil}), do: :unknown

  defp inputs_changed(repo, prebuild) do
    case compare(repo, prebuild.commit_sha) do
      # No GitHub to ask: the nightly build covers it.
      {:error, reason} when reason in [:not_configured, :not_installed] ->
        false

      {:error, _reason} ->
        :unknown

      # The branch was rewritten, and the prebuild's commit isn't in it.
      {:ok, %{behind_by: behind}} when behind > 0 ->
        true

      {:ok, %{ahead_by: 0}} ->
        false

      # A build input in the list is enough, even in one GitHub cut short;
      # without one, a list cut short can't say.
      {:ok, %{files: files} = found} when is_list(files) ->
        cond do
          Enum.any?(files, &Inputs.affects_build?(&1, prebuild.config_path)) -> true
          Map.get(found, :file_count, length(files)) >= @max_files -> :unknown
          true -> false
        end

      {:ok, _} ->
        :unknown
    end
  end

  # Asked once per repo and commit in a run, whichever boxes have it.
  defp compare(repo, commit) do
    key = {__MODULE__, :compare, repo.id, commit}

    with nil <- Process.get(key) do
      result = GitHub.compare(repo, commit, repo.default_branch)
      Process.put(key, result)
      result
    end
  end

  # The command is made before anything is recorded, and the prebuild and
  # its operation are recorded together, so nothing that fails on the way
  # leaves a prebuild building with nothing to finish it (which would
  # block every build after it).
  defp start_build(scope, repo, box, automatic) do
    prebuild = %Prebuild{
      id: Ecto.UUID.generate(),
      repo_id: repo.id,
      box_id: box.id,
      branch: repo.default_branch,
      config_path: config_path(repo),
      repos: Repos.token_repos(repo)
    }

    with {:ok, cmd, redact} <- build_command(repo, box, prebuild),
         {:ok, {prebuild, op}} <- reserve_build(scope, repo, box, prebuild, cmd, automatic) do
      Redactions.put_values(op.id, redact)
      send_build(box, prebuild, op, cmd)
    else
      {:error, {:skip, why}} -> {:skip, why}
      other -> other
    end
  end

  # Checked again under the box's lock: another build, an admin's or an
  # automatic one, can have started while the command was made, and the
  # box can have reported less free disk since.
  defp reserve_build(scope, repo, box, prebuild, cmd, automatic) do
    Repo.transact(fn ->
      row = from b in Boxes.Box, where: b.id == ^box.id, select: b.capacity
      capacity = Repo.one!(if Repo.sqlite?(), do: row, else: lock(row, "FOR UPDATE"))

      with :ok <- reserve_check(repo, %{box | capacity: capacity}, automatic) do
        op =
          Operations.create!(%{
            id: cmd.op_id,
            box_id: box.id,
            user_id: Scope.user_id(scope),
            action: "box.prebuild",
            command: "box.prebuild",
            trigger: if(automatic, do: "automatic", else: "request"),
            args: build_args(prebuild, repo, automatic),
            status: "dispatched",
            dispatched_at: DateTime.utc_now()
          })

        {:ok, {Repo.insert!(%{prebuild | op_id: op.id}), op}}
      end
    end)
  end

  defp reserve_check(repo, box, nil) do
    cond do
      building?(repo, box) ->
        {:error, "A prebuild is already building on this box."}

      automatic_building_on?(box) ->
        {:error, "An automatic prebuild is building on this box. Try again once it's done."}

      true ->
        check_disk(box)
    end
  end

  defp reserve_check(repo, box, %{seen: seen}) do
    cond do
      building_on?(box) -> {:error, {:skip, "another prebuild is building on the box"}}
      not still_due?(repo, box, seen) -> {:error, {:skip, "its prebuild changed since"}}
      true -> with {:skip, why} <- check_automatic_disk(box), do: {:error, {:skip, why}}
    end
  end

  # The ready prebuild is still there and nothing was built since.
  defp still_due?(_repo, _box, nil), do: true

  defp still_due?(repo, box, {ready_id, latest_id}) do
    latest =
      Repo.one(
        from p in Prebuild,
          where:
            p.repo_id == ^repo.id and p.box_id == ^box.id and p.branch == ^repo.default_branch and
              p.config_path == ^config_path(repo),
          order_by: [desc: p.inserted_at],
          limit: 1,
          select: p.id
      )

    latest == latest_id and
      Repo.exists?(from p in Prebuild, where: p.id == ^ready_id and p.status == "ready")
  end

  defp build_args(prebuild, repo, nil),
    do: %{"prebuild_id" => prebuild.id, "repo" => repo.full_name}

  defp build_args(prebuild, repo, %{reason: reason}),
    do: Map.put(build_args(prebuild, repo, nil), "reason", Atom.to_string(reason))

  defp check_build(scope, repo, box) do
    cond do
      not Scope.admin?(scope) -> {:error, :unauthorized}
      is_nil(repo.devcontainer_path) -> {:error, "The repo has no devcontainer."}
      building?(repo, box) -> {:error, "A prebuild is already building on this box."}
      not Boxes.online?(box.id) -> {:error, "The box is offline."}
      true -> with :ok <- Boxes.check_vm(box), do: check_disk(box)
    end
  end

  # A box that hasn't said how much disk it has free can still build one
  # by hand; an admin is there to see how it goes.
  defp check_disk(box) do
    free = disk_free_mb(box)

    if free && free < min_free_disk_mb(),
      do:
        {:error,
         "The box has #{div(trunc(free), 1024)} GB of disk free. A prebuild needs at least #{min_free_disk_gb()} GB."},
      else: :ok
  end

  defp check_automatic(repo, box) do
    cond do
      is_nil(repo.devcontainer_path) -> {:skip, "the repo has no devcontainer"}
      box.placement_state != "active" -> {:skip, "the box is #{box.placement_state}"}
      not Boxes.online?(box.id) -> {:skip, "the box is offline"}
      building_on?(box) -> {:skip, "another prebuild is building on the box"}
      Boxes.check_vm(box) != :ok -> {:skip, "the box can't run environments"}
      true -> check_automatic_disk(box)
    end
  end

  defp check_automatic_disk(box) do
    free = disk_free_mb(box)

    cond do
      is_nil(free) ->
        {:skip, "the box hasn't said how much disk it has free"}

      free < min_free_disk_mb() ->
        {:skip,
         "the box has #{div(trunc(free), 1024)} GB of disk free, under #{min_free_disk_gb()} GB"}

      true ->
        :ok
    end
  end

  # The free disk the box last reported. One that couldn't read its disk
  # reports none at all.
  defp disk_free_mb(%{capacity: %{"disk_mb" => total, "disk_free_mb" => free}})
       when is_number(total) and total > 0 and is_number(free),
       do: free

  defp disk_free_mb(_box), do: nil

  defp min_free_disk_gb, do: Application.get_env(:foreman, :prebuild_min_free_disk_gb, 64)
  defp min_free_disk_mb, do: min_free_disk_gb() * 1024

  defp building?(repo, box) do
    Repo.exists?(
      from p in Prebuild,
        where: p.repo_id == ^repo.id and p.box_id == ^box.id and p.status == "building"
    )
  end

  defp building_on?(box),
    do: Repo.exists?(from p in Prebuild, where: p.box_id == ^box.id and p.status == "building")

  defp automatic_building_on?(box) do
    Repo.exists?(
      from p in Prebuild,
        join: o in Operation,
        on: o.id == p.op_id,
        where: p.box_id == ^box.id and p.status == "building" and o.trigger == "automatic"
    )
  end

  # The command, and the values to redact from what the build logs.
  defp build_command(repo, box, prebuild) do
    token = token(repo)
    secrets = if repo.prebuild_secrets, do: Secrets.for_prebuild(repo), else: %{}

    payload =
      %{
        prebuild_id: prebuild.id,
        repo: repo.full_name,
        clone_url: "#{Foreman.Config.git_base_url()}/#{repo.full_name}.git",
        branch: prebuild.branch,
        config_path: prebuild.config_path,
        files: files(token, secrets),
        # What the repo's environments get, less the key: the Foreman
        # feature's layer then matches theirs.
        tailscale: %{enabled: Tailscale.configured?()},
        # And the size of VM they get, so it builds as they would.
        limits: limits(repo)
      }
      |> put_registry_auth(repo.owner)
      |> put_compose_env(box, secrets)

    case Command.new("box.prebuild", payload) do
      {:ok, cmd} ->
        redact = [token | registry_tokens(payload)] ++ Redaction.env_values(secrets)
        {:ok, cmd, Enum.reject(redact, &is_nil/1)}

      {:error, errors} ->
        {:error, "Couldn't make the build's command: #{inspect(errors)}"}
    end
  end

  defp send_build(box, prebuild, op, cmd) do
    case Agents.dispatch(box.id, cmd) do
      :ok ->
        broadcast(prebuild)
        {:ok, prebuild}

      {:error, :offline} ->
        with {:ok, _op, recorded} <-
               Operations.finish(op.id, "error", %{}, "the box is offline", &record_result/1),
             do: after_result(recorded)

        {:error, "The box is offline."}
    end
  end

  # The clone token and, when the repo gives its prebuilds its secrets,
  # secrets.env: hooks read it through the login shell, as they do in an
  # environment.
  defp files(token, secrets) do
    files = if token, do: %{"github-token" => token}, else: %{}

    if secrets == %{},
      do: files,
      else: Map.put(files, "secrets.env", Secrets.render_env_file(secrets))
  end

  # Compose interpolates with these, as it does for an environment. Agents
  # before protocol 10 don't know the field, so they get secrets.env alone.
  defp put_compose_env(payload, _box, secrets) when secrets == %{}, do: payload

  defp put_compose_env(payload, %{protocol_version: v}, secrets) when is_integer(v) and v >= 10 do
    env = Map.reject(secrets, fn {name, _} -> ForemanProtocol.Schema.reserved_env?(name) end)
    Map.put(payload, :compose_env, env)
  end

  defp put_compose_env(payload, _box, _secrets), do: payload

  defp token(repo) do
    case GitHub.prebuild_token(repo) do
      {:ok, token} ->
        token

      {:error, :not_configured} ->
        nil

      {:error, reason} ->
        Logger.warning(
          "couldn't get a token for a prebuild of #{repo.full_name}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp limits(repo) do
    [cpus: repo.cpu_limit, memory_mb: repo.memory_limit_mb]
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Map.new()
  end

  defp put_registry_auth(payload, %{registry_token: token} = owner) when is_binary(token) do
    Map.put(payload, :registry_auth, [
      %{host: owner.registry_host || "ghcr.io", username: owner.registry_username, token: token}
    ])
  end

  defp put_registry_auth(payload, _owner), do: payload

  defp registry_tokens(payload),
    do: payload |> Map.get(:registry_auth, []) |> Enum.map(& &1.token)

  @doc """
  Records a box's result for a prebuild operation, in the transaction that
  finishes it (see `Foreman.Operations.finish/5`). A ready prebuild
  replaces the ones before it for the same repo, box, branch and config.

  Nothing leaves for the box or the repo's page until that transaction has
  committed: this returns what `after_result/1` sends then, or nil. A
  delete sent from inside it could reach the box before its operation is
  there to take the result, and one for a result that's rolled back would
  take a disk the control plane still has as ready.
  """
  def record_result(%Operation{action: "box.prebuild"} = op) do
    case Repo.one(from p in Prebuild, where: p.op_id == ^op.id) do
      nil -> forgotten(op)
      prebuild -> record(prebuild, op)
    end
  end

  def record_result(%Operation{
        action: "box.gc",
        status: "succeeded",
        box_id: box_id,
        user_id: user_id,
        args: %{"check_prebuilds" => _},
        result: %{"orphan_prebuilds" => candidates}
      })
      when is_list(candidates) do
    ids =
      candidates |> Enum.take(256) |> Enum.filter(&ForemanProtocol.Schema.uuid?/1) |> Enum.uniq()

    known =
      Repo.all(from p in Prebuild, where: p.box_id == ^box_id and p.id in ^ids, select: p.id)

    {:prebuilds, [], Enum.map(ids -- known, &delete_command(box_id, &1, user_id))}
  end

  def record_result(_op), do: nil

  @doc "Sends what `record_result/1` left for after its transaction committed."
  def after_result({:prebuilds, changed, deletes}) do
    for {box_id, cmd} <- deletes, do: Agents.dispatch(box_id, cmd)
    Enum.each(changed, &broadcast/1)
    :ok
  end

  def after_result(nil), do: :ok

  defp record(prebuild, %{status: "succeeded"} = op) do
    prebuild =
      prebuild
      |> Ecto.Changeset.change(
        status: "ready",
        error: nil,
        size_mb: size(op.result),
        commit_sha: commit(op.result),
        built_at: DateTime.utc_now()
      )
      |> Repo.update!()

    replaced =
      Repo.all(
        from p in Prebuild,
          where:
            p.repo_id == ^prebuild.repo_id and p.box_id == ^prebuild.box_id and
              p.branch == ^prebuild.branch and p.config_path == ^prebuild.config_path and
              p.status != "building" and p.id != ^prebuild.id
      )

    {:prebuilds, [prebuild | replaced], Enum.map(replaced, &forget(&1, op.user_id))}
  end

  defp record(prebuild, op) do
    prebuild =
      prebuild
      |> Ecto.Changeset.change(status: "failed", error: op.error || "the build failed")
      |> Repo.update!()

    {:prebuilds, [prebuild], []}
  end

  # A build that finished after its prebuild was forgotten (deleted, or
  # replaced after it had been given up on): the disk it made is no one's.
  defp forgotten(%{status: "succeeded", args: %{"prebuild_id" => id}} = op) when is_binary(id),
    do: {:prebuilds, [], [delete_command(op.box_id, id, op.user_id)]}

  defp forgotten(_op), do: nil

  defp size(%{"size_mb" => mb}) when is_integer(mb) and mb >= 0, do: mb
  defp size(_result), do: nil

  defp commit(%{"commit" => sha}) when is_binary(sha) do
    if sha =~ ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, do: sha
  end

  defp commit(_result), do: nil

  @doc """
  Called as a box's agent joins: fails the builds it was sent and doesn't
  have (`in_flight` is what it still has queued or running), lost in a
  restart, rather than leave them building, and holding up the next
  build, until Housekeeping gives up on them hours later. A result that
  turns up after all (a build that finished while the box was away, from
  the agent's outbox) still counts.
  """
  def fail_lost(box_id, in_flight) do
    from(o in Operation,
      where:
        o.box_id == ^box_id and o.action == "box.prebuild" and
          o.status in ["dispatched", "running"] and o.id not in ^in_flight
    )
    |> Repo.all()
    |> Enum.each(fn op ->
      with {:ok, _op, recorded} <-
             Operations.timed_out(
               op,
               "the box's agent restarted during the build",
               &record_result/1
             ),
           do: after_result(recorded)
    end)
  end

  @doc "Takes a prebuild off its box, and forgets it."
  def delete(%Scope{} = scope, %Prebuild{} = prebuild) do
    cond do
      not Scope.admin?(scope) ->
        {:error, :unauthorized}

      prebuild.status == "building" ->
        {:error, "It's still building; delete it once it's done."}

      not Boxes.online?(prebuild.box_id) ->
        {:error, "The box is offline."}

      true ->
        {:ok, delete} = Repo.transact(fn -> {:ok, forget(prebuild, Scope.user_id(scope))} end)
        after_result({:prebuilds, [prebuild], [delete]})
    end
  end

  # The record goes now, and the box is told to delete its copy once that's
  # committed. A box that misses the delete keeps the disk until it's next
  # pruned, which confirms unclaimed disks against the current records
  # (`Foreman.Agents.run_box_command/3`); nothing starts from a prebuild the
  # control plane doesn't name.
  defp forget(prebuild, user_id) do
    Repo.delete!(prebuild)
    delete_command(prebuild.box_id, prebuild.id, user_id)
  end

  defp delete_command(box_id, prebuild_id, user_id) do
    {:ok, cmd} = Command.new("box.prebuild.delete", %{prebuild_id: prebuild_id})

    Operations.create!(%{
      id: cmd.op_id,
      box_id: box_id,
      user_id: user_id,
      action: "box.prebuild.delete",
      command: "box.prebuild.delete",
      args: %{"prebuild_id" => prebuild_id},
      status: "dispatched",
      dispatched_at: DateTime.utc_now()
    })

    {box_id, cmd}
  end

  defp config_path(repo), do: repo.devcontainer_path || @default_config
end
