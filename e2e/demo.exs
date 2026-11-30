# A control plane full of made-up data, for the README screenshots: three
# boxes held online by stand-in agents, a few repos, and environments in
# different states. It uses its own database (tmp/demo) and leaves the dev
# one alone. Nothing runs: no Docker, no GitHub, no tailnet.
#
#   cd apps/foreman && PORT=4100 mix run --no-start ../../e2e/demo.exs
#
# DEMO=personal keeps only mona, her box and her environments: one person
# on one box, in tmp/demo-personal.
#
#   cd apps/foreman && DEMO=personal PORT=4101 mix run --no-start ../../e2e/demo.exs
#   node e2e/screenshots.mjs              (from the repo root, in another shell)
alias Foreman.{Accounts, Operations, Repo, Repos, Scope, Secrets}
alias Foreman.Boxes.Box
alias Foreman.Capacity.Tracker
alias Foreman.Environments.Environment
import Ecto.Query

personal = System.get_env("DEMO") == "personal"
root = Path.expand(if(personal, do: "../tmp/demo-personal", else: "../tmp/demo"), __DIR__)
File.rm_rf!(root)
File.mkdir_p!(root)

Application.load(:foreman)
Application.put_env(:foreman, :admins, ["mona"])
Application.put_env(:foreman, :allowed_users, ["mona", "jordan", "sam"])

Application.put_env(
  :foreman,
  Repo,
  Keyword.put(Application.get_env(:foreman, Repo), :database, Path.join(root, "foreman.db"))
)

Application.put_env(:phoenix, :serve_endpoints, true, persistent: true)
# Nothing to upgrade: the screenshots shouldn't show an update banner.
Application.put_env(:foreman, :update_check, false)
# Only so the UI shows the tailnet SSH command; nothing calls Tailscale.
Application.put_env(:foreman, :tailscale, %{
  client_id: "demo",
  client_secret: "demo",
  tailnet: "demo"
})

Application.put_env(
  :foreman,
  Oban,
  Keyword.merge(Application.get_env(:foreman, Oban), plugins: false, queues: false)
)

{:ok, _, _} = Ecto.Migrator.with_repo(Repo, &Ecto.Migrator.run(&1, :up, all: true, log: false))
Logger.configure(level: :info)
{:ok, _} = Application.ensure_all_started(:foreman)

now = DateTime.utc_now()
ago = fn minutes -> DateTime.add(now, -minutes * 60) end

user = fn login, name, email ->
  {:ok, user} =
    Accounts.sign_in_from_github(
      %{"id" => :erlang.phash2(login), "login" => login, "name" => name, "avatar_url" => nil},
      %{access_token: nil, refresh_token: nil},
      []
    )

  {:ok, user} =
    Accounts.update_preferences(Scope.for_user(user), %{"git_name" => name, "git_email" => email})

  user
end

mona = user.("mona", "Mona", "mona@acme.dev")
jordan = user.("jordan", "Jordan", "jordan@acme.dev")
sam = user.("sam", "Sam", "sam@acme.dev")
admin = Scope.for_user(mona)

repo = fn name, reqs ->
  {:ok, repo} =
    Repos.add_repo(admin, "acme/#{name}", %{
      devcontainer_path: ".devcontainer/devcontainer.json",
      host_requirements: reqs
    })

  repo
end

storefront = repo.("storefront", %{"cpus" => 4, "memory" => "8gb"})
api = repo.("api", %{"cpus" => 2, "memory" => "4gb"})
docs = repo.("docs", %{"cpus" => 1, "memory" => "2gb"})
mobile = repo.("mobile", %{"cpus" => 4, "memory" => "8gb"})
owner = Repos.get_owner_by_login("acme")

for {scope_name, subject, name, value} <- [
      {"owner", owner, "SENTRY_DSN", "https://demo@sentry.example/1"},
      {"owner", owner, "NPM_TOKEN", "npm_demo"},
      {"repo", storefront, "STRIPE_SECRET_KEY", "sk_test_demo"},
      {"repo", storefront, "DATABASE_URL", "postgres://postgres@db/storefront"},
      {"repo", api, "DATABASE_URL", "postgres://postgres@db/api"},
      {"user", mona, "OPENAI_API_KEY", "demo"},
      {"user", mona, "AWS_PROFILE", "dev"}
    ] do
  {:ok, _} = Secrets.put_secret(admin, scope_name, subject, %{"name" => name, "value" => value})
end

box = fn name, owner_user, hostname, arch, cpus, memory_gb, disk_gb, free_gb ->
  Repo.insert!(%Box{
    name: name,
    owner_user_id: owner_user.id,
    shared_user_ids: [],
    public_key: :crypto.strong_rand_bytes(32),
    agent_version: "0.1.0",
    protocol_version: ForemanProtocol.version(),
    hostname: hostname,
    os: "linux",
    arch: arch,
    vm: %{
      "ready" => true,
      "nested" => false,
      "reflink" => true,
      "default_cpus" => 4,
      "default_memory_mb" => 8_192,
      "host_cpus" => cpus,
      "host_memory_mb" => memory_gb * 1024
    },
    capacity: %{
      "cpus" => cpus,
      "memory_mb" => memory_gb * 1024,
      "disk_mb" => disk_gb * 1024,
      "disk_free_mb" => free_gb * 1024
    },
    can_restart: true,
    boot_id: Ecto.UUID.generate(),
    last_seen_at: now
  })
end

desktop = box.("desktop", mona, "mona-desktop", "x86_64", 16, 64, 1800, 1210)
box_a = box.("box-a", jordan, "box-a", "x86_64", 8, 32, 450, 290)
box_b = box.("box-b", sam, "box-b", "x86_64", 8, 32, 450, 310)

env = fn repo, index, owner_user, box, branch, state, minutes, extra ->
  services = Map.get(extra, :services, ["app", "db"])

  Repo.insert!(
    struct!(
      Environment,
      Map.merge(
        %{
          slug: "#{repo.name}-#{index}",
          index: index,
          repo_id: repo.id,
          user_id: owner_user.id,
          box_id: box.id,
          branch: branch,
          desired_state: if(state == "stopped", do: "stopped", else: "running"),
          observed_state: state,
          remote_user: "vscode",
          workspace_folder: "/workspaces/#{repo.name}",
          services: services,
          devcontainer_service: "app",
          created_once: true,
          inserted_at: ago.(minutes),
          updated_at: ago.(div(minutes, 3))
        },
        Map.delete(extra, :services)
      )
    )
  )
end

sf1 =
  env.(storefront, 1, mona, desktop, "main", "running", 60 * 26, %{
    services: ["app", "db", "redis", "worker"]
  })

sf2 =
  env.(storefront, 2, mona, desktop, "checkout-redesign", "running", 95, %{
    services: ["app", "db", "redis", "worker"],
    pending_restart: true,
    pending_changes: ["STRIPE_SECRET_KEY"]
  })

api1 = env.(api, 1, mona, desktop, "main", "running", 60 * 50, %{})
docs1 = env.(docs, 1, mona, desktop, "main", "stopped", 60 * 72, %{services: ["app"]})
_api2 = env.(api, 2, jordan, box_a, "rate-limits", "running", 60 * 5, %{})

_sf3 =
  env.(storefront, 3, jordan, box_a, "search", "creating", 2, %{
    services: ["app", "db", "redis", "worker"],
    remote_user: nil
  })

_api3 = env.(api, 3, sam, box_b, "main", "running", 60 * 30, %{})
_mobile1 = env.(mobile, 1, mona, desktop, "offline-sync", "partial", 60 * 8, %{})

_docs2 =
  env.(docs, 2, sam, box_b, "new-theme", "error", 40, %{
    services: ["app"],
    status_message: "devcontainer up failed: the build exited with code 1"
  })

build_log = fn env ->
  containers =
    for step <- ~w(Creating Created Starting Started),
        service <- env.services,
        do: " Container #{env.slug}-#{service}-1 #{step}\n"

  """
  #1 [internal] load build definition from Dockerfile
  #1 transferring dockerfile: 1.21kB done
  #1 DONE 0.0s

  #2 [internal] load metadata for mcr.microsoft.com/devcontainers/base:bookworm
  #2 DONE 0.6s

  #9 [dev_containers_target_stage 4/4] RUN ./devcontainer-features-install.sh
  #9 2.981 foreman: installed Tailscale 1.104.1 (amd64)
  #9 3.004 foreman: feature installed
  #9 DONE 3.4s

  #15 exporting to image
  #15 naming to docker.io/library/vsc-#{env.slug}-1f0c2a9b:latest done
  #15 DONE 0.4s
   Image vsc-#{env.slug}-1f0c2a9b Built
   Network #{env.slug}_default Creating
   Network #{env.slug}_default Created
  #{containers}Running the postCreateCommand from devcontainer.json...
  bin/setup
  == Installing dependencies ==
  == Preparing database ==
  == Done ==
  Running the postStartCommand from devcontainer.json...
  """
end

op = fn env, action, status, minutes, secs, log ->
  Operations.create!(%{
    id: Ecto.UUID.generate(),
    environment_id: env.id,
    box_id: env.box_id,
    user_id: env.user_id,
    action: action,
    command: action,
    status: status,
    log: log,
    dispatched_at: ago.(minutes),
    started_at: ago.(minutes),
    finished_at: DateTime.add(ago.(minutes), secs),
    inserted_at: ago.(minutes),
    updated_at: DateTime.add(ago.(minutes), secs)
  })
end

for e <- [sf1, api1, docs1] do
  op.(e, "create", "succeeded", div(DateTime.diff(now, e.inserted_at), 60), 74, build_log.(e))
end

op.(
  docs1,
  "stop",
  "succeeded",
  60 * 20,
  3,
  " Container docs-1-app-1 Stopping\n Container docs-1-app-1 Stopped\n"
)

op.(sf2, "create", "succeeded", 95, 81, build_log.(sf2))

if personal do
  others = [jordan.id, sam.id]
  Repo.delete_all(from o in Foreman.Operations.Operation, where: o.user_id in ^others)
  Repo.delete_all(from e in Environment, where: e.user_id in ^others)
  Repo.delete_all(from b in Box, where: b.owner_user_id in ^others)
end

# Prebuilds: storefront is ready on mona's box and building on jordan's,
# and api is ready on both of the others.
prebuild = fn repo, b, status, minutes, size_mb ->
  Repo.insert!(%Foreman.Prebuilds.Prebuild{
    repo_id: repo.id,
    box_id: b.id,
    branch: repo.default_branch,
    config_path: repo.devcontainer_path,
    status: status,
    size_mb: size_mb,
    built_at: if(status == "ready", do: ago.(minutes))
  })
end

prebuild.(storefront, desktop, "ready", 60 * 20, 3_890)

if not personal do
  prebuild.(storefront, box_a, "building", 3, nil)
  prebuild.(api, box_a, "ready", 60 * 50, 1_420)
  prebuild.(api, box_b, "ready", 60 * 49, 1_390)
end

# Stand-in agents: registered like a connected agent's channel process, so
# the boxes show as online. They drop whatever is sent to them, unless
# DEMO_AGENTS=answer: then they answer the lifecycle commands the way a
# box would, after DEMO_AGENT_DELAY_MS (default 800), for the browser
# checks that follow a flow through (e2e/maintenance.mjs).
defmodule Demo.Agent do
  alias ForemanProtocol.Event

  def run(box, answer?) do
    Foreman.Agents.register(box.id)
    loop(box.id, box.boot_id, answer?)
  end

  defp loop(box_id, boot, answer?) do
    receive do
      {:dispatch, cmd} when answer? -> loop(box_id, answer(box_id, cmd, boot), answer?)
      _ -> loop(box_id, boot, answer?)
    end
  end

  defp delay, do: String.to_integer(System.get_env("DEMO_AGENT_DELAY_MS", "800"))

  defp answer(box_id, %{type: "box.restart"} = cmd, _boot) do
    # Answers, then comes back on another boot: what a reboot looks like
    # to the control plane.
    next = Ecto.UUID.generate()

    later(fn ->
      result(box_id, cmd, %{"requested" => true})
      Process.sleep(2 * delay())

      event(box_id, "box.reboot", %{
        required: false,
        packages: [],
        can_restart: true,
        boot_id: next
      })
    end)

    next
  end

  defp answer(box_id, %{type: type} = cmd, boot) do
    case type do
      "env.suspend" ->
        later(fn ->
          result(box_id, cmd, %{
            "suspended" => true,
            "vm_size" => %{"cpus" => 4, "memory_mb" => 8192}
          })
        end)

      "env.start" ->
        later(fn -> result(box_id, cmd, %{"resumed" => true}) end)

      "env.create" ->
        later(fn -> result(box_id, cmd, %{"services" => ["app"], "devcontainer_service" => "app"}) end)

      type when type in ["env.stop", "env.secrets.write"] ->
        later(fn -> result(box_id, cmd, %{}) end)

      _ ->
        :ok
    end

    boot
  end

  defp later(fun) do
    spawn(fn ->
      Process.sleep(delay())
      fun.()
    end)
  end

  defp result(box_id, cmd, result),
    do: event(box_id, "op.result", %{op_id: cmd.op_id, status: "ok", result: result})

  defp event(box_id, type, payload) do
    {:ok, event} = Event.new(type, payload)
    Foreman.Agents.handle_event(box_id, event)
  end
end

answer? = System.get_env("DEMO_AGENTS") == "answer"

for b <- if(personal, do: [desktop], else: [desktop, box_a, box_b]) do
  spawn(fn -> Demo.Agent.run(b, answer?) end)
end

usage = %{
  sf1.id => %{cpu_percent: 212.0, memory_mb: 5_420},
  sf2.id => %{cpu_percent: 148.0, memory_mb: 4_870},
  api1.id => %{cpu_percent: 64.0, memory_mb: 2_310}
}

Tracker.record(desktop.id, %{capacity: desktop.capacity, environments: usage})

Foreman.Ports.record(desktop.id, %{
  sf1.id => [%{port: 3000, process: "node"}],
  sf2.id => [%{port: 3000, process: "node"}]
})

for {b, envs} <- [
      {box_a, %{cpu_percent: 230.0, memory_mb: 6_900}},
      {box_b, %{cpu_percent: 41.0, memory_mb: 1_820}}
    ] do
  live =
    Repo.all(from(e in Environment, where: e.box_id == ^b.id and e.observed_state == "running"))

  Tracker.record(b.id, %{capacity: b.capacity, environments: Map.new(live, &{&1.id, envs})})
end

# A week of box and environment metrics: a working-hours rhythm with
# noise and the odd build spike, every 5 seconds for the last day and
# every minute before that. Then a live sample every 5 seconds.
:rand.seed(:exsss, {7, 11, 13})
now = System.system_time(:second)

wave = fn at, cpus ->
  hour = rem(div(at, 3_600), 24)
  day = 0.5 + 0.5 * :math.sin((hour - 9) / 24 * 2 * :math.pi())
  spike = if rem(div(at, 300), 37) == 0, do: 55, else: 0
  cpu = min(4 + 30 * day + :rand.uniform() * 9 + spike, 99.0)
  {Float.round(cpu, 1), Float.round(cpu / 100 * cpus * (0.9 + :rand.uniform() * 0.3), 2)}
end

box_sample = fn b, at, mem_frac ->
  cap = b.capacity
  {cpu, load} = wave.(at, cap["cpus"])
  total = cap["memory_mb"]
  disk = cap["disk_mb"]
  grown = (now - at) / (7 * 86_400) * 18_000

  %{
    box_id: b.id,
    at: at,
    cpu_percent: cpu,
    load1: load,
    memory_total_mb: total,
    memory_used_mb: round(total * (mem_frac + cpu / 1_000)),
    swap_total_mb: 2_048,
    swap_used_mb: 0,
    disk_total_mb: disk,
    disk_used_mb: round(disk - cap["disk_free_mb"] - grown)
  }
end

times = Enum.to_list((now - 7 * 86_400)..(now - 86_400)//60) ++ Enum.to_list((now - 86_400)..now//5)

for {b, mem_frac} <- [{desktop, 0.28}, {box_a, 0.41}, {box_b, 0.18}], not personal or b.id == desktop.id do
  times
  |> Enum.map(&box_sample.(b, &1, mem_frac))
  |> Enum.chunk_every(2_000)
  |> Enum.each(&Repo.insert_all(Foreman.Metrics.BoxMetric, &1))

  live_envs =
    Repo.all(from(e in Environment, where: e.box_id == ^b.id and e.observed_state == "running"))

  env_times = Enum.to_list((now - 7 * 86_400)..(now - 86_400)//300) ++ Enum.to_list((now - 86_400)..now//30)

  live_envs
  |> Enum.with_index()
  |> Enum.flat_map(fn {e, i} ->
    share = 0.55 / (i + 1)

    Enum.map(env_times, fn at ->
      {cpu, _} = wave.(at, b.capacity["cpus"])

      %{
        box_id: b.id,
        env_id: e.id,
        slug: e.slug,
        at: at,
        cpu_percent: Float.round(cpu * share * b.capacity["cpus"], 1),
        memory_mb: round(b.capacity["memory_mb"] * mem_frac * share * (0.9 + :rand.uniform() * 0.1))
      }
    end)
  end)
  |> Enum.chunk_every(4_000)
  |> Enum.each(&Repo.insert_all(Foreman.Metrics.EnvMetric, &1))

  spawn(fn ->
    Stream.repeatedly(fn ->
      Process.sleep(5_000)
      at = System.system_time(:second)
      sample = box_sample.(b, at, mem_frac) |> Map.delete(:box_id)
      Foreman.Metrics.record_box(b.id, sample)
    end)
    |> Stream.run()
  end)
end

port = System.get_env("PORT", "4000")
IO.puts("demo control plane on http://localhost:#{port}, sign in at /dev/sign-in/mona")
IO.puts("DEMO_ENV_PENDING=/environments/#{sf2.id}")
IO.puts("DEMO_ENV_RUNNING=/environments/#{sf1.id}")
IO.puts("DEMO_BOX=/boxes/#{desktop.id}")
IO.puts("DEMO_REPO=/repos/#{storefront.id}")
Process.sleep(:infinity)
