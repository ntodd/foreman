import Config

# Runtime configuration, read from the environment. See docs/setup/ for
# what each deployment sets.

list = fn name ->
  name |> System.get_env("") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end

# A value, or nil when it's unset or empty: `FOREMAN_ALLOWED_ORG=` in an
# env file means no org, not an org named "".
present = fn name ->
  case System.get_env(name) do
    nil -> nil
    value -> if String.trim(value) == "", do: nil, else: value
  end
end

# On or off. Unset or empty takes the default; anything that isn't a
# spelling of true or false stops the boot, so a typo can't quietly turn
# a security setting off.
flag = fn name, default ->
  case name |> System.get_env("") |> String.trim() |> String.downcase() do
    "" -> default
    value when value in ~w(true 1 yes on) -> true
    value when value in ~w(false 0 no off) -> false
    value -> raise "#{name} must be true or false, got #{inspect(value)}"
  end
end

# A whole number. Unset or empty takes the default; anything else stops
# the boot.
whole_number = fn name, default ->
  case name |> System.get_env("") |> String.trim() do
    "" ->
      default

    value ->
      case Integer.parse(value) do
        {number, ""} when number >= 0 -> number
        _ -> raise "#{name} must be a whole number, got #{inspect(value)}"
      end
  end
end

if System.get_env("PHX_SERVER") do
  config :foreman, ForemanWeb.Endpoint, server: true
end

# HTTP/1.1 only. Foreman sits behind a TLS proxy and nothing it serves
# needs HTTP/2; see EEF-CVE-2026-105659 in mix.exs.
config :foreman, ForemanWeb.Endpoint,
  http: [
    port: String.to_integer(System.get_env("PORT", "4000")),
    http_2_options: [enabled: false]
  ]

if config_env() == :dev do
  config :foreman, ForemanWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        ~r"lib/foreman_web/router\.ex$"E,
        ~r"lib/foreman_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

# Settings every environment reads (dev and prod), with defaults that suit
# a single-user personal deployment.
if config_env() != :test do
  # Peers allowed to say who the client is (X-Forwarded-For), besides
  # loopback: addresses, CIDR ranges, or `gateway`. See ForemanWeb.ClientIP.
  trusted_proxies = list.("FOREMAN_TRUSTED_PROXIES")

  parse_proxies = fn name, entries ->
    try do
      ForemanWeb.ClientIP.parse_trusted(entries)
    rescue
      e in ArgumentError ->
        reraise ArgumentError, "#{name}: #{Exception.message(e)}", __STACKTRACE__
    end
  end

  parse_proxies.("FOREMAN_TRUSTED_PROXIES", trusted_proxies)

  config :foreman,
    trusted_proxies: trusted_proxies,
    tls_proxy_ranges: parse_proxies.("FOREMAN_TLS_PROXIES", list.("FOREMAN_TLS_PROXIES"))

  deployment_tag = System.get_env("FOREMAN_TAILSCALE_DEPLOYMENT_TAG", "")

  if deployment_tag != "" and not (deployment_tag =~ ~r/\Atag:[A-Za-z0-9][A-Za-z0-9-]{0,62}\z/) do
    raise "FOREMAN_TAILSCALE_DEPLOYMENT_TAG must look like tag:name, got #{inspect(deployment_tag)}"
  end

  admins = list.("FOREMAN_ADMINS")
  allowed_users = list.("FOREMAN_ALLOWED_USERS")
  allowed_org = present.("FOREMAN_ALLOWED_ORG")

  if admins == [] and (allowed_users != [] or allowed_org != nil) do
    IO.warn(
      "Foreman admits allowlisted users as members. Set FOREMAN_ADMINS to name an administrator."
    )
  end

  # Prebuilds don't start on a box with less free disk than this, and are
  # built again every night from this hour (UTC).
  rebuild_hour = whole_number.("FOREMAN_PREBUILD_REBUILD_HOUR", 8)

  if rebuild_hour > 23 do
    raise "FOREMAN_PREBUILD_REBUILD_HOUR must be an hour from 0 to 23, got #{rebuild_hour}"
  end

  config :foreman,
    prebuild_min_free_disk_gb: whole_number.("FOREMAN_PREBUILD_MIN_FREE_DISK_GB", 64),
    prebuild_rebuild_hour: rebuild_hour

  config :foreman,
    slug_style: if(System.get_env("FOREMAN_SLUG_STYLE") == "team", do: :team, else: :personal),
    admins: admins,
    allowed_users: allowed_users,
    allowed_org: allowed_org,
    git_base_url: System.get_env("FOREMAN_GIT_BASE_URL", "https://github.com"),
    agent_release_public_key: System.get_env("FOREMAN_AGENT_RELEASE_PUBLIC_KEY"),
    agent_release_dir: System.get_env("FOREMAN_AGENT_RELEASE_DIR"),
    github_app: %{
      app_id: System.get_env("FOREMAN_GITHUB_APP_ID"),
      client_id: System.get_env("FOREMAN_GITHUB_CLIENT_ID"),
      client_secret: System.get_env("FOREMAN_GITHUB_CLIENT_SECRET"),
      private_key:
        present.("FOREMAN_GITHUB_PRIVATE_KEY") ||
          (present.("FOREMAN_GITHUB_PRIVATE_KEY_FILE") &&
             File.read!(present.("FOREMAN_GITHUB_PRIVATE_KEY_FILE")))
    },
    tailscale: %{
      client_id: System.get_env("FOREMAN_TAILSCALE_CLIENT_ID"),
      client_secret: System.get_env("FOREMAN_TAILSCALE_CLIENT_SECRET"),
      tailnet: System.get_env("FOREMAN_TAILSCALE_TAILNET", "-"),
      tags: list.("FOREMAN_TAILSCALE_TAGS"),
      box_tags: list.("FOREMAN_TAILSCALE_BOX_TAGS"),
      deployment_tag: deployment_tag
    },
    tailnet_sweep: flag.("FOREMAN_TAILNET_SWEEP", true),
    update_check: flag.("FOREMAN_UPDATE_CHECK", true),
    # Off for a deployment something else replaces (a container service,
    # a deploy pipeline): admins still hear about releases, with nothing
    # to run from the Deployment page.
    updater: flag.("FOREMAN_UPDATER", true),
    update_repo: System.get_env("FOREMAN_UPDATE_REPO", "ntodd/foreman"),
    update_dir: System.get_env("FOREMAN_UPDATE_DIR", "/var/lib/foreman-update")
end

if config_env() == :prod do
  # The release was compiled for one database (config.exs), and its repo
  # can only talk to that one, so the build decides, not the environment.
  database = Application.get_env(:foreman, :database, "sqlite")

  runtime_db = System.get_env("FOREMAN_DB", "")

  if runtime_db not in ["", database] do
    raise "FOREMAN_DB is #{runtime_db}, but this release was built for #{database}; " <>
            "rebuild it with FOREMAN_DB=#{runtime_db} or unset FOREMAN_DB"
  end

  # The SQLite image started with a team's settings would come up healthy
  # on an empty database, and its tailnet sweep would delete every
  # environment's device.
  if database == "sqlite" and System.get_env("DATABASE_URL") not in [nil, ""] do
    raise "DATABASE_URL is set, but this release was built for SQLite; " <>
            "use the -pg image (or build with FOREMAN_DB=postgres), or unset DATABASE_URL"
  end

  if database == "postgres" do
    url = System.get_env("DATABASE_URL") || raise "DATABASE_URL is missing"
    host = URI.parse(url).host

    # TLS with certificate checks by default (Neon requires TLS).
    ssl =
      if flag.("DATABASE_SSL", true) do
        trust =
          case present.("DATABASE_SSL_CACERTFILE") do
            nil -> [cacerts: :public_key.cacerts_get()]
            file -> [cacertfile: String.to_charlist(file)]
          end

        [verify: :verify_peer, server_name_indication: String.to_charlist(host)] ++ trust
      else
        false
      end

    config :foreman, Foreman.Repo,
      url: url,
      ssl: ssl,
      pool_size: String.to_integer(System.get_env("POOL_SIZE", "10"))
  else
    config :foreman, Foreman.Repo,
      database: System.get_env("DATABASE_PATH", "/var/lib/foreman/foreman.db"),
      pool_size: String.to_integer(System.get_env("POOL_SIZE", "5"))
  end

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise "SECRET_KEY_BASE is missing; generate one with: mix phx.gen.secret"

  # 32 random bytes, base64. Encrypts secrets, tokens and keys at rest.
  #     openssl rand -base64 32
  # A key of another length would boot and fail at the first encryption.
  decode_key = fn name, value ->
    case Base.decode64(String.trim(value)) do
      {:ok, <<_::binary-size(32)>> = key} ->
        key

      {:ok, key} ->
        raise "#{name} is #{byte_size(key)} bytes, not 32; " <>
                "generate one with: openssl rand -base64 32"

      :error ->
        raise "#{name} isn't base64; generate one with: openssl rand -base64 32"
    end
  end

  encryption_key =
    System.get_env("FOREMAN_ENCRYPTION_KEY") ||
      raise "FOREMAN_ENCRYPTION_KEY is missing; generate one with: openssl rand -base64 32"

  # Older keys, comma-separated, kept for reading while
  # Foreman.Release.reencrypt() moves everything to the current one.
  retired_keys =
    System.get_env("FOREMAN_ENCRYPTION_KEYS_RETIRED", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&decode_key.("FOREMAN_ENCRYPTION_KEYS_RETIRED", &1))

  config :foreman, Foreman.Vault,
    ciphers: [
      default:
        {Foreman.Vault.Cipher,
         tag: "AES.GCM.V1",
         keys: [decode_key.("FOREMAN_ENCRYPTION_KEY", encryption_key) | retired_keys],
         iv_length: 12}
    ]

  host =
    present.("PHX_HOST") ||
      raise "PHX_HOST is missing (the tailnet host name, e.g. foreman.tail1234.ts.net)"

  # Listens on loopback by default: put `tailscale serve` in front of it
  # for HTTPS on the tailnet. Set FOREMAN_LISTEN_IP to the box's tailnet
  # address to listen there directly instead.
  {:ok, ip} =
    System.get_env("FOREMAN_LISTEN_IP", "127.0.0.1")
    |> String.to_charlist()
    |> :inet.parse_address()

  config :foreman,
    force_ssl: flag.("FOREMAN_FORCE_SSL", true),
    secure_cookies: flag.("FOREMAN_SECURE_COOKIES", true),
    # Overrides the https://PHX_HOST base URL agents and GitHub are given.
    base_url: present.("FOREMAN_BASE_URL")

  config :foreman, ForemanWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: ip],
    check_origin: [
      "https://" <> host
      | String.split(System.get_env("FOREMAN_EXTRA_ORIGINS", ""), ",", trim: true)
    ],
    secret_key_base: secret_key_base
end
