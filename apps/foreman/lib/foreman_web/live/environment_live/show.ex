defmodule ForemanWeb.EnvironmentLive.Show do
  @moduledoc """
  One environment: how to connect and the ports listening in it, its
  state and actions, what's wrong when it's partly running, the
  restart-now-or-later choice after a secrets change, its operations
  with live logs, its own secrets, and a destroy that checks git first.

  Secrets have a tab of their own (`?tab=secrets`), so a long list of
  them doesn't push the live log down the overview.
  """
  use ForemanWeb, :live_view

  import ForemanWeb.ForemanComponents

  alias Foreman.{Boxes, Capacity, Containers, Environments, Moves, Operations, Placement, Ports}
  alias ForemanWeb.EnvironmentConnection

  alias Foreman.Environments.Environment

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    env = Environments.get_environment!(socket.assigns.current_scope, id)

    if connected?(socket) do
      Environments.subscribe(env.id)
      Phoenix.PubSub.subscribe(Foreman.PubSub, "boxes")
    end

    {:ok,
     socket
     |> assign(:env, env)
     |> assign(:start_warning, nil)
     |> assign(:page_title, env.slug)
     |> assign(:selected_op, nil)
     |> assign(:log, "")
     |> assign(:log_cursor, 0)
     |> assign(:destroy_check, nil)
     |> assign(:later, false)
     |> assign(:sync, nil)
     |> assign(:sync_op, nil)
     |> assign(:connect, nil)
     |> assign(:loaded_state, nil)
     |> assign(:limits_form, nil)
     |> assign(:limits_warning, nil)
     |> assign(:move_dialog, nil)
     |> assign(:tab, :overview)
     |> assign(:all_changes, false)
     |> assign_secret_count()
     |> load()
     |> check_branch()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] == "secrets", do: :secrets, else: :overview

    title =
      if tab == :secrets,
        do: "Secrets · #{socket.assigns.env.slug}",
        else: socket.assigns.env.slug

    {:noreply, assign(socket, tab: tab, page_title: title)}
  end

  # The count on the Secrets tab: the environment's own secrets.
  defp assign_secret_count(socket) do
    %{current_scope: scope, env: env} = socket.assigns

    count =
      case Foreman.Secrets.list_secrets(scope, "environment", env) do
        {:ok, secrets} -> length(secrets)
        {:error, _} -> nil
      end

    assign(socket, :secret_count, count)
  end

  # The page's own git status checks aren't activity anyone asked for.
  @unlisted ~w(git_status)

  defp load(socket) do
    env = Environments.get_environment!(socket.assigns.current_scope, socket.assigns.env.id)
    all_ops = Operations.list_for_environment(env.id, 15)
    ops = Operations.list_for_environment(env.id, 15, except: @unlisted)
    previous = socket.assigns.loaded_state

    socket
    |> assign(:env, env)
    |> assign(:move, active_move(env))
    |> assign(:loaded_state, env.observed_state)
    |> assign(:ops, ops)
    |> assign(:lifecycle, Map.get(Environments.active_lifecycles([env.id]), env.id, []))
    # A check that's holding up a Stop has to be cancellable too.
    |> assign(:in_progress, in_progress(all_ops))
    |> assign(:online, Boxes.online?(env.box_id))
    |> assign(:feature_update, Environments.feature_update(env))
    |> assign(:provisioned, Capacity.provisioned(env, env.repo))
    |> assign(:usage, Foreman.Capacity.Tracker.latest_usage(env.id))
    |> assign(:ports, Ports.for_environment(env.id))
    |> assign(:containers, Containers.for_environment(env.id))
    |> select_default_op()
    |> then(&if(came_up?(previous, env), do: check_branch(&1), else: &1))
  end

  defp came_up?(previous, env),
    do: previous not in [nil, "running"] and env.observed_state == "running"

  # Compares the clone with its branch on GitHub: the agent reports the
  # clone's HEAD, and branch_sync asks GitHub.
  defp check_branch(socket) do
    %{env: env, online: online, current_scope: scope} = socket.assigns

    with true <- connected?(socket) and online and env.observed_state == "running",
         true <- Foreman.GitHub.configured?(),
         {:ok, op} <- Environments.check_branch(scope, env) do
      Operations.subscribe(op.id)
      assign(socket, :sync_op, op.id)
    else
      _ -> socket
    end
  end

  # Follows the newest operation unless the reader picked one.
  defp select_default_op(%{assigns: %{selected_op: nil, ops: [op | _]}} = socket),
    do: watch_op(socket, op.id)

  defp select_default_op(socket), do: socket

  # The operation a Cancel button stops: the one on the box if there is
  # one, otherwise the next queued. `ops` is newest first.
  defp in_progress(ops) do
    Enum.find(ops, &(&1.status in ~w(dispatched running))) ||
      ops |> Enum.reverse() |> Enum.find(&(&1.status == "queued"))
  end

  defp watch_op(socket, op_id) do
    if connected?(socket) do
      if previous = socket.assigns.selected_op,
        do: Phoenix.PubSub.unsubscribe(Foreman.PubSub, "operation:" <> previous)

      Operations.subscribe(op_id)
    end

    {log, cursor} = Foreman.Operations.LogBuffer.snapshot(op_id)
    assign(socket, selected_op: op_id, log: trim_log(log), log_cursor: cursor)
  end

  # -- events ------------------------------------------------------------------

  defp perform_action(socket, action, confirmed?) do
    %{current_scope: scope, env: env} = socket.assigns
    socket = assign(socket, :start_warning, nil)

    case run_action(action, scope, env, confirmed?) do
      {:confirm, message} ->
        {:noreply,
         assign(socket, :start_warning, %{slug: env.slug, message: message, action: action})}

      {:ok, op} ->
        {:noreply, socket |> load() |> watch_op(op.id)}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  defp run_action("start", scope, env, confirmed?), do: Environments.start(scope, env, confirmed?)
  defp run_action("retry", scope, env, confirmed?), do: Environments.retry(scope, env, confirmed?)
  defp run_action("stop", scope, env, _), do: Environments.stop(scope, env)
  defp run_action("suspend", scope, env, _), do: Environments.suspend(scope, env)

  defp run_action("rebuild", scope, env, confirmed?),
    do: Environments.rebuild(scope, env, confirmed?)

  defp run_action("pull_rebuild", scope, env, confirmed?),
    do: Environments.pull_rebuild(scope, env, confirmed?)

  defp run_action("restart_affected", scope, env, _),
    do: Environments.restart(scope, env, :affected)

  defp run_action("restart_all", scope, env, _), do: Environments.restart(scope, env, :all)
  defp run_action("logs", scope, env, _), do: Environments.logs(scope, env)
  defp run_action(_, _scope, _env, _), do: {:error, "That isn't something an environment can do."}

  defp active_move(env) do
    case Moves.active(env.id) do
      nil -> nil
      move -> Foreman.Repo.preload(move, :to_box)
    end
  end

  defp move_error(:unauthorized), do: "You can't move that environment."
  defp move_error(message) when is_binary(message), do: message

  # The boxes it could move to, each with how it would move or why it can't.
  defp move_options(env) do
    limits = %{cpu_limit: env.cpu_limit, memory_limit_mb: env.memory_limit_mb}

    env.user
    |> Placement.rank(env.repo, limits, env.branch,
      for: :move,
      except: [env.box_id],
      moves_from: env.box
    )
    |> Enum.map(fn {box, verdict, _info} -> {box, move_how(env, box, verdict)} end)
  end

  defp move_how(_env, _box, {:no, why}), do: {:no, "Can't: it #{why}."}

  defp move_how(env, box, :ok) do
    {kind, why} = Moves.kind(env, box)

    case {env.observed_state, kind} do
      {"stopped", _} ->
        {:ok, "Moves its disks."}

      {"suspended", :live} ->
        {:ok, "Keeps its saved memory."}

      {"suspended", _} ->
        {:ok, because("Leaves its saved memory behind, so it arrives stopped.", why)}

      {"running", :live} ->
        {:ok, "Keeps running. It pauses for a few seconds while it switches boxes."}

      {state, _} when state in ["running", "partial"] ->
        {:ok, because("Stops, moves, then starts again there.", why)}

      {state, _} ->
        {:no, "Can't now: it's #{state}. It has to be running, stopped or suspended."}
    end
  end

  defp because(how, nil), do: how
  defp because(how, why), do: how <> " " <> why

  @impl true
  def handle_event("dismiss_start", _, socket),
    do: {:noreply, assign(socket, :start_warning, nil)}

  def handle_event("confirm_start", _, %{assigns: %{start_warning: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("confirm_start", _, socket),
    do: perform_action(socket, socket.assigns.start_warning.action, true)

  def handle_event("action", %{"do" => action}, socket), do: perform_action(socket, action, false)

  def handle_event("move_dialog", _params, socket),
    do:
      {:noreply,
       assign(socket, :move_dialog, %{options: move_options(socket.assigns.env), prefer: false})}

  def handle_event("close_move", _params, socket),
    do: {:noreply, assign(socket, :move_dialog, nil)}

  def handle_event("move_prefer", params, socket) do
    prefer = get_in(params, ["move", "prefer"]) == "true"
    {:noreply, update(socket, :move_dialog, &(&1 && %{&1 | prefer: prefer}))}
  end

  def handle_event("move", %{"box" => box_id}, socket) do
    %{env: env, current_scope: scope, move_dialog: dialog} = socket.assigns
    box = Boxes.get_box!(box_id)
    prefer = (dialog || %{})[:prefer] || false

    case Moves.start(scope, env, box, prefer: prefer) do
      {:ok, _move} ->
        {:noreply,
         socket
         |> assign(:move_dialog, nil)
         |> put_flash(:info, "Moving #{env.slug} to #{box.name}.")
         |> load()}

      {:error, reason} ->
        {:noreply, socket |> assign(:move_dialog, nil) |> put_flash(:error, move_error(reason))}
    end
  end

  def handle_event("move_back", _params, socket) do
    %{env: env, current_scope: scope} = socket.assigns

    case Moves.move_back(scope, env) do
      {:ok, _move} ->
        {:noreply,
         socket
         |> put_flash(:info, "Moving #{env.slug} back to #{env.preferred_box.name}.")
         |> load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, move_error(reason))}
    end
  end

  def handle_event("later", _params, socket), do: {:noreply, assign(socket, :later, true)}

  def handle_event("toggle_changes", _params, socket),
    do: {:noreply, update(socket, :all_changes, &(not &1))}

  # Only a service the box reported: the name comes from the client.
  def handle_event("service_logs", %{"service" => service}, socket) do
    %{current_scope: scope, env: env, containers: report} = socket.assigns

    if report && Enum.any?(report.containers, &(&1.service == service)) do
      case Environments.logs(scope, env, service) do
        {:ok, op} -> {:noreply, socket |> load() |> watch_op(op.id)}
        {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_limits", _params, socket) do
    env = socket.assigns.env
    gib = env.memory_limit_mb && env.memory_limit_mb / 1024
    form = Environment.limits_changeset(env, %{"memory_limit_gib" => gib})
    {:noreply, assign(socket, limits_form: to_form(form, as: :limits), limits_warning: nil)}
  end

  def handle_event("cancel_limits", _params, socket),
    do: {:noreply, assign(socket, limits_form: nil, limits_warning: nil)}

  def handle_event("validate_limits", %{"limits" => attrs}, socket) do
    changeset = Environment.limits_changeset(socket.assigns.env, attrs)
    form = to_form(changeset, as: :limits, action: :validate)
    {:noreply, assign(socket, limits_form: form, limits_warning: nil)}
  end

  def handle_event("save_limits", %{"limits" => attrs} = params, socket) do
    %{current_scope: scope, env: env} = socket.assigns

    case Environments.update_limits(scope, env, attrs, params["confirm"] == "true") do
      {:ok, _env} ->
        {:noreply,
         socket
         |> assign(limits_form: nil, limits_warning: nil)
         |> load()
         |> put_flash(:info, "Saved resource settings for #{env.slug}'s next cold boot.")}

      {:confirm, message} ->
        {:noreply, assign(socket, :limits_warning, message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :limits_form, to_form(changeset, as: :limits))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  # A connect hook's action. Its result is a secret for whoever asked, so
  # it comes to this page alone and is dropped when the dialog closes.
  def handle_event("connect", %{"hook" => hook, "action" => action}, socket) do
    %{current_scope: scope, env: env} = socket.assigns

    case Environments.connect(scope, env, hook, action) do
      # Subscribed to its result already.
      {:ok, op} ->
        Operations.subscribe(op.id)

        {:noreply,
         assign(socket, :connect, %{
           op_id: op.id,
           title: connect_title(env.connect_hooks, hook, action),
           hook_label: connect_hook_label(env.connect_hooks, hook),
           status: :waiting,
           offer: nil,
           error: nil
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("close_connect", _params, socket) do
    if connect = socket.assigns.connect do
      Environments.unsubscribe_offer(connect.op_id)
    end

    {:noreply, assign(socket, :connect, nil)}
  end

  def handle_event("cancel_op", %{"id" => id}, socket) do
    %{current_scope: scope, env: env} = socket.assigns

    case Environments.cancel_operation(scope, env, id) do
      {:ok, _op} -> {:noreply, load(socket)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  # Only this environment's operations: the id comes from the client.
  def handle_event("select_op", %{"id" => id}, socket) do
    env_id = socket.assigns.env.id

    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Operations.get(id) do
          %{environment_id: ^env_id} -> {:noreply, watch_op(socket, id)}
          _ -> {:noreply, socket}
        end

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("check_destroy", _params, %{assigns: %{online: false}} = socket) do
    check = %{
      op_id: nil,
      status: :failed,
      result: %{"error" => "the box is offline"},
      confirm: ""
    }

    {:noreply, assign(socket, :destroy_check, check)}
  end

  def handle_event("check_destroy", _params, socket) do
    case Environments.git_status(socket.assigns.current_scope, socket.assigns.env) do
      {:ok, op} ->
        if connected?(socket), do: Operations.subscribe(op.id)

        {:noreply,
         assign(socket, :destroy_check, %{
           op_id: op.id,
           status: :checking,
           result: nil,
           confirm: ""
         })}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("cancel_destroy", _params, socket),
    do: {:noreply, assign(socket, :destroy_check, nil)}

  def handle_event("confirm_input", %{"confirm" => value}, socket),
    do: {:noreply, put_confirm(socket, value)}

  # The Destroy button, or Enter in the confirmation field.
  def handle_event("destroy", params, socket) do
    socket = put_confirm(socket, params["confirm"])
    %{env: env, destroy_check: check} = socket.assigns

    if destroy_allowed?(check, env) do
      case Environments.destroy(socket.assigns.current_scope, env) do
        {:ok, _op} ->
          {:noreply,
           socket |> put_flash(:info, "Destroying #{env.slug}.") |> push_navigate(to: ~p"/")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, error_message(reason))}
      end
    else
      {:noreply, socket}
    end
  end

  defp put_confirm(%{assigns: %{destroy_check: %{} = check}} = socket, value)
       when is_binary(value),
       do: assign(socket, :destroy_check, %{check | confirm: value})

  defp put_confirm(socket, _value), do: socket

  # A clean tree destroys with one click; anything that would be lost
  # (or a status we couldn't get) needs the slug typed out.
  defp destroy_allowed?(%{status: :done, result: %{"clean" => true}}, _env), do: true

  defp destroy_allowed?(%{status: status, confirm: confirm}, env) when status in [:done, :failed],
    do: confirm == env.slug

  defp destroy_allowed?(_, _), do: false

  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(:unauthorized), do: "You can't do that to this environment."

  # -- live updates ----------------------------------------------------------------

  @impl true
  def handle_info(
        {:op_log, op_id, sequence, data},
        %{assigns: %{selected_op: op_id, log_cursor: cursor}} = socket
      )
      when sequence > cursor do
    {:noreply,
     push_event(socket, "operation-log", %{
       cursor: to_string(cursor),
       text: trim_log(data),
       reset: byte_size(data) > 400_000
     })}
  end

  def handle_info({:op_log, _, _, _}, socket), do: {:noreply, socket}

  def handle_info(
        {:connect_offer, op_id, offer},
        %{assigns: %{connect: %{op_id: op_id}}} = socket
      ),
      do: {:noreply, update(socket, :connect, &%{&1 | status: :ready, offer: offer})}

  def handle_info({:connect_offer, _op_id, _offer}, socket), do: {:noreply, socket}

  def handle_info({:operation, op}, socket) do
    finished? = Foreman.Operations.Operation.finished?(op)

    socket =
      socket
      |> then(&if(finished?, do: destroy_check_done(&1, op), else: &1))
      |> then(&if(finished?, do: branch_check_done(&1, op), else: &1))
      |> then(&if(finished?, do: connect_done(&1, op), else: &1))

    {:noreply, load(socket)}
  end

  def handle_info({:environment, _id}, socket), do: {:noreply, load(socket)}

  def handle_info({:ports, env_id, ports}, %{assigns: %{env: %{id: env_id}}} = socket),
    do: {:noreply, assign(socket, :ports, ports)}

  def handle_info({:containers, env_id, report}, %{assigns: %{env: %{id: env_id}}} = socket),
    do: {:noreply, assign(socket, :containers, report)}

  # An agent that joins can ship a newer feature.
  def handle_info({:box, _event, box_id}, %{assigns: %{env: %{box_id: box_id}}} = socket),
    do: {:noreply, load(socket)}

  def handle_info({:secret_promoted, {kind, message}}, socket),
    do: {:noreply, socket |> put_flash(kind, message) |> assign_secret_count()}

  def handle_info({event, _name}, socket) when event in [:secret_saved, :secret_deleted],
    do: {:noreply, assign_secret_count(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # The destroy check and the page's own check can be the same operation:
  # a queued git status is shared.
  defp destroy_check_done(%{assigns: %{destroy_check: %{op_id: id}}} = socket, %{id: id} = op) do
    {status, result} = destroy_status(op)

    update(socket, :destroy_check, &%{&1 | status: status, result: result})
  end

  defp destroy_check_done(socket, _op), do: socket

  defp destroy_status(%{status: "succeeded", result: %{"clean" => true} = result})
       when not is_map_key(result, "has_stash"),
       do:
         {:failed,
          %{
            "error" =>
              "The box did not check for stashed work. Update its agent for a complete check."
          }}

  defp destroy_status(%{
         status: "succeeded",
         result:
           %{
             "branch" => branch,
             "changed_files" => files,
             "unpushed_commits" => commits,
             "clean" => clean
           } = result
       })
       when is_binary(branch) and branch != "" and is_integer(files) and files >= 0 and
              is_integer(commits) and commits >= 0 and is_boolean(clean) and
              (not clean or
                 (files == 0 and commits == 0 and :erlang.map_get("has_stash", result) == false)),
       do: {:done, result}

  defp destroy_status(%{status: "succeeded"}),
    do: {:failed, %{"error" => "Invalid git status from the box"}}

  defp destroy_status(op) do
    reason = if op.error in [nil, ""], do: op.status, else: op.error
    {:failed, %{"error" => reason}}
  end

  # A success is followed by the offer itself.
  defp connect_done(
         %{assigns: %{connect: %{op_id: id, status: :waiting}}} = socket,
         %{id: id} = op
       )
       when op.status != "succeeded" do
    update(socket, :connect, &%{&1 | status: :failed, error: op.error || op.status})
  end

  defp connect_done(socket, _op), do: socket

  defp branch_check_done(%{assigns: %{sync_op: id}} = socket, %{id: id} = op) do
    socket = assign(socket, :sync_op, nil)

    if op.status == "succeeded" and is_map(op.result) do
      env = socket.assigns.env
      start_async(socket, :branch_sync, fn -> Environments.branch_sync(env, op.result) end)
    else
      assign(socket, :sync, nil)
    end
  end

  defp branch_check_done(socket, _op), do: socket

  @impl true
  def handle_async(:branch_sync, {:ok, {:ok, sync}}, socket),
    do: {:noreply, assign(socket, :sync, sync)}

  def handle_async(:branch_sync, _result, socket), do: {:noreply, assign(socket, :sync, nil)}

  defp trim_log(log) when byte_size(log) > 400_000,
    do: String.byte_slice(log, -300_000, 300_000)

  defp trim_log(log), do: log

  # -- view helpers --------------------------------------------------------------------

  defp tailscale?, do: Foreman.Tailscale.configured?()

  # The hook's actions are for the environment's owner: what they hand
  # back is access to it.
  defp connect_hooks(env, scope) do
    if env.user_id == Foreman.Scope.user_id(scope), do: env.connect_hooks || [], else: []
  end

  defp connect_ready?(env, online), do: online and env.observed_state == "running"

  defp connect_hook_label(hooks, name),
    do: Enum.find_value(hooks || [], name, &(&1["name"] == name && &1["label"]))

  defp connect_title(hooks, name, action) do
    Enum.find_value(hooks || [], action, fn hook ->
      hook["name"] == name &&
        Enum.find_value(hook["actions"], &(&1["id"] == action && &1["label"]))
    end)
  end

  # <.link> only takes http(s) and a few other schemes as strings.
  defp vscode_url(env) do
    {:vscode,
     "//vscode-remote/ssh-remote+#{env.remote_user}@#{env.slug}#{EnvironmentConnection.editor_path(env.workspace_folder)}"}
  end

  # Zed's remote development, over the same Tailscale SSH.
  defp zed_url(env),
    do:
      {:zed,
       "//ssh/#{env.remote_user}@#{env.slug}#{EnvironmentConnection.editor_path(env.workspace_folder)}"}

  # The box only reports a running environment's ports, but a box that
  # went offline can't say they stopped. nil: the box hasn't said (an
  # older agent, or one that couldn't read the environment).
  defp show_ports?(env, online, ports),
    do: tailscale?() and online and env.observed_state == "running" and is_list(ports)

  # The menu closes immediately, so show the request on its visible trigger.
  defp environment_menu_action(event) do
    JS.push(event, loading: "#env-actions-trigger") |> hide_dropdown("env-actions")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      width="full"
    >
      <:breadcrumb navigate={~p"/"}>Environments</:breadcrumb>
      <:breadcrumb>{@env.slug}</:breadcrumb>

      <.header>
        <span class="font-mono">{@env.slug}</span>
        <:subtitle>
          <span class="inline-flex flex-wrap items-center gap-x-2 gap-y-1">
            <.link navigate={~p"/repos/#{@env.repo.id}"} class="hover:text-ink">{@env.repo.full_name}</.link>
            <span class="text-ink-3">·</span>
            <span class="font-mono">{@env.branch}</span>
            <span :if={@sync} class="text-ink-3">·</span>
            <.branch_sync :if={@sync} sync={@sync} branch={@env.branch} />
            <span class="text-ink-3">·</span>
            <.link navigate={~p"/boxes/#{@env.box.id}"} class="hover:text-ink">{@env.box.name}</.link>
            <.badge :if={Environment.away?(@env)} id="away" size="sm" color="amber">
              Away from {@env.preferred_box.name}
            </.badge>
            <button
              :if={Environment.away?(@env) and is_nil(@move)}
              id="move-back"
              type="button"
              phx-click="move_back"
              class="relative request-button text-xs font-medium text-accent hover:underline"
            >
              <span class="request-label">Move back</span>
            </button>
            <.badge :if={not @online} size="sm">Box offline</.badge>
          </span>
        </:subtitle>
        <:actions>
          <.state_badge state={@env.observed_state} />
          <.queued_action_badge operations={@lifecycle} />
          <.button
            :if={
              @env.created_once and @env.observed_state in ~w(stopped suspended error missing partial)
            }
            phx-click="action"
            phx-value-do="start"
            pending_label="Starting…"
            disabled={action_pending?(@lifecycle, "start")}
            icon="hero-play-mini"
            variant="primary"
            size="sm"
          >
            Start
          </.button>
          <.button
            :if={not @env.created_once and @env.observed_state == "error"}
            phx-click="action"
            data-confirm={"Retry #{@env.slug}? #{fresh_clone_notice()}"}
            phx-value-do="retry"
            pending_label="Retrying…"
            disabled={action_pending?(@lifecycle, "create")}
            icon="hero-arrow-path-mini"
            variant="primary"
            size="sm"
          >
            Retry
          </.button>
          <.button
            :if={@env.observed_state in ~w(running partial)}
            phx-click="action"
            phx-value-do="stop"
            pending_label="Stopping…"
            disabled={action_pending?(@lifecycle, "stop")}
            icon="hero-stop-mini"
            size="sm"
          >
            Stop
          </.button>
          <.dropdown id="env-actions" label="Actions">
            <.dropdown_item
              :if={@env.observed_state == "running"}
              title="Suspend"
              icon="hero-pause-mini"
              phx-click={environment_menu_action("action")}
              phx-value-do="suspend"
              disabled={action_pending?(@lifecycle, "suspend")}
            >
              Saves the VM's memory to disk and stops it. Start picks up where it left off, running processes and all.
            </.dropdown_item>
            <.dropdown_item
              :if={@env.observed_state in ~w(running partial)}
              title="Restart"
              icon="hero-arrow-path-mini"
              phx-click={environment_menu_action("action")}
              phx-value-do="restart_all"
              disabled={action_pending?(@lifecycle, "restart_all")}
            >
              Stops the containers, then starts them again. Nothing is rebuilt.
            </.dropdown_item>
            <.dropdown_item
              title="Rebuild"
              icon="hero-wrench-screwdriver-mini"
              phx-click={environment_menu_action("action")}
              phx-value-do="rebuild"
              disabled={action_pending?(@lifecycle, "rebuild")}
              data-confirm={
                if @env.created_once,
                  do:
                    "Rebuild #{@env.slug}? The newest images are pulled and the containers recreated from a fresh build; the workspace, volumes and tailnet identity are kept.",
                  else: "Rebuild #{@env.slug}? #{fresh_clone_notice()}"
              }
            >
              <%= if @env.created_once do %>
                Pulls the newest images and recreates the containers from a fresh build. Keeps the clone as it is, along with volumes and the tailnet identity.
              <% else %>
                {fresh_clone_notice()}
              <% end %>
            </.dropdown_item>
            <.dropdown_item
              title="Pull and rebuild"
              icon="hero-arrow-down-tray-mini"
              phx-click={environment_menu_action("action")}
              phx-value-do="pull_rebuild"
              disabled={not pull_supported?(@env) or action_pending?(@lifecycle, "pull_rebuild")}
              data-confirm={
                if @env.created_once,
                  do:
                    "Pull and rebuild #{@env.slug}? The clone is fast-forwarded to origin/#{@env.branch}, then the newest images are pulled and the containers recreated from a fresh build.",
                  else: "Pull and rebuild #{@env.slug}? #{fresh_clone_notice()}"
              }
            >
              <%= if @env.created_once do %>
                Fast-forwards the clone to <span class="font-mono">origin/{@env.branch}</span>, then rebuilds. Stops if there's uncommitted or unpushed work.
              <% else %>
                {fresh_clone_notice()}
              <% end %>
              <:note :if={not pull_supported?(@env)}>
                <span class="text-warning">{@env.box.name} needs a newer agent to pull.</span>
              </:note>
              <:note :if={pull_supported?(@env) and @sync}>
                <.pull_note sync={@sync} />
              </:note>
            </.dropdown_item>
            <.dropdown_item
              :if={is_nil(@move)}
              title="Move to…"
              icon="hero-arrows-right-left-mini"
              phx-click={environment_menu_action("move_dialog")}
            >
              Moves it to another box. Where it can, it keeps its saved memory.
            </.dropdown_item>
            <.dropdown_separator />
            <.dropdown_item
              title="Destroy"
              icon="hero-trash-mini"
              variant="danger"
              phx-click={environment_menu_action("check_destroy")}
              disabled={action_pending?(@lifecycle, "destroy")}
            >
              Deletes the containers, volumes and workspace from {@env.box.name}. Checks for unsaved work first.
            </.dropdown_item>
          </.dropdown>
        </:actions>
      </.header>

      <.tabs id="env-tabs" label="Environment sections">
        <.tab
          id="env-tab-overview"
          patch={~p"/environments/#{@env.id}"}
          icon="hero-squares-2x2-mini"
          active={@tab == :overview}
        >
          Overview
        </.tab>
        <.tab
          id="env-tab-secrets"
          patch={~p"/environments/#{@env.id}?tab=secrets"}
          icon="hero-key-mini"
          count={if @secret_count && @secret_count > 0, do: @secret_count}
          active={@tab == :secrets}
        >
          Secrets
        </.tab>
      </.tabs>

      <.start_warning :if={@start_warning} warning={@start_warning} />

      <.callout :if={@env.last_vm_oom_at} kind="warning" id="vm-oom">
        <p class="font-medium">The box stopped this VM under memory pressure.</p>
        <p>
          Last out-of-memory kill on {@env.box.name}:
          <.local_time id="vm-oom-at" at={@env.last_vm_oom_at} />.
        </p>
      </.callout>

      <.callout :if={@env.last_guest_oom_at} kind="warning" id="guest-oom">
        <p class="font-medium">
          Linux killed <span :if={@env.last_guest_oom_processes == []}>a process</span>
          <span :if={@env.last_guest_oom_processes != []} class="font-mono" data-role="killed">
            {Enum.join(@env.last_guest_oom_processes, ", ")}
          </span>
          in this VM when it ran out of memory.
        </p>
        <p>
          Last kill: <.local_time id="guest-oom-at" at={@env.last_guest_oom_at} />. The VM kept
          running, so start what was killed again. If it keeps happening, give the VM more memory
          under Resources.
        </p>
      </.callout>

      <.callout :if={@move} kind="info" id="env-moving">
        <p class="font-medium">Moving to {@move.to_box.name}</p>
        <p class="mt-0.5">
          {if @move.state == "stopping",
            do: "Stopping it first. Once it's stopped, it moves, and starts again there.",
            else:
              "Sending it from #{@env.box.name}. Anything you ask of it meanwhile waits for the move."}
        </p>
      </.callout>

      <.modal :if={@move_dialog} id="move-modal" show on_cancel={JS.push("close_move")}>
        <h2 id="move-modal-title" class="text-lg font-semibold text-ink">Move {@env.slug}</h2>
        <p class="mt-1 text-sm text-ink-2">
          It's on {@env.box.name}. Pick the box it goes to.
        </p>
        <form id="move-form" phx-change="move_prefer" class="mt-4">
          <label class="flex items-center gap-2 text-sm text-ink">
            <input type="hidden" name="move[prefer]" value="false" />
            <input
              type="checkbox"
              class="checkbox"
              name="move[prefer]"
              value="true"
              checked={@move_dialog.prefer}
            /> Make it the box it prefers
          </label>
          <p class="mt-1 text-xs text-ink-3">
            Otherwise it shows as away from {(@env.preferred_box && @env.preferred_box.name) ||
              "its box"} until someone moves it back.
          </p>
        </form>
        <ul class="mt-4 divide-y divide-line rounded-xl ring-1 ring-line">
          <li
            :for={{box, how} <- @move_dialog.options}
            data-box={box.name}
            class="flex items-center justify-between gap-3 px-4 py-3"
          >
            <div class="min-w-0">
              <p class="font-medium text-ink">{box.name}</p>
              <p class={["text-xs", if(elem(how, 0) == :ok, do: "text-ink-2", else: "text-ink-3")]}>
                {elem(how, 1)}
              </p>
            </div>
            <.button
              :if={elem(how, 0) == :ok}
              size="sm"
              phx-click="move"
              phx-value-box={box.id}
            >
              Move here
            </.button>
          </li>
        </ul>
        <p :if={@move_dialog.options == []} class="mt-4 text-sm text-ink-3">
          There's no other box it could go to.
        </p>
      </.modal>

      <.callout
        :if={
          is_map(@env.box.reboot_plan) and @env.desired_state == "running" and
            @env.observed_state == "suspended"
        }
        kind="info"
        id="reboot-suspended"
      >
        <p class="font-medium">Suspended while {@env.box.name} reboots</p>
        <p class="mt-0.5">
          It picks up where it left off, processes and all, once the box is back.
        </p>
      </.callout>

      <.container_problems
        :if={show_container_problems?(@env, @containers)}
        env={@env}
        report={@containers}
      />

      <%!-- Also after a failed stop or secrets write, which leave the state as it was. --%>
      <.callout
        :if={@env.status_message && not busy?(@env.observed_state)}
        kind="danger"
        id="env-error"
      >
        <p class="font-medium">The last operation failed.</p>
        <p class="mt-0.5 whitespace-pre-wrap break-words font-mono text-xs">{@env.status_message}</p>
      </.callout>

      <.callout :if={@env.pending_restart and not @later} kind="warning" id="pending-restart">
        <.changed_secrets names={@env.pending_changes} all={@all_changes} />
        <p class="mt-0.5">
          New shells already have them. Running processes keep the old values until a restart.
        </p>
        <:actions>
          <.button
            size="sm"
            phx-click="action"
            phx-value-do="restart_affected"
            disabled={action_pending?(@lifecycle, "restart_affected")}
          >Restart affected</.button>
          <.button
            size="sm"
            phx-click="action"
            phx-value-do="restart_all"
            disabled={action_pending?(@lifecycle, "restart_all")}
          >Restart all</.button>
          <.button size="sm" variant="ghost" phx-click="later">Later</.button>
        </:actions>
      </.callout>

      <.callout :if={@feature_update} kind="info" icon="hero-arrow-path-mini" id="feature-update">
        <p class="font-medium">{feature_update_text(@feature_update, @env.box.name)}</p>
        <p class="mt-0.5">Rebuild to update it. The clone and volumes are kept.</p>
        <:actions>
          <.button
            size="sm"
            phx-click="action"
            phx-value-do="rebuild"
            disabled={action_pending?(@lifecycle, "rebuild")}
          >Rebuild</.button>
        </:actions>
      </.callout>

      <.callout :for={warning <- @env.warnings} kind="info" icon="hero-shield-exclamation-mini">
        {warning}
      </.callout>

      <div
        :if={@tab == :overview}
        id="env-overview"
        class="card-grid grid-cols-1 lg:grid-cols-[minmax(0,1fr)_20rem]"
      >
        <div class="card-grid min-w-0 grid-cols-1 content-start">
          <.panel title="Activity" padded={false} id="activity">
            <:actions>
              <.button
                :if={@in_progress}
                id="cancel-op"
                size="sm"
                variant="ghost"
                phx-click="cancel_op"
                phx-value-id={@in_progress.id}
                disabled={not is_nil(@in_progress.cancel_requested_at)}
                data-confirm={"Cancel #{String.downcase(action_label(@in_progress.action))}? Foreman stops waiting on it; retry or rebuild the environment afterwards."}
                icon="hero-x-circle-mini"
              >
                {if @in_progress.cancel_requested_at,
                  do: "Cancelling…",
                  else: "Cancel #{String.downcase(action_label(@in_progress.action))}"}
              </.button>
              <.button
                size="sm"
                variant="ghost"
                phx-click="action"
                phx-value-do="logs"
                icon="hero-document-text-mini"
              >Container logs</.button>
            </:actions>
            <%!-- Sized by the column it's in, not the window. Until there's
                 room for the list beside the log, the log comes first and
                 the list goes under it. --%>
            <div class="@container">
              <div class="grid @3xl:grid-cols-[14rem_minmax(0,1fr)]">
                <ul class="order-last max-h-52 divide-y divide-line overflow-y-auto rounded-b-xl border-t border-line @3xl:order-none @3xl:max-h-[28rem] @3xl:rounded-br-none @3xl:border-t-0 @3xl:border-r">
                  <li :for={op <- @ops}>
                    <button
                      type="button"
                      phx-click="select_op"
                      phx-value-id={op.id}
                      aria-current={@selected_op == op.id && "true"}
                      class={[
                        "block w-full px-4 py-2.5 text-left transition-colors hover:bg-subtle phx-click-loading:bg-muted",
                        @selected_op == op.id && "bg-subtle"
                      ]}
                    >
                      <span class="block truncate text-sm font-medium text-ink">{action_label(
                        op.action
                      )}</span>
                      <span class="mt-0.5 flex items-center justify-between gap-2">
                        <.op_status status={op.status} />
                        <span class="text-xs text-ink-3">
                          <.local_time id={"op-time-#{op.id}"} at={op.inserted_at} format="relative" />
                        </span>
                      </span>
                    </button>
                  </li>
                  <li :if={@ops == []} class="px-4 py-6 text-sm text-ink-3">Nothing yet.</li>
                </ul>
                <pre
                  id={"op-log-#{@log_cursor}"}
                  data-cursor={@log_cursor}
                  phx-update="ignore"
                  phx-hook="LogTail"
                  class="log-view h-[28rem] p-4 @3xl:rounded-br-xl"
                >{@log}<span :if={@log == ""} class="text-studio-ink-2">No output yet.</span></pre>
              </div>
            </div>
          </.panel>

          <.panel title="Connect" id="connect">
            <div :if={EnvironmentConnection.account?(@env.remote_user)} class="space-y-4">
              <.command
                :if={tailscale?()}
                id="ssh-command"
                label="SSH (Tailscale SSH, no keys needed)"
                command={"ssh #{@env.remote_user}@#{@env.slug}"}
              />
              <.command
                :if={command = EnvironmentConnection.exec_command(@env)}
                id="exec-command"
                label="On the box"
                command={command}
              />
              <div :if={tailscale?()} class="flex flex-wrap items-center gap-2">
                <.button
                  :if={EnvironmentConnection.workspace?(@env.workspace_folder)}
                  href={vscode_url(@env)}
                  size="sm"
                  icon="hero-code-bracket-square-mini"
                >Open in VS Code</.button>
                <.button
                  :if={EnvironmentConnection.workspace?(@env.workspace_folder)}
                  href={zed_url(@env)}
                  size="sm"
                  icon="hero-code-bracket-square-mini"
                >Open in Zed</.button>
                <span
                  :if={not show_ports?(@env, @online, @ports)}
                  id={if(tailscale?(), do: "ports-hint")}
                  class="text-xs text-ink-3"
                >Apps listen on <span class="font-mono">http://{@env.slug}:PORT</span>
                on the tailnet. Nothing publishes ports.</span>
              </div>
              <div :if={show_ports?(@env, @online, @ports)} id="ports" class="space-y-1.5">
                <p class="text-xs font-medium text-ink-2">Listening on the tailnet</p>
                <ul :if={@ports != []} class="divide-y divide-line rounded-lg border border-line">
                  <li
                    :for={port <- @ports}
                    id={"port-#{port.port}"}
                    class="flex items-center justify-between gap-3 px-3 py-2"
                  >
                    <a
                      href={"http://#{@env.slug}:#{port.port}"}
                      target="_blank"
                      rel="noopener noreferrer"
                      class="inline-flex min-w-0 items-center gap-1.5 font-mono text-xs font-medium text-accent-ink underline-offset-2 hover:underline"
                    >
                      <span class="truncate">{@env.slug}:{port.port}</span>
                      <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5 shrink-0" />
                    </a>
                    <span :if={port[:process]} class="truncate font-mono text-xs text-ink-3">
                      {port.process}
                    </span>
                  </li>
                </ul>
                <p :if={@ports == []} id="ports-none" class="text-xs text-ink-3">
                  Nothing is listening yet. Start a server and it shows up here, at <span class="font-mono">http://{@env.slug}:PORT</span>.
                </p>
              </div>
              <p :if={not tailscale?()} id="tailscale-off" class="text-xs text-ink-3">
                SSH, VS Code and Zed need the environment on your tailnet. Set
                <span class="font-mono">FOREMAN_TAILSCALE_CLIENT_ID</span>
                and <span class="font-mono">FOREMAN_TAILSCALE_CLIENT_SECRET</span>
                on Foreman, then rebuild.
              </p>
              <div
                :if={connect_hooks(@env, @current_scope) != []}
                id="connect-hooks"
                class="space-y-3 border-t border-line pt-4"
              >
                <div
                  :for={hook <- connect_hooks(@env, @current_scope)}
                  class="flex flex-wrap items-center gap-2"
                >
                  <span class="mr-1 text-xs font-medium text-ink-2">{hook["label"]}</span>
                  <.button
                    :for={action <- hook["actions"]}
                    id={"connect-#{hook["name"]}-#{action["id"]}"}
                    size="sm"
                    icon="hero-qr-code-mini"
                    phx-click="connect"
                    phx-value-hook={hook["name"]}
                    phx-value-action={action["id"]}
                    data-confirm={action["confirm"]}
                    disabled={not connect_ready?(@env, @online)}
                  >
                    {action["label"]}
                  </.button>
                </div>
                <p :if={not connect_ready?(@env, @online)} class="text-xs text-ink-3">
                  Available while the environment is running.
                </p>
              </div>
            </div>
            <p :if={is_nil(@env.remote_user)} class="text-sm text-ink-3">
              Connection details appear once the environment has started.
            </p>
          </.panel>
        </div>

        <aside class="card-grid min-w-0 grid-cols-1 content-start">
          <.panel title="Details">
            <dl class="space-y-2.5">
              <.fact term="Owner">{@env.user.login}</.fact>
              <.fact :if={@env.workspace_folder} term="Workspace">
                <span class="truncate font-mono text-xs">{@env.workspace_folder}</span>
              </.fact>
              <.fact :if={@env.services != []} term="Services">
                <span class="truncate text-right">{Enum.join(@env.services, ", ")}</span>
              </.fact>
              <.fact term="Created">
                <.local_time id="env-created" at={@env.inserted_at} format="date" />
              </.fact>
            </dl>
          </.panel>

          <.panel id="environment-resources" title="Resources">
            <:actions>
              <.button
                :if={!@limits_form && is_nil(@env.destroyed_at)}
                size="sm"
                phx-click="edit_limits"
              >
                Edit
              </.button>
            </:actions>
            <dl class="space-y-2.5">
              <.fact term="CPU limit">
                {limit_label(@env.cpu_limit, @env.repo.cpu_limit, &to_string/1)}
              </.fact>
              <.fact term="Memory limit">
                {limit_label(@env.memory_limit_mb, @env.repo.memory_limit_mb, &"#{&1 / 1024} GiB")}
              </.fact>
              <.fact term="Counted as">
                {Float.round(@provisioned.cpus * 1.0, 1)} CPUs, {gib(@provisioned.memory_mb)} GiB
              </.fact>
              <.fact term="From">{provisioned_source(@provisioned.source)}</.fact>
              <.fact :if={@usage} term="Using now">
                {round(@usage.cpu_percent)}% CPU, {gib(@usage.memory_mb)} GiB
              </.fact>
            </dl>
            <.form
              :if={@limits_form}
              for={@limits_form}
              id="environment-limits"
              phx-change="validate_limits"
              phx-submit="save_limits"
              class="mt-4 space-y-3 border-t border-line pt-4"
            >
              <.input
                field={@limits_form[:cpu_limit]}
                type="number"
                step="any"
                min="0"
                max="512"
                label="CPUs"
              />
              <.input
                field={@limits_form[:memory_limit_gib]}
                type="number"
                step="any"
                min="0.25"
                max="4096"
                label="Memory (GiB)"
              />
              <p class="text-xs text-ink-2">
                Clear either field to inherit its default.
                <%= if (@env.box.protocol_version || 0) >= 7 do %>
                  Stop and start the VM to apply a new size. A suspended VM resumes at its previous size.
                <% else %>
                  This box needs an agent update to apply size changes on start.
                <% end %>
              </p>
              <.callout :if={@limits_warning} kind="warning">{@limits_warning}</.callout>
              <div class="flex gap-2">
                <.button
                  type="submit"
                  size="sm"
                  variant="primary"
                  name="confirm"
                  value={if @limits_warning, do: "true", else: "false"}
                >
                  {if @limits_warning, do: "Save anyway", else: "Save limits"}
                </.button>
                <.button type="button" size="sm" phx-click="cancel_limits">Cancel</.button>
              </div>
            </.form>
          </.panel>
        </aside>
      </div>

      <.live_component
        :if={@tab == :secrets}
        module={ForemanWeb.SecretsComponent}
        id="env-secrets"
        layout="split"
        title="Secrets for this environment"
        description="These override owner, repo and your own secrets, for this environment only."
        scope_name="environment"
        subject={@env}
        current_scope={@current_scope}
      />

      <.modal :if={@connect} id="connect-modal" show on_cancel={JS.push("close_connect")}>
        <h2 id="connect-modal-title" class="text-lg font-semibold text-ink">{@connect.title}</h2>
        <p :if={@connect.status != :failed} class="mt-1 text-sm text-ink-2">
          This is a credential for {@env.slug}. It's shown here once and not kept.
        </p>

        <div class="mt-5 space-y-4">
          <p :if={@connect.status == :waiting} class="flex items-center gap-2 text-sm text-ink-2">
            <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
            Waiting for {@connect.hook_label}…
          </p>
          <.callout :if={@connect.status == :failed} kind="warning">
            {@connect.error}
          </.callout>
          <div :if={@connect.status == :ready} class="space-y-4">
            <div :if={@connect.offer["qr"]} id="connect-qr" class="flex justify-center">
              <.qr_code value={@connect.offer["value"]} />
            </div>
            <.command id="connect-value" command={@connect.offer["value"]} />
            <p :if={@connect.offer["note"]} class="text-sm text-ink-2">{@connect.offer["note"]}</p>
          </div>
        </div>

        <div class="mt-6 flex justify-end">
          <.button id="connect-modal-close" phx-click="close_connect">Done</.button>
        </div>
      </.modal>

      <.modal :if={@destroy_check} id="destroy-modal" show on_cancel={JS.push("cancel_destroy")}>
        <h2 id="destroy-modal-title" class="text-lg font-semibold text-ink">Destroy {@env.slug}?</h2>
        <p class="mt-1 text-sm text-ink-2">
          Its containers, volumes and workspace are deleted from {@env.box.name}, and it leaves the tailnet. This can't be undone.
        </p>

        <div class="mt-5">
          <p
            :if={@destroy_check.status == :checking}
            class="flex items-center gap-2 text-sm text-ink-2"
          >
            <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
            Checking for unsaved work…
          </p>
          <.callout
            :if={@destroy_check.status == :done and @destroy_check.result["clean"]}
            kind="info"
            icon="hero-check-circle-mini"
          >
            The working tree is clean and every commit is pushed.
          </.callout>
          <.callout
            :if={@destroy_check.status == :done and not @destroy_check.result["clean"]}
            kind="danger"
          >
            <p :if={
              @destroy_check.result["changed_files"] > 0 or
                @destroy_check.result["unpushed_commits"] > 0 or
                @destroy_check.result["has_stash"] != true
            }>
              {@destroy_check.result["changed_files"]} uncommitted {if @destroy_check.result[
                                                                         "changed_files"
                                                                       ] == 1,
                                                                       do: "change",
                                                                       else: "changes"} and {@destroy_check.result[
                "unpushed_commits"
              ]} unpushed {if @destroy_check.result["unpushed_commits"] == 1,
                do: "commit",
                else: "commits"} on {@destroy_check.result["branch"]} will be lost.
            </p>
            <p :if={@destroy_check.result["has_stash"] == true}>Stashed work will be lost.</p>
          </.callout>
          <.callout :if={@destroy_check.status == :failed} kind="warning">
            Couldn't check git status: {@destroy_check.result["error"]}
          </.callout>

          <form
            :if={
              @destroy_check.status in [:done, :failed] and
                not (@destroy_check.result["clean"] == true)
            }
            id="confirm-destroy"
            phx-change="confirm_input"
            phx-submit="destroy"
            class="mt-4"
          >
            <.input
              name="confirm"
              value={@destroy_check.confirm}
              label={"Type #{@env.slug} to confirm"}
              autocomplete="off"
            />
          </form>
        </div>

        <div class="mt-6 flex justify-end gap-2">
          <.button phx-click={JS.exec("data-cancel", to: "#destroy-modal")}>Cancel</.button>
          <.button
            variant="danger"
            phx-click="destroy"
            disabled={not destroy_allowed?(@destroy_check, @env)}
          >Destroy</.button>
        </div>
      </.modal>
    </Layouts.app>
    """
  end

  # Partly running, or running with a failing health check.
  defp show_container_problems?(%{observed_state: "partial"}, _report), do: true

  defp show_container_problems?(%{observed_state: "running"} = env, report),
    do: Containers.problems(report, env.devcontainer_service) != []

  defp show_container_problems?(_env, _report), do: false

  attr :env, Environment, required: true
  attr :report, :map, default: nil

  # What's wrong, as far as the box has said: the containers that aren't
  # right, or why it couldn't see inside the VM.
  defp container_problems(assigns) do
    report = assigns.report || %{}

    assigns =
      assign(assigns,
        problems: Containers.problems(assigns.report, assigns.env.devcontainer_service),
        reason: report[:reason],
        detail: report[:detail],
        box: assigns.env.box.name
      )

    ~H"""
    <.callout kind="warning" id="container-problems">
      <p class="font-medium">
        {if @env.observed_state == "partial",
          do: "Not everything in this environment is running.",
          else: "Not everything in this environment is healthy."}
      </p>
      <p :if={@reason} class="mt-0.5">{Containers.reason_message(@reason, @detail, @box)}</p>
      <p
        :if={@reason == "guest_error" and @detail}
        class="mt-1 whitespace-pre-wrap break-words font-mono text-xs"
      >
        {@detail}
      </p>
      <ul :if={@problems != []} class="mt-2 space-y-2">
        <li
          :for={c <- @problems}
          id={"container-#{c.service}"}
          class="flex items-start justify-between gap-3"
        >
          <div class="min-w-0">
            <p>
              <span class="font-mono font-medium">{c.service}</span> {Containers.summary(c)}.
            </p>
            <p :if={c[:error]} class="mt-0.5 break-words font-mono text-xs">{c.error}</p>
            <p :if={c[:health_output]} class="mt-0.5 break-words font-mono text-xs">
              Last check: {c.health_output}
            </p>
          </div>
          <div class="flex shrink-0 items-center gap-2">
            <span :if={at = stopped_at(c)} class="text-xs opacity-80">
              Stopped <.local_time id={"container-#{c.service}-at"} at={at} format="relative" />
            </span>
            <.button
              size="sm"
              variant="ghost"
              icon="hero-document-text-mini"
              phx-click="service_logs"
              phx-value-service={c.service}
            >Logs</.button>
          </div>
        </li>
      </ul>
      <p :if={is_nil(@reason) and @problems == []} class="mt-0.5">
        {@box} hasn't said which containers aren't running. Their logs may show why.
      </p>
      <:actions :if={is_nil(@reason) and @problems == []}>
        <.button size="sm" phx-click="action" phx-value-do="logs" icon="hero-document-text-mini">
          Container logs
        </.button>
      </:actions>
    </.callout>
    """
  end

  attr :names, :list, required: true
  attr :all, :boolean, default: false

  # One change can touch dozens of secrets: a few names say what changed,
  # and the rest are a click away.
  defp changed_secrets(assigns) do
    {shown, hidden} =
      if assigns.all, do: {assigns.names, []}, else: Enum.split(assigns.names, 3)

    assigns =
      assign(assigns, shown: shown, hidden: length(hidden), long: length(assigns.names) > 3)

    ~H"""
    <p class="font-medium [overflow-wrap:anywhere]">
      Secrets changed:
      <span class="font-mono text-[13px] font-normal">{Enum.join(@shown, ", ")}</span>
      <span :if={@long and @all} aria-hidden="true">·</span>
      <button
        :if={@long}
        id="pending-restart-more"
        type="button"
        phx-click="toggle_changes"
        aria-expanded={to_string(@all)}
        class="font-medium underline decoration-current/40 underline-offset-2 hover:decoration-current"
      >
        {if @all, do: "Show fewer", else: "and #{@hidden} more"}
      </button>
    </p>
    """
  end

  # A container that keeps restarting stops every few seconds; that time
  # isn't worth showing.
  defp stopped_at(%{state: state, finished_at: at}) when state in ~w(exited dead) do
    case DateTime.from_unix(at) do
      {:ok, at} -> at
      {:error, _} -> nil
    end
  end

  defp stopped_at(_container), do: nil

  defp commits(1, adjective), do: "1 #{adjective} commit"
  defp commits(n, adjective), do: "#{n} #{adjective} commits"

  # Protocol 3 agents can pull.
  defp feature_update_text({:behind, built, shipped}, box),
    do: "Built with Foreman feature #{built}; #{box} has #{shipped}."

  defp feature_update_text({:unknown, _shipped}, _box),
    do: "Built before Foreman recorded feature versions, so it may have an older Foreman feature."

  defp pull_supported?(env), do: (env.box.protocol_version || 0) >= 3

  attr :sync, :map, required: true

  defp pull_note(%{sync: %{other_branch: _}} = assigns) do
    ~H"""
    <span class="text-warning">
      The clone has <span class="font-mono">{@sync.other_branch}</span>
      checked out; switch back first.
    </span>
    """
  end

  defp pull_note(%{sync: %{behind: behind, ahead: 0}} = assigns) when behind > 0 do
    ~H"""
    <span class="text-warning">Brings in {commits(@sync.behind, "new")}.</span>
    """
  end

  # The agent refuses while the clone has commits the branch doesn't.
  defp pull_note(%{sync: %{behind: behind}} = assigns) when behind > 0 do
    ~H"""
    <span class="text-warning">
      {commits(@sync.behind, "new")} to pull, but the clone has {@sync.ahead} of its own; push them first.
    </span>
    """
  end

  defp pull_note(%{sync: %{ahead: ahead}} = assigns) when ahead > 0 do
    ~H"""
    <span class="text-ink-3">Nothing to pull. The clone has commits to push.</span>
    """
  end

  defp pull_note(assigns) do
    ~H"""
    <span class="text-ink-3">Nothing to pull: the clone is up to date.</span>
    """
  end

  attr :sync, :map, required: true
  attr :branch, :string, required: true

  defp branch_sync(%{sync: %{other_branch: _}} = assigns) do
    ~H"""
    <span
      id="branch-sync"
      class="text-warning"
      title={"Not compared with #{@branch}: the clone has another branch checked out."}
    >
      <span class="font-mono">{@sync.other_branch}</span> checked out
    </span>
    """
  end

  defp branch_sync(%{sync: %{behind: 0, ahead: 0}} = assigns) do
    ~H"""
    <span id="branch-sync" class="inline-flex items-center gap-1 text-ink-3">
      <.icon name="hero-check-mini" class="size-4" /> Up to date
    </span>
    """
  end

  defp branch_sync(assigns) do
    ~H"""
    <span id="branch-sync" class="inline-flex items-center gap-1.5">
      <span :if={@sync.behind > 0} class="font-medium text-warning">
        {@sync.behind} {if @sync.behind == 1, do: "commit", else: "commits"} behind
        <span class="font-mono">origin/{@branch}</span>
      </span>
      <span :if={@sync.behind > 0 and @sync.ahead > 0} class="text-ink-3">·</span>
      <span :if={@sync.ahead > 0} class="text-ink-2">
        {@sync.ahead} ahead<span :if={@sync.behind == 0}> of <span class="font-mono">origin/{@branch}</span></span>
      </span>
    </span>
    """
  end

  attr :value, :string, required: true

  # Drawn here from the encoder's matrix, as one path with no styles, so
  # it needs nothing the page's CSP doesn't allow.
  defp qr_code(assigns) do
    case qr_matrix(assigns.value) do
      {:ok, matrix} ->
        qr_svg(assign(assigns, :matrix, matrix))

      :error ->
        ~H"""
        <p class="text-sm text-ink-3">This one can't be drawn as a QR code; copy it instead.</p>
        """
    end
  end

  # ForemanProtocol.Connect keeps values to what a QR code holds; this is
  # in case that and the encoder ever disagree, which mustn't crash the
  # page with the value in hand.
  defp qr_matrix(value) do
    %EQRCode.Matrix{matrix: matrix} = EQRCode.encode(value)
    {:ok, matrix}
  rescue
    _ -> :error
  end

  defp qr_svg(%{matrix: matrix} = assigns) do
    size = tuple_size(matrix)

    d =
      for {row, y} <- matrix |> Tuple.to_list() |> Enum.with_index(),
          {1, x} <- row |> Tuple.to_list() |> Enum.with_index(),
          into: "",
          do: "M#{x + 4} #{y + 4}h1v1h-1z"

    assigns = assign(assigns, d: d, view: size + 8)

    ~H"""
    <svg
      viewBox={"0 0 #{@view} #{@view}"}
      class="size-64 rounded-lg bg-white"
      shape-rendering="crispEdges"
      role="img"
      aria-label="QR code"
    >
      <path d={@d} fill="#000" />
    </svg>
    """
  end

  defp provisioned_source(:booted), do: "Size at boot"
  defp provisioned_source(:configured), do: "Cold boot size"
  defp provisioned_source(:limits), do: "Its limits"
  defp provisioned_source(:host_requirements), do: "hostRequirements"
  defp provisioned_source(:observed), do: "15-minute average"
  defp provisioned_source(_), do: "Not measured yet"

  defp limit_label(nil, nil, _format), do: "Box default"
  defp limit_label(nil, repo, format), do: "#{format.(repo)} (repo default)"
  defp limit_label(value, _repo, format), do: format.(value)
end
