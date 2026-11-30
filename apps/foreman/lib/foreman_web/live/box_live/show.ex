defmodule ForemanWeb.BoxLive.Show do
  @moduledoc "One box: capacity by environment, recent box operations and (admins) its policy."
  use ForemanWeb, :live_view

  import ForemanWeb.ForemanComponents

  alias Foreman.{Accounts, Agents, Boxes, Capacity, Environments, Metrics, Operations, Scope}
  alias Foreman.Agents.Releases
  alias Foreman.Boxes.Reboots

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    box = Boxes.get_visible_box!(socket.assigns.current_scope, id)

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Foreman.PubSub, "boxes")
      # Its environments' states, which a reboot plan changes one by one.
      Environments.subscribe_all()
      Metrics.subscribe(box.id)
    end

    {:ok,
     socket
     |> assign(:page_title, box.name)
     |> assign(:box, box)
     |> assign(
       :users,
       if(Scope.admin?(socket.assigns.current_scope), do: Accounts.list_users(), else: [])
     )
     |> assign(:range, "1h")
     |> assign(:latest, nil)
     |> assign(:reboot_dialog, false)
     |> load()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    range = if params["range"] in Metrics.ranges(), do: params["range"], else: "1h"
    {:noreply, socket |> assign(:range, range) |> load_metrics()}
  end

  defp load_metrics(socket) do
    %{box: box, range: range} = socket.assigns
    series = Metrics.box_series(box.id, range)

    socket
    |> assign(:series, series)
    |> assign(
      :env_series,
      Metrics.visible_env_series(socket.assigns.current_scope, box.id, range, series.until)
    )
    |> assign(:fetched_at, series.until)
  end

  # Re-reads the series once a new bucket's worth of samples has arrived:
  # a 7-day range has 40-minute buckets, so redrawing it every 5 seconds
  # would re-run a week of aggregates for nothing.
  defp maybe_load_metrics(socket, now) do
    if now - socket.assigns.fetched_at >= socket.assigns.series.step,
      do: load_metrics(socket),
      else: socket
  end

  # Runs on every box event and every 30 seconds of stats, so it checks
  # access again (a box can be unshared under an open page) and leaves the
  # settings form alone unless the saved settings changed.
  defp load(socket) do
    box = Boxes.get_box!(socket.assigns.box.id)
    scope = socket.assigns.current_scope

    if Scope.admin?(scope) or Foreman.Boxes.Box.usable_by?(box, scope.user),
      do: load(socket, box),
      else:
        socket
        |> put_flash(:error, "You don't have access to #{box.name} any more.")
        |> push_navigate(to: ~p"/boxes")
  end

  defp load(socket, box) do
    envs = Environments.live_for_box(box.id)
    scope = socket.assigns.current_scope
    admin? = Scope.admin?(scope)
    visible = if admin?, do: envs, else: Enum.filter(envs, &(&1.user_id == scope.user.id))

    socket
    |> assign(:box, box)
    |> assign(:online, Boxes.online?(box.id))
    |> assign(:envs, visible)
    |> assign(
      :away,
      Enum.filter(Environments.away_from_box(box.id), &(admin? or &1.user_id == scope.user.id))
    )
    |> assign(:summary, Capacity.box_summary(box, envs))
    |> assign(:ops, if(admin?, do: Operations.recent_box_operations(box.id, 10), else: []))
    |> assign(:orphans, if(admin?, do: Environments.orphans(box.id), else: []))
    |> sync_form(box)
    |> assign(:running, Enum.count(envs, &running?/1))
    |> assign(:move_peers, Boxes.move_peers(box))
    |> assign(:drain, if(box.placement_state == "draining", do: Foreman.Moves.drain_status(box)))
    |> assign(:reboot_waiting, if(box.reboot_plan, do: Reboots.waiting_for(box), else: 0))
    |> assign(:target_version, Releases.target_version(box))
    |> assign(:fleet_version, box.arch && Releases.fleet_version(box.arch))
  end

  # What a reboot would suspend first.
  defp running?(env),
    do:
      env.desired_state == "running" and
        env.observed_state in ~w(running partial starting creating pending)

  defp sync_form(socket, box) do
    saved = form_params(box)

    if saved == socket.assigns[:form_saved],
      do: socket,
      else: assign(socket, form: to_form(saved, as: :box), form_saved: saved)
  end

  defp form_params(box) do
    %{
      "capacity_policy" => box.capacity_policy,
      "cpu_threshold" => box.cpu_threshold,
      "memory_threshold" => box.memory_threshold,
      "owner_user_id" => box.owner_user_id,
      "shared_user_ids" => box.shared_user_ids,
      "desired_agent_version" => box.desired_agent_version,
      "accepts_moves" => box.accepts_moves
    }
  end

  @impl true
  def handle_event("save", %{"box" => params}, socket) do
    params = Map.put_new(params, "shared_user_ids", [])

    case Boxes.update_box(
           socket.assigns.current_scope,
           socket.assigns.box,
           Map.put(params, "name", socket.assigns.box.name)
         ) do
      {:ok, _box} ->
        {:noreply, socket |> put_flash(:info, "Saved.") |> assign(:form_saved, nil) |> load()}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :form, to_form(%{cs | action: :update}, as: :box))}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_event("reboot_dialog", _params, socket),
    do: {:noreply, assign(socket, :reboot_dialog, true)}

  def handle_event("close_reboot", _params, socket),
    do: {:noreply, assign(socket, :reboot_dialog, false)}

  def handle_event("reboot", %{"mode" => mode}, socket) when mode in ["now", "suspend"] do
    box = socket.assigns.box
    socket = assign(socket, :reboot_dialog, false)

    case Reboots.request(socket.assigns.current_scope, box, String.to_existing_atom(mode)) do
      {:ok, %{reboot_plan: %{"op_id" => nil}}} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Suspending #{box.name}'s environments. It reboots once they're done."
         )
         |> load()}

      {:ok, _box} ->
        {:noreply,
         socket
         |> put_flash(:info, "Rebooting #{box.name}. It'll be back once its agent rejoins.")
         |> load()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reboot_error(box, reason))}
    end
  end

  def handle_event("cancel_reboot", _params, socket) do
    box = socket.assigns.box

    case Reboots.cancel(socket.assigns.current_scope, box) do
      {:ok, _box} ->
        {:noreply,
         socket
         |> put_flash(:info, "#{box.name} won't reboot. Its suspended environments are resuming.")
         |> load()}

      {:error, :sent} ->
        {:noreply, put_flash(socket, :error, "#{box.name} is already rebooting.")}

      {:error, _} ->
        {:noreply, load(socket)}
    end
  end

  def handle_event("run", %{"type" => type}, socket)
      when type in ["box.inventory", "box.stats", "box.gc"] do
    box = socket.assigns.box

    case Agents.run_box_command(socket.assigns.current_scope, box, type) do
      {:ok, _op} ->
        {:noreply, socket |> put_flash(:info, "Sent to #{box.name}.") |> load()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event(event, _params, socket) when event in ["drain", "undrain"] do
    fun = if event == "drain", do: &Foreman.Moves.drain/2, else: &Foreman.Moves.undrain/2

    case fun.(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, _box} -> {:noreply, load(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event(event, _params, socket) when event in ["cordon", "uncordon"] do
    fun = if event == "cordon", do: &Boxes.cordon/2, else: &Boxes.uncordon/2

    case fun.(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, _box} -> {:noreply, load(socket)}
      {:error, _} -> {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event("retry_agent_update", _params, socket) do
    case Boxes.retry_agent_update(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, box} ->
        {:noreply, socket |> put_flash(:info, "Sending #{box.name} the agent again.") |> load()}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  def handle_event("revoke", _params, socket) do
    case Boxes.revoke(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, box} ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           "Revoked #{box.name}. Its agent is disconnected and can't reconnect."
         )
         |> push_navigate(to: ~p"/boxes")}

      {:error, _} ->
        {:noreply, socket}
    end
  end

  defp reboot_error(box, :cannot_restart),
    do: "#{box.name}'s agent can't reboot it; run its install command again."

  defp reboot_error(box, :offline), do: "#{box.name} is offline."
  defp reboot_error(box, :already), do: "#{box.name} is already waiting to reboot."
  defp reboot_error(_box, _reason), do: "Only admins can do that."

  @impl true
  def handle_info({:box_metrics, _box_id, point}, socket) do
    {:noreply, socket |> assign(:latest, point) |> maybe_load_metrics(point.at)}
  end

  # box.stats also stores environment samples; they show up with the next
  # bucket, like the box's own.
  def handle_info({:box_stats, box_id}, %{assigns: %{box: %{id: box_id}}} = socket),
    do: {:noreply, socket |> load() |> maybe_load_metrics(System.system_time(:second))}

  def handle_info({:box_stats, _other}, socket), do: {:noreply, socket}
  def handle_info(_message, socket), do: {:noreply, load(socket)}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      width="full"
    >
      <:breadcrumb navigate={~p"/boxes"}>Boxes</:breadcrumb>
      <:breadcrumb>{@box.name}</:breadcrumb>

      <.header>
        {@box.name}
        <:subtitle>
          {@box.hostname || "Never connected"}<span :if={@box.arch}> · {@box.arch}</span><span :if={
            @box.agent_version
          }> · {agent_label(@box, @target_version)}</span><span :if={vm_label(@box.vm)}> · {vm_label(
            @box.vm
          )}</span>
        </:subtitle>
        <:actions>
          <.badge :if={@summary.contention} color="amber">Contention</.badge>
          <.badge :if={Boxes.cordoned?(@box)}>
            {if @box.placement_state == "draining", do: "Draining", else: "Cordoned"}
          </.badge>
          <.box_status online={@online} revoked={@box.revoked_at != nil} />
        </:actions>
      </.header>

      <.box_vm_alert box={@box} />
      <.box_firewall_alert box={@box} />
      <p :if={is_boolean(@box.firewall_block_lan)} class="text-sm text-ink-2">
        Guest LAN policy: {if @box.firewall_block_lan,
          do: "Block private networks",
          else: "Allow private networks"}
      </p>
      <.box_reboot_alert box={@box} can_reboot={Scope.admin?(@current_scope) and @online} />
      <.callout :if={@drain} kind="info" id="box-draining">
        <%= if @drain.left == 0 do %>
          <p class="font-medium">Drained</p>
          <p class="mt-1">
            Nothing is on {@box.name} now, and nothing new goes on it. It's safe to reboot or work on. End the drain to have its environments come back.
          </p>
        <% else %>
          <p class="font-medium">Draining</p>
          <p class="mt-1">
            {@drain.left} {if @drain.left == 1, do: "environment", else: "environments"} left, {@drain.moving} moving now. Each goes to the box that suits it best, and comes back once the drain ends.
          </p>
          <ul :if={@drain.stuck != []} class="mt-2 list-disc pl-5 text-xs">
            <li :for={stuck <- @drain.stuck}>
              <span class="font-mono">{stuck.slug}</span> can't move: {stuck.reason}
            </li>
          </ul>
        <% end %>
        <:actions :if={Scope.admin?(@current_scope)}>
          <.button size="sm" variant="ghost" phx-click="undrain">End the drain</.button>
        </:actions>
      </.callout>

      <.callout :if={@box.placement_state == "cordoned"} kind="info" id="box-cordoned">
        <p class="font-medium">Cordoned</p>
        <p class="mt-1">
          No new environments go on {@box.name}. Ones that prefer it go on another box for now. What's on it keeps running and can be started and stopped.
        </p>
        <:actions :if={Scope.admin?(@current_scope)}>
          <.button size="sm" variant="ghost" phx-click="uncordon">Uncordon</.button>
        </:actions>
      </.callout>
      <.callout :if={@box.reboot_plan} kind="info" id="box-reboot-plan">
        <%= if @box.reboot_plan["op_id"] do %>
          <p class="font-medium">Rebooting {@box.name}</p>
          <p class="mt-1">
            Its suspended environments resume once it's back.
          </p>
        <% else %>
          <p class="font-medium">Suspending environments before the reboot</p>
          <p class="mt-1">
            Waiting for {@reboot_waiting} {if @reboot_waiting == 1,
              do: "environment",
              else: "environments"} to be saved to disk. {@box.name} reboots once they're done, and they resume when it's back.
          </p>
        <% end %>
        <:actions :if={Scope.admin?(@current_scope) and is_nil(@box.reboot_plan["op_id"])}>
          <.button size="sm" variant="ghost" phx-click="cancel_reboot">Don't reboot</.button>
          <.button size="sm" phx-click="reboot" phx-value-mode="now" disabled={not @online}>
            Reboot now
          </.button>
        </:actions>
      </.callout>

      <.modal
        :if={@reboot_dialog}
        id="reboot-modal"
        show
        on_cancel={JS.push("close_reboot")}
      >
        <h2 id="reboot-modal-title" class="text-lg font-semibold text-ink">Reboot {@box.name}?</h2>
        <%= if @running == 0 do %>
          <p class="mt-1 text-sm text-ink-2">
            No environments are running on it. It'll be back once its agent rejoins.
          </p>
          <div class="mt-6 flex justify-end gap-2">
            <.button variant="ghost" phx-click="close_reboot">Cancel</.button>
            <.button phx-click="reboot" phx-value-mode="now">Reboot</.button>
          </div>
        <% else %>
          <p class="mt-1 text-sm text-ink-2">
            {@running} {if @running == 1, do: "environment is", else: "environments are"} running on it.
          </p>
          <div class="mt-5 grid gap-3">
            <div class="rounded-xl p-4 ring-1 ring-line">
              <.button variant="primary" phx-click="reboot" phx-value-mode="suspend">
                Suspend them, then reboot
              </.button>
              <p class="mt-2 text-sm text-ink-2">
                Their memory is saved to disk first. They pick up where they left off once the box is back, with their processes still running.
              </p>
            </div>
            <div class="rounded-xl p-4 ring-1 ring-line">
              <.button variant="ghost" phx-click="reboot" phx-value-mode="now">
                Reboot without suspending
              </.button>
              <p class="mt-2 text-sm text-ink-2">
                They stop, and start again from scratch once the box is back.
              </p>
            </div>
          </div>
        <% end %>
      </.modal>

      <.callout
        :if={@box.failed_agent_version && @box.failed_agent_version == @target_version}
        kind="warning"
        id="agent-update-failed"
      >
        <p class="font-medium">
          Agent {@box.failed_agent_version} didn't come up on this box twice, so it isn't sent again.
        </p>
        <p class="mt-0.5">
          The box went back to {@box.agent_version || "its previous agent"}. Its journal (<code>journalctl -u foreman-agent</code>) says why.
        </p>
        <:actions :if={Scope.admin?(@current_scope)}>
          <.button size="sm" phx-click="retry_agent_update">Retry</.button>
        </:actions>
      </.callout>

      <section id="usage" class="space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <nav id="range-picker" class="segmented" aria-label="Time range">
            <.link
              :for={range <- Metrics.ranges()}
              patch={~p"/boxes/#{@box.id}?range=#{range}"}
              aria-current={to_string(range == @range)}
            >{range}</.link>
          </nav>
          <p class="flex items-center gap-2 text-xs text-ink-3">
            <span class={[
              "size-1.5 rounded-full",
              if(@online, do: "bg-success motion-safe:animate-pulse", else: "bg-line-strong")
            ]} />
            {if @online, do: "Live, every 5 seconds", else: "Box offline"}
          </p>
        </div>
        <ForemanWeb.BoxCharts.usage box={@box} series={@series} envs={@env_series} latest={@latest} />
      </section>

      <div class="card-grid grid-cols-1 lg:grid-cols-[minmax(0,1fr)_20rem]">
        <div class="card-grid min-w-0 grid-cols-1 content-start">
          <.panel title="Capacity">
            <:subtitle>
              <%= if @box.vm && @box.vm["default_cpus"] do %>
                Provisioned counts running VMs at their boot size and queued starts at their expected size.
              <% else %>
                This agent reports no VM defaults. Foreman estimates allocation from limits, repo requirements or recent usage.
              <% end %>
            </:subtitle>
            <div class="grid gap-4 sm:grid-cols-2">
              <.capacity_bar
                label="CPU used"
                value={@summary.used_cpus}
                max={@summary.cpus}
                unit=" cores"
                threshold={Capacity.used_threshold(@box.cpu_threshold)}
              />
              <.capacity_bar
                label="CPU provisioned"
                value={@summary.provisioned_cpus}
                max={@summary.cpus}
                unit=" cores"
                threshold={@box.cpu_threshold}
              />
              <.capacity_bar
                label="Memory used"
                value={@summary.used_memory_mb}
                max={@summary.memory_mb}
                unit=" GiB"
                format={&gib/1}
                threshold={Capacity.used_threshold(@box.memory_threshold)}
              />
              <.capacity_bar
                label="Memory provisioned"
                value={@summary.provisioned_memory_mb}
                max={@summary.memory_mb}
                unit=" GiB"
                format={&gib/1}
                threshold={@box.memory_threshold}
              />
              <.capacity_bar
                :if={@summary.disk_mb}
                label="Disk used"
                value={@summary.disk_mb - (@summary.disk_free_mb || 0)}
                max={@summary.disk_mb}
                unit=" GiB"
                format={&gib/1}
                threshold={0.9}
              />
            </div>
          </.panel>

          <.panel title="Environments" padded={false} id="box-environments">
            <div :if={@envs != []} class="overflow-x-auto">
              <table class="w-full text-sm">
                <thead class="border-b border-line text-left text-xs text-ink-3">
                  <tr>
                    <th class="px-5 py-2 font-medium">Environment</th>
                    <th class="px-3 py-2 font-medium">State</th>
                    <th class="px-3 py-2 text-right font-medium">CPUs</th>
                    <th class="px-3 py-2 text-right font-medium">Memory</th>
                    <th class="hidden px-5 py-2 font-medium sm:table-cell">Counted from</th>
                  </tr>
                </thead>
                <tbody class="divide-y divide-line">
                  <tr :for={env <- @envs}>
                    <td class="whitespace-nowrap px-5 py-2.5">
                      <.link
                        navigate={~p"/environments/#{env.id}"}
                        class="font-mono font-medium text-ink hover:text-accent-ink"
                      >{env.slug}</.link>
                    </td>
                    <td class="px-3 py-2.5">
                      <div class="flex flex-wrap items-center gap-1.5">
                        <.state_badge state={env.observed_state} size="sm" />
                        <.oom_badge env={env} />
                      </div>
                    </td>
                    <% p = Capacity.provisioned(env, env.repo) %>
                    <td class="px-3 py-2.5 text-right tabular-nums">
                      {Float.round(p.cpus * 1.0, 1)}
                    </td>
                    <td class="whitespace-nowrap px-3 py-2.5 text-right tabular-nums">
                      {gib(p.memory_mb)} GiB
                    </td>
                    <td class="hidden px-5 py-2.5 text-xs text-ink-2 sm:table-cell">
                      {source(p.source)}
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
            <p :if={@envs == []} class="px-5 py-6 text-sm text-ink-3">No environments on this box.</p>
          </.panel>

          <.panel :if={@away != []} title="Away from this box" id="away-from-box" padded={false}>
            <ul class="divide-y divide-line">
              <li :for={env <- @away} class="flex items-center justify-between gap-3 px-5 py-2.5">
                <.link
                  navigate={~p"/environments/#{env.id}"}
                  class="font-mono text-sm text-ink hover:underline"
                >
                  {env.slug}
                </.link>
                <span class="text-xs text-ink-3">on {env.box.name}</span>
              </li>
            </ul>
          </.panel>

          <.callout :if={@orphans != []} kind="warning" id="orphans">
            This box has environments Foreman has no record of: {Enum.join(@orphans, ", ")}. They keep running; remove them on the box with docker compose down if they're not wanted.
          </.callout>

          <.panel :if={Scope.admin?(@current_scope)} title="Box operations" id="box-operations">
            <:actions>
              <.button
                size="sm"
                variant="ghost"
                phx-click="run"
                phx-value-type="box.inventory"
                disabled={not @online}
              >Refresh</.button>
              <.button
                size="sm"
                variant="ghost"
                phx-click="run"
                phx-value-type="box.gc"
                disabled={not @online}
                data-confirm="Prune dangling images, old build cache and unused anonymous volumes on this box?"
              >Prune</.button>
              <.button
                :if={@box.placement_state in ["active", "cordoned"]}
                size="sm"
                variant="ghost"
                phx-click="drain"
                disabled={not @online}
                data-confirm={"Drain #{@box.name}? Its environments move to other boxes, a couple at a time, and come back once the drain ends. Running ones stop, move and start again, unless they can keep their memory."}
              >Drain</.button>
              <.button
                :if={@box.placement_state == "active"}
                size="sm"
                variant="ghost"
                phx-click="cordon"
                data-confirm={"Cordon #{@box.name}? No new environments go on it until it's uncordoned. What's on it keeps running."}
              >Cordon</.button>
              <.button
                :if={@box.can_restart}
                size="sm"
                variant="ghost"
                phx-click="reboot_dialog"
                disabled={not @online or not is_nil(@box.reboot_plan)}
              >Reboot</.button>
            </:actions>
            <ul :if={@ops != []} class="-m-5 divide-y divide-line">
              <li :for={op <- @ops} class="flex items-center justify-between gap-3 px-5 py-2.5">
                <span class="text-sm text-ink">{action_label(op.action)}</span>
                <span class="flex items-center gap-3">
                  <span :if={op.error} class="max-w-xs truncate text-xs text-danger">{op.error}</span>
                  <.op_status status={op.status} />
                </span>
              </li>
            </ul>
            <p :if={@ops == []} class="text-sm text-ink-3">None yet.</p>
          </.panel>
        </div>

        <aside class="card-grid min-w-0 grid-cols-1 content-start">
          <.panel title="Moves" id="box-moves">
            <dl class="space-y-2.5">
              <.fact term="Takes moves at">
                {Boxes.move_address(@box) || "Nowhere: it has no tailnet address"}
              </.fact>
              <.fact term="Moves with memory to and from">
                {if @move_peers == [],
                  do: "No other box",
                  else: Enum.map_join(@move_peers, ", ", & &1.name)}
              </.fact>
            </dl>
            <p class="mt-3 text-xs text-ink-3">
              A running environment moves with its memory only between boxes with the same CPU, kernel, guest image and agent. To any other box it moves with its disks, and starts again there.
            </p>
          </.panel>

          <.panel title="Settings">
            <%= if Scope.admin?(@current_scope) do %>
              <.form for={@form} id="box-settings" phx-submit="save" class="space-y-4">
                <.input
                  field={@form[:capacity_policy]}
                  type="select"
                  label="Past capacity"
                  options={[
                    {"Allow, and show contention", "allow"},
                    {"Ask to confirm", "warn"},
                    {"Refuse", "refuse"}
                  ]}
                />
                <div>
                  <div class="grid grid-cols-2 gap-3">
                    <.input
                      field={@form[:cpu_threshold]}
                      type="number"
                      step="0.05"
                      min="0.1"
                      max="16"
                      label="CPU threshold"
                    />
                    <.input
                      field={@form[:memory_threshold]}
                      type="number"
                      step="0.05"
                      min="0.1"
                      max="4"
                      label="Memory threshold"
                    />
                  </div>
                  <p class="mt-1.5 text-xs text-ink-3">
                    Fractions of capacity; past 1 overcommits. Idle VMs cost little CPU, but a box out of memory kills a VM.
                  </p>
                </div>
                <.input
                  field={@form[:owner_user_id]}
                  type="select"
                  label="Owner"
                  options={Enum.map(@users, &{&1.login, &1.id})}
                />
                <fieldset>
                  <legend class="label">Shared with</legend>
                  <input type="hidden" name="box[shared_user_ids][]" value="" />
                  <div class="space-y-2">
                    <label
                      :for={user <- Enum.reject(@users, &(&1.id == @box.owner_user_id))}
                      class="flex items-center gap-2 text-sm text-ink"
                    >
                      <input
                        type="checkbox"
                        class="checkbox"
                        name="box[shared_user_ids][]"
                        value={user.id}
                        checked={user.id in @box.shared_user_ids}
                      />
                      {user.login}
                    </label>
                  </div>
                  <p
                    :if={Enum.all?(@users, &(&1.id == @box.owner_user_id))}
                    class="text-xs text-ink-3"
                  >
                    Nobody else has signed in yet.
                  </p>
                  <p class="mt-1.5 text-xs text-ink-3">
                    People it's shared with can run environments here. Anyone with Docker on a box can read every environment's secrets on it.
                  </p>
                </fieldset>
                <div>
                  <.input
                    field={@form[:accepts_moves]}
                    type="checkbox"
                    label="Take environments moved off other boxes"
                  />
                  <p class="mt-1.5 text-xs text-ink-3">
                    When a box is drained, its environments can move here, whoever they belong to. It doesn't share the box for new environments.
                  </p>
                </div>
                <.input
                  field={@form[:desired_agent_version]}
                  label="Pin the agent version"
                  placeholder={
                    if @fleet_version,
                      do: "Follow this control plane (#{@fleet_version})",
                      else: "Follow this control plane"
                  }
                />
                <.button type="submit" size="sm">Save</.button>
              </.form>
            <% else %>
              <dl class="space-y-2.5">
                <.fact term="Past capacity">{@box.capacity_policy}</.fact>
                <.fact term="CPU threshold">{round(@box.cpu_threshold * 100)}%</.fact>
                <.fact term="Memory threshold">{round(@box.memory_threshold * 100)}%</.fact>
              </dl>
            <% end %>
          </.panel>

          <.panel :if={Scope.admin?(@current_scope)} title="Danger zone">
            <p class="text-sm text-ink-2">
              Revoking deletes the agent's key and drops its connection. Its environments stay on the box until you remove them.
            </p>
            <.button
              variant="danger_outline"
              size="sm"
              class="mt-3"
              phx-click="revoke"
              data-confirm={"Revoke #{@box.name}?"}
            >Revoke box</.button>
          </.panel>
        </aside>
      </div>
    </Layouts.app>
    """
  end

  defp source(:booted), do: "size at boot"
  defp source(:configured), do: "cold boot size"
  defp source(:limits), do: "limits"
  defp source(:host_requirements), do: "hostRequirements"
  defp source(:observed), do: "observed average"
  defp source(_), do: "not measured yet"

  defp agent_label(box, target) do
    if target in [nil, box.agent_version, box.failed_agent_version],
      do: "agent #{box.agent_version}",
      else: "agent #{box.agent_version}, updating to #{target}"
  end

  # How the box runs environment VMs: under its own KVM, or nested (it's a
  # VM itself), and whether new disks are reflinks or full copies.
  defp vm_label(%{"ready" => true} = vm) do
    where = if vm["nested"], do: "VMs nested", else: "VMs on KVM"
    if vm["reflink"], do: where, else: where <> ", full-copy disks"
  end

  defp vm_label(_vm), do: nil
end
