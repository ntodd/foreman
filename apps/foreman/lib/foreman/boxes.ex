defmodule Foreman.Boxes do
  @moduledoc """
  Boxes and their agents: enrollment with single-use join tokens, the
  public keys agents sign their connects with, and online status.

  An admin creates a join token for a named box (owned by a user). The
  agent generates its own keypair and enrolls with the token, which is
  then spent; only the public key is stored. Revoking a box deletes the
  key and drops its socket immediately.
  """
  import Ecto.Query

  alias Foreman.Boxes.{Box, Flatcar, JoinToken}
  alias Foreman.{Audit, Repo, Scope}

  @token_ttl 3600

  def list_boxes(%Scope{} = scope) do
    query = from b in Box, where: is_nil(b.revoked_at), order_by: b.name, preload: :owner_user

    if Scope.admin?(scope),
      do: Repo.all(query),
      else: query |> Repo.all() |> Enum.filter(&Box.usable_by?(&1, scope.user))
  end

  @doc "Boxes `scope`'s user may place environments on."
  def usable_boxes(%Scope{user: user} = scope) do
    scope |> list_boxes() |> Enum.filter(&Box.usable_by?(&1, user))
  end

  @doc """
  The boxes a VM can move between with its memory (protocol 11) have the
  same CPU model and feature flags, kernel, guest image, address pool and
  agent release: a VM keeps the CPU features it booted with, its snapshot
  only resumes under the release that took it, and its address comes from
  the pool. Nil for a box that hasn't said.
  """
  def move_group(%Box{move: %{"cpu" => _} = move, agent_version: agent}) do
    key = [agent | Enum.map(~w(cpu cpu_flags kernel guest pool agent_disk), &move[&1])]
    if Enum.all?(key, &is_binary/1), do: :erlang.phash2(key, 4_294_967_296)
  end

  def move_group(%Box{}), do: nil

  @doc "The other boxes in the box's move group: a VM moves between them with its memory."
  def move_peers(%Box{} = box) do
    case move_group(box) do
      nil ->
        []

      group ->
        from(b in Box, where: is_nil(b.revoked_at) and b.id != ^box.id, order_by: b.name)
        |> Repo.all()
        |> Enum.filter(&(move_group(&1) == group))
    end
  end

  @doc "Where environments moving to the box come in (`address:port`), or nil."
  def move_address(%Box{move: %{"address" => address, "port" => port}})
      when is_binary(address) and is_integer(port),
      do: "#{address}:#{port}"

  def move_address(%Box{}), do: nil

  @doc """
  How an environment can move from one box to another: `:live` (with its
  memory, when they're in the same move group), `:cold` (its disks alone,
  booting afresh), or nil when the box it'd go to takes no moves.
  """
  def move_kind(%Box{} = from, %Box{} = to) do
    cond do
      is_nil(move_address(to)) -> nil
      move_group(from) != nil and move_group(from) == move_group(to) -> :live
      true -> :cold
    end
  end

  @doc "Boxes that take environments moved off other boxes, whoever's they are."
  def move_targets do
    Repo.all(
      from b in Box,
        where: is_nil(b.revoked_at) and b.accepts_moves,
        order_by: b.name,
        preload: :owner_user
    )
  end

  def get_box!(id), do: Box |> Repo.get!(id) |> Repo.preload(:owner_user)
  def get_box(id), do: Repo.get(Box, id)

  def get_visible_box!(%Scope{} = scope, id) do
    box = get_box!(id)

    if Scope.admin?(scope) or Box.usable_by?(box, scope.user),
      do: box,
      else: raise(Ecto.NoResultsError, queryable: Box)
  end

  # -- enrollment ----------------------------------------------------------------

  @doc """
  Creates a join token for a box. Returns the raw token, which is shown
  once; only its hash is stored.
  """
  def create_join_token(%Scope{} = scope, attrs) do
    changeset =
      {%{}, %{box_name: :string, owner_user_id: :binary_id, tailscale_auth_key: :string}}
      |> Ecto.Changeset.cast(attrs, [:box_name, :owner_user_id, :tailscale_auth_key])
      |> Ecto.Changeset.validate_required([:box_name])
      |> Ecto.Changeset.validate_format(:box_name, ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/,
        message: "must be lowercase letters, digits and dashes"
      )
      |> Ecto.Changeset.validate_format(:tailscale_auth_key, ~r/\Atskey-[A-Za-z0-9_-]+\z/,
        message: "must be a Tailscale auth key (tskey-...)"
      )

    cond do
      not Scope.admin?(scope) ->
        {:error, :unauthorized}

      not changeset.valid? ->
        {:error, %{changeset | action: :insert}}

      Repo.exists?(
        from b in Box,
          where:
            b.name == ^Ecto.Changeset.get_field(changeset, :box_name) and not is_nil(b.revoked_at)
      ) ->
        changeset =
          Ecto.Changeset.add_error(changeset, :box_name, "has been revoked; choose a new name")

        {:error, %{changeset | action: :insert}}

      true ->
        data = Ecto.Changeset.apply_changes(changeset)
        raw = "fj_" <> (32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

        Repo.insert!(%JoinToken{
          token_hash: hash(raw),
          box_name: data.box_name,
          owner_user_id: data[:owner_user_id] || scope.user.id,
          created_by_id: scope.user.id,
          tailscale_auth_key: data[:tailscale_auth_key],
          expires_at: DateTime.add(DateTime.utc_now(), @token_ttl)
        })

        Audit.log(scope, "box.join_token", {"Box", data.box_name})
        {:ok, raw}
    end
  end

  @doc """
  Enrolls an agent: spends the join token and records the agent's public
  key. Re-enrolling an existing box name replaces its key.
  """
  def enroll(raw_token, attrs) when is_binary(raw_token) do
    with {:ok, {box, changed?}} <- Repo.transact(fn -> enroll_box(raw_token, attrs) end) do
      if changed?, do: disconnect(box)
      {:ok, box}
    end
  end

  def enroll(_, _), do: {:error, :invalid_token}

  defp enroll_box(raw_token, attrs) do
    with %JoinToken{} = token <- enrollment_token(raw_token),
         now = DateTime.utc_now(),
         :gt <- DateTime.compare(token.expires_at, now),
         {:ok, public_key} <- decode_key(attrs["public_key"]) do
      spend_or_receipt(token, public_key, attrs, now)
    else
      {:error, :bad_key} -> {:error, :bad_key}
      _ -> {:error, :invalid_token}
    end
  end

  defp spend_or_receipt(%JoinToken{used_at: nil} = token, public_key, attrs, now) do
    with {:ok, box} <- upsert_enrolled_box(token, public_key, attrs) do
      token
      |> Ecto.Changeset.change(
        used_at: now,
        box_id: box.id,
        enrollment_key_hash: hash(public_key),
        tailscale_auth_key: nil
      )
      |> Repo.update!()

      Audit.log(nil, "box.enroll", box, %{"hostname" => attrs["hostname"]})
      {:ok, {box, true}}
    end
  end

  # A lost reply can be recovered, but a receipt never changes the key, reactivates
  # a revoked box, or disconnects an already running agent.
  defp spend_or_receipt(token, public_key, _attrs, _now) do
    with true <- token.enrollment_key_hash == hash(public_key),
         %Box{revoked_at: nil, public_key: ^public_key} = box <- Repo.get(Box, token.box_id) do
      {:ok, {box, false}}
    else
      _ -> {:error, :invalid_token}
    end
  end

  @doc """
  The first-boot config (Ignition) for a Flatcar box that enrolls with
  `raw_token`, for `params["arch"]` (amd64 or arm64), with
  `params["ssh_keys"]` (a list, or one per line) for the core user, and
  the name the box will have. See `Foreman.Boxes.Flatcar`.

  The box joins the tailnet with a key of its own: the one pasted when
  the token was made, or one the control plane's Tailscale OAuth client
  mints for the token the first time it's asked (tagged
  `Foreman.Tailscale.box_tags/0`), and keeps for later asks. Without
  either, the box has to reach the control plane some other way.
  """
  def flatcar_ignition(raw_token, params) do
    with true <- params["arch"] in Flatcar.arches() || {:error, :bad_arch},
         %JoinToken{} = token <- valid_join_token(raw_token) || {:error, :invalid_token},
         {:ok, key} <- box_tailscale_key(token),
         {:ok, config} <-
           Flatcar.ignition(%{
             url: Foreman.Config.base_url(),
             join_token: raw_token,
             name: token.box_name,
             arch: params["arch"],
             tailscale_auth_key: key,
             ssh_keys: ssh_keys(params["ssh_keys"])
           }) do
      {:ok, config, token.box_name}
    end
  end

  # SQLite starts an immediate transaction; PostgreSQL needs a row lock to
  # serialize the spend with other enrollments for this token.
  defp enrollment_token(raw) do
    query = from t in JoinToken, where: t.token_hash == ^hash(raw)
    Repo.one(if Repo.sqlite?(), do: query, else: lock(query, "FOR UPDATE"))
  end

  defp valid_join_token(raw) when is_binary(raw) do
    now = DateTime.utc_now()

    case Repo.get_by(JoinToken, token_hash: hash(raw)) do
      %JoinToken{used_at: nil} = token ->
        if DateTime.compare(token.expires_at, now) == :gt, do: token

      _ ->
        nil
    end
  end

  defp valid_join_token(_), do: nil

  defp box_tailscale_key(%JoinToken{tailscale_auth_key: key}) when is_binary(key), do: {:ok, key}

  defp box_tailscale_key(token) do
    if Foreman.Tailscale.configured?(), do: mint_box_key(token), else: {:ok, nil}
  end

  # Minted outside a transaction (it's a call to Tailscale), then kept
  # only if no other request stored one first: the token's key is the
  # first one stored, and a key minted by a request that lost the race
  # expires unused.
  defp mint_box_key(token) do
    expiry = max(DateTime.diff(token.expires_at, DateTime.utc_now()), 600)

    case Foreman.Tailscale.create_box_auth_key(token.box_name, expiry) do
      {:ok, %{key: key}} ->
        now = DateTime.utc_now()

        live =
          from(t in JoinToken,
            where: t.id == ^token.id and is_nil(t.used_at) and t.expires_at > ^now
          )

        live
        |> where([t], is_nil(t.tailscale_auth_key))
        |> Repo.update_all(set: [tailscale_auth_key: key])

        case Repo.one(select(live, [t], t.tailscale_auth_key)) do
          nil -> {:error, :invalid_token}
          stored -> {:ok, stored}
        end

      {:error, reason} ->
        {:error, {:tailscale, reason}}
    end
  end

  defp ssh_keys(keys) when is_list(keys),
    do: Enum.reject(keys, &(not is_binary(&1) or String.trim(&1) == ""))

  defp ssh_keys(keys) when is_binary(keys), do: keys |> String.split(~r/\R/) |> ssh_keys()
  defp ssh_keys(_), do: []

  defp upsert_enrolled_box(token, public_key, attrs) do
    box = Repo.get_by(Box, name: token.box_name) || %Box{name: token.box_name}

    if box.revoked_at do
      {:error, :revoked}
    else
      box
      |> Ecto.Changeset.change(
        public_key: public_key,
        owner_user_id: box.owner_user_id || token.owner_user_id,
        hostname: attrs["hostname"],
        os: attrs["os"],
        arch: attrs["arch"],
        agent_version: attrs["agent_version"]
      )
      |> Box.validate_name()
      |> Repo.insert_or_update()
    end
  end

  defp decode_key(key) when is_binary(key) do
    case Base.decode64(key) do
      {:ok, raw} when byte_size(raw) == 32 -> {:ok, raw}
      _ -> {:error, :bad_key}
    end
  end

  defp decode_key(_), do: {:error, :bad_key}

  defp hash(raw), do: :crypto.hash(:sha256, raw)

  @doc "The public key an agent's connect headers must verify against."
  def public_key(agent_id) do
    with {:ok, ^agent_id} <- Ecto.UUID.cast(agent_id),
         %Box{revoked_at: nil, public_key: key} when is_binary(key) <- Repo.get(Box, agent_id) do
      {:ok, key}
    else
      _ -> :error
    end
  end

  # -- agent presence ------------------------------------------------------------

  def online?(box_id), do: Registry.lookup(Foreman.Registry, {:agent, box_id}) != []

  def agent_joined(%Box{} = box, join) do
    last_seen = box.last_seen_at

    box =
      box
      |> Ecto.Changeset.change(
        agent_version: join.agent_version,
        protocol_version: join.protocol_version,
        feature_version: feature_version(join),
        hostname: join.hostname,
        os: join.os,
        arch: join.arch,
        firewall: Map.get(join, :firewall),
        firewall_block_lan: Map.get(join, :firewall_block_lan),
        firewall_default_bridge: Map.get(join, :firewall_default_bridge),
        vm: vm_report(Map.get(join, :vm)),
        move: vm_report(Map.get(join, :move)),
        last_seen_at: DateTime.utc_now()
      )
      |> Repo.update!()

    broadcast(box, :online)
    Foreman.Activity.box_joined(box, last_seen)
    box
  end

  defp vm_report(nil), do: nil
  defp vm_report(vm), do: Map.new(vm, fn {k, v} -> {to_string(k), v} end)

  @doc """
  Records an agent refused at join for its protocol, so the box's page can
  say why it's offline: an agent from before environment VMs needs the
  install script run again.
  """
  def agent_refused(%Box{} = box, join) do
    box =
      box
      |> Ecto.Changeset.change(
        agent_version: join.agent_version,
        protocol_version: join.protocol_version
      )
      |> Repo.update!()

    broadcast(box, :updated)
    box
  end

  @doc """
  Why a box can't run environments, or nil when it can (or hasn't said):
  `{:agent, version}` for an agent that predates environment VMs, which
  Foreman refuses until the install script runs again, or `{:vm, reason}`
  for one that reported it can't run them.
  """
  def vm_problem(%Box{protocol_version: v, agent_version: agent})
      when is_integer(v) and v < 6,
      do: {:agent, agent}

  def vm_problem(%Box{vm: %{"ready" => false} = vm}),
    do: {:vm, vm["reason"] || "it can't run VMs"}

  def vm_problem(%Box{}), do: nil

  @doc "`:ok` when the box can run environment VMs, or what to tell someone when it can't."
  def check_vm(%Box{} = box) do
    case vm_problem(box) do
      nil ->
        :ok

      {:agent, _} ->
        {:error,
         "#{box.name}'s agent predates environment VMs; run the install script on it again"}

      {:vm, reason} ->
        {:error, "#{box.name} can't run environments: #{reason}"}
    end
  end

  @doc "Records the box firewall an agent reports between joins."
  def record_firewall(box_id, firewall) do
    if box = get_box(box_id) do
      box =
        box
        |> Ecto.Changeset.change(
          firewall: firewall.firewall,
          firewall_block_lan: Map.get(firewall, :firewall_block_lan),
          firewall_default_bridge: Map.get(firewall, :firewall_default_bridge)
        )
        |> Repo.update!()

      broadcast(box, :updated)
    end

    :ok
  end

  @doc """
  Records whether a box needs a reboot, as its agent reports it after
  every join and when it changes. A box that starts needing one is news
  (`Foreman.Activity.box_reboot_required/1`); the same report again isn't.

  Agents on protocol 5 also say whether they can reboot the box
  (`box.restart`) and which boot they're on. A box back on another boot
  than a reboot was sent for has rebooted, whether or not the agent's
  answer got through first, so that operation is done.
  """
  def record_reboot(box_id, reboot) do
    if box = get_box(box_id) do
      newly? = reboot.required and box.reboot_required != true
      boot_id = Map.get(reboot, :boot_id)

      box =
        box
        |> Ecto.Changeset.change(
          reboot_required: reboot.required,
          reboot_packages: reboot.packages,
          livepatch: Map.get(reboot, :livepatch, false),
          can_restart: Map.get(reboot, :can_restart, false),
          boot_id: boot_id
        )
        |> Repo.update!()

      if boot_id do
        finish_restarts(box.id, boot_id)
        Foreman.Boxes.Reboots.booted(box.id, boot_id)
      end

      broadcast(box, :updated)
      if newly?, do: Foreman.Activity.box_reboot_required(box)
    end

    :ok
  end

  defp finish_restarts(box_id, boot_id) do
    for %{action: "box.restart", args: %{"boot_id" => sent_for}} = op <-
          Foreman.Operations.active_for_box(box_id),
        sent_for != boot_id do
      Foreman.Operations.mark(op, "succeeded",
        result: %{"rebooted" => true},
        finished_at: DateTime.utc_now()
      )
    end
  end

  @doc """
  `:required` when a box's agent reports the reboot flag, else nil (nil
  too for an agent that doesn't report it). A livepatch doesn't change
  that: an applied one doesn't say the pending kernel's fixes are in, and
  Livepatch clients that check coverage remove the flag themselves.
  """
  def reboot_needed(%Box{reboot_required: true}), do: :required
  def reboot_needed(%Box{}), do: nil

  @doc """
  What's wrong with a box's firewall, which keeps the code in its
  environments (and its image builds) from reaching the tailnet as the
  box: `:missing` (not loaded), `:outdated` (older rules than its agent
  ships), `:default_bridge` (loaded, but builds aren't covered), or nil.
  Nil too for an agent that doesn't report it.
  """
  def firewall_problem(%Box{firewall: "missing"}), do: :missing
  def firewall_problem(%Box{firewall: "outdated"}), do: :outdated

  def firewall_problem(%Box{firewall: "active", firewall_default_bridge: "reaches_tailnet"}),
    do: :default_bridge

  def firewall_problem(%Box{}), do: nil

  @doc """
  The install command that sets the box up again (its firewall, the VM
  helper) without changing it: running the script without the box's
  `--default-bridge-reaches-tailnet` would reset that. The script
  remembers `--allow-lan` itself. A box that never passed it, and could
  reach its LAN because that was the default, has it blocked.
  """
  def reinstall_command(%Box{} = box) do
    bridge =
      if box.firewall_default_bridge == "reaches_tailnet",
        do: ["--default-bridge-reaches-tailnet"],
        else: []

    base = "curl -fsSL #{Foreman.Config.base_url()}/agent/install.sh | sudo sh"

    case bridge do
      [] -> base
      flags -> Enum.join([base, "-s", "--" | flags], " ")
    end
  end

  def agent_left(box_id) do
    if box = get_box(box_id) do
      box = box |> Ecto.Changeset.change(last_seen_at: DateTime.utc_now()) |> Repo.update!()
      broadcast(box, :offline)
      Foreman.Jobs.BoxOfflineNotice.enqueue(box)
    end

    :ok
  end

  def record_capacity(box_id, capacity) do
    from(b in Box, where: b.id == ^box_id)
    |> Repo.update_all(set: [capacity: stringify(capacity), last_seen_at: DateTime.utc_now()])

    Phoenix.PubSub.broadcast(Foreman.PubSub, "boxes", {:box_stats, box_id})
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  # -- settings ------------------------------------------------------------------

  def update_box(%Scope{} = scope, %Box{} = box, attrs) do
    with :ok <- authorize_admin(scope),
         {:ok, updated} <- box |> settings_changeset(normalize(attrs)) |> Repo.update() do
      Audit.log(scope, "box.update", updated)
      broadcast(updated, :updated)

      if updated.desired_agent_version != box.desired_agent_version and online?(updated.id),
        do: Foreman.Agents.Releases.maybe_update(updated)

      {:ok, updated}
    end
  end

  @doc """
  Sends a box the agent version that failed on it again. After two
  failures in a row a version isn't sent by itself any more.
  """
  def retry_agent_update(%Scope{} = scope, %Box{} = box) do
    with :ok <- authorize_admin(scope),
         {:ok, updated} <-
           box |> Ecto.Changeset.change(failed_agent_version: nil) |> Repo.update() do
      Foreman.Agents.Releases.forget_failures(updated)
      Audit.log(scope, "box.retry_agent_update", updated, %{version: box.failed_agent_version})
      broadcast(updated, :updated)
      if online?(updated.id), do: Foreman.Agents.Releases.maybe_update(updated)
      {:ok, updated}
    end
  end

  # Picking another version clears one that failed. A pin has to be a
  # release the box can get: a box pinned to anything else never updates.
  defp settings_changeset(box, attrs) do
    changeset = Box.settings_changeset(box, attrs)

    case Ecto.Changeset.fetch_change(changeset, :desired_agent_version) do
      {:ok, version} ->
        changeset
        |> Ecto.Changeset.put_change(:failed_agent_version, nil)
        |> validate_pin(version, box.arch)

      :error ->
        changeset
    end
  end

  defp validate_pin(changeset, version, arch) when is_binary(version) and is_binary(arch) do
    if Foreman.Agents.Releases.get(version, arch),
      do: changeset,
      else:
        Ecto.Changeset.add_error(
          changeset,
          :desired_agent_version,
          "no release #{version} for #{arch}"
        )
  end

  defp validate_pin(changeset, _version, _arch), do: changeset

  defp normalize(attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    case attrs["shared_user_ids"] do
      ids when is_list(ids) -> Map.put(attrs, "shared_user_ids", Enum.reject(ids, &(&1 == "")))
      _ -> attrs
    end
  end

  def change_box(%Box{} = box, attrs \\ %{}), do: Box.settings_changeset(box, attrs)

  @doc """
  Cordons a box: no new environment goes on it, by Auto or because it's
  preferred (one that prefers it goes elsewhere, away), until it's
  uncordoned. What's on it carries on and can be started and stopped.
  """
  def cordon(%Scope{} = scope, %Box{} = box), do: set_placement_state(scope, box, "cordoned")

  @doc "Lets a cordoned box take new environments again."
  def uncordon(%Scope{} = scope, %Box{} = box) do
    with {:ok, box} <- set_placement_state(scope, box, "active") do
      Foreman.Moves.return_home(box.id)
      {:ok, box}
    end
  end

  @doc "Whether a box takes no new environments (cordoned or draining)."
  def cordoned?(%Box{placement_state: state}), do: state in ["cordoned", "draining"]

  defp set_placement_state(scope, box, state) do
    with :ok <- authorize_admin(scope) do
      box = box |> Ecto.Changeset.change(placement_state: state) |> Repo.update!()
      Audit.log(scope, "box.#{if state == "active", do: "uncordon", else: "cordon"}", box)
      broadcast(box, :updated)
      {:ok, box}
    end
  end

  @doc "Revokes a box: its key is deleted and its socket dropped. Its environments stay in the database."
  def revoke(%Scope{} = scope, %Box{} = box) do
    with :ok <- authorize_admin(scope) do
      box =
        box
        |> Ecto.Changeset.change(revoked_at: DateTime.utc_now(), public_key: nil)
        |> Repo.update!()

      disconnect(box)
      Audit.log(scope, "box.revoke", box)
      broadcast(box, :revoked)
      {:ok, box}
    end
  end

  # Drops the agent's socket (the agent socket's id is agent_socket:<box_id>).
  defp disconnect(%Box{id: id}),
    do: Phoenix.Channel.Server.broadcast(Foreman.PubSub, "agent_socket:#{id}", "disconnect", %{})

  # The protocol takes versions Version can't compare ("1.01.0").
  defp feature_version(join) do
    with v when is_binary(v) <- Map.get(join, :feature_version),
         {:ok, _} <- Version.parse(v),
         do: v,
         else: (_ -> nil)
  end

  defp broadcast(box, event),
    do: Phoenix.PubSub.broadcast(Foreman.PubSub, "boxes", {:box, event, box.id})

  defp authorize_admin(scope), do: if(Scope.admin?(scope), do: :ok, else: {:error, :unauthorized})
end
