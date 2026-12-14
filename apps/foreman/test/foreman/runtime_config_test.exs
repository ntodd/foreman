defmodule Foreman.RuntimeConfigTest do
  @moduledoc """
  Evaluates config/runtime.exs for :prod the way a release does, with the
  environment docs/setup/team.md gives the control plane.
  """
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  @env %{
    "SECRET_KEY_BASE" => String.duplicate("a", 64),
    "FOREMAN_ENCRYPTION_KEY" => Base.encode64(:crypto.strong_rand_bytes(32)),
    "DATABASE_URL" => "ecto://user:pass@ep-example.us-east-2.aws.neon.tech/foreman",
    "PHX_HOST" => "foreman.tail1234.ts.net",
    "DATABASE_PATH" => "/var/lib/foreman/foreman.db"
  }

  setup do
    keys =
      Map.keys(@env) ++
        ["FOREMAN_DB", "FOREMAN_TAILSCALE_DEPLOYMENT_TAG", "FOREMAN_ENCRYPTION_KEYS_RETIRED"] ++
        [
          "FOREMAN_TLS_PROXIES",
          "FOREMAN_TRUSTED_PROXIES",
          "DATABASE_SSL",
          "FOREMAN_FORCE_SSL",
          "FOREMAN_SECURE_COOKIES"
        ] ++
        ["FOREMAN_ALLOWED_ORG", "FOREMAN_BASE_URL", "FOREMAN_GITHUB_PRIVATE_KEY"] ++
        ["FOREMAN_GITHUB_PRIVATE_KEY_FILE", "FOREMAN_UPDATE_CHECK", "DATABASE_SSL_CACERTFILE"] ++
        ["FOREMAN_UPDATER", "FOREMAN_PREBUILD_MIN_FREE_DISK_GB", "FOREMAN_PREBUILD_REBUILD_HOUR"]

    saved_env = Map.new(keys, &{&1, System.get_env(&1)})
    saved_database = Application.get_env(:foreman, :database)

    on_exit(fn ->
      for {k, v} <- saved_env, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
      Application.put_env(:foreman, :database, saved_database)
    end)

    System.delete_env("FOREMAN_DB")
    System.delete_env("FOREMAN_ENCRYPTION_KEYS_RETIRED")
    System.put_env(@env)
    :ok
  end

  defp read_config, do: Config.Reader.read!(@runtime, env: :prod, target: :host)[:foreman]

  defp read_repo_config, do: read_config()[Foreman.Repo]

  test "FOREMAN_TRUSTED_PROXIES is read, and an entry that isn't one stops the boot" do
    Application.put_env(:foreman, :database, "postgres")
    System.put_env("FOREMAN_TRUSTED_PROXIES", "gateway, 172.16.0.0/12")
    assert read_config()[:trusted_proxies] == ["gateway", "172.16.0.0/12"]

    System.put_env("FOREMAN_TRUSTED_PROXIES", "172.16.0.0/40")
    assert_raise ArgumentError, ~r/FOREMAN_TRUSTED_PROXIES/, fn -> read_config() end
  end

  test "prebuilds' free disk and nightly hour have defaults, and take whole numbers" do
    Application.put_env(:foreman, :database, "postgres")
    System.delete_env("FOREMAN_PREBUILD_MIN_FREE_DISK_GB")
    System.delete_env("FOREMAN_PREBUILD_REBUILD_HOUR")
    assert %{prebuild_min_free_disk_gb: 64, prebuild_rebuild_hour: 8} = Map.new(read_config())

    System.put_env("FOREMAN_PREBUILD_MIN_FREE_DISK_GB", "100")
    System.put_env("FOREMAN_PREBUILD_REBUILD_HOUR", "3")
    assert %{prebuild_min_free_disk_gb: 100, prebuild_rebuild_hour: 3} = Map.new(read_config())

    for {name, value} <- [
          {"FOREMAN_PREBUILD_MIN_FREE_DISK_GB", "64GB"},
          {"FOREMAN_PREBUILD_REBUILD_HOUR", "24"}
        ] do
      System.put_env(name, value)
      assert_raise RuntimeError, ~r/#{name}/, fn -> read_config() end
      System.delete_env(name)
    end
  end

  test "TLS proxy ranges are configured independently of client-IP forwarding" do
    Application.put_env(:foreman, :database, "postgres")
    System.put_env("FOREMAN_TRUSTED_PROXIES", "10.0.0.0/8")
    System.delete_env("FOREMAN_TLS_PROXIES")
    assert read_config()[:tls_proxy_ranges] == []
    System.put_env("FOREMAN_TLS_PROXIES", "192.0.2.21")
    assert read_config()[:tls_proxy_ranges] == [{{192, 0, 2, 21}, 32}]
    System.put_env("FOREMAN_TLS_PROXIES", "bad")
    assert_raise ArgumentError, ~r/FOREMAN_TLS_PROXIES/, fn -> read_config() end
  end

  describe "on and off settings" do
    setup do
      Application.put_env(:foreman, :database, "postgres")
      :ok
    end

    # Each of these defaults to on; anything but an exact "true" used to
    # turn it off.
    test "take the usual spellings of true" do
      for value <- ["TRUE", "True", "1", "yes", "on"] do
        System.put_env("DATABASE_SSL", value)
        System.put_env("FOREMAN_FORCE_SSL", value)
        System.put_env("FOREMAN_SECURE_COOKIES", value)

        config = read_config()
        assert is_list(config[Foreman.Repo][:ssl]), "DATABASE_SSL=#{value}"
        assert config[:force_ssl], "FOREMAN_FORCE_SSL=#{value}"
        assert config[:secure_cookies], "FOREMAN_SECURE_COOKIES=#{value}"
      end
    end

    test "a configured database CA bundle keeps hostname and peer verification" do
      System.put_env("DATABASE_SSL_CACERTFILE", "/data/rds-bundle.pem")
      ssl = read_repo_config()[:ssl]
      assert ssl[:cacertfile] == ~c"/data/rds-bundle.pem"
      assert ssl[:verify] == :verify_peer
      assert ssl[:server_name_indication] == ~c"ep-example.us-east-2.aws.neon.tech"
      refute Keyword.has_key?(ssl, :cacerts)
    end

    test "still turn off with false" do
      System.put_env("DATABASE_SSL", "false")
      System.put_env("FOREMAN_UPDATE_CHECK", "0")
      System.put_env("FOREMAN_UPDATER", "false")

      config = read_config()
      assert config[Foreman.Repo][:ssl] == false
      refute config[:update_check]
      assert config[:updater] == false
    end

    test "a value that's neither stops the boot" do
      System.put_env("FOREMAN_FORCE_SSL", "ture")
      assert_raise RuntimeError, ~r/FOREMAN_FORCE_SSL/, fn -> read_config() end
    end
  end

  describe "an empty setting counts as unset" do
    setup do
      Application.put_env(:foreman, :database, "postgres")
      :ok
    end

    test "for the org, the base URL and the GitHub key" do
      key_file = Path.join(System.tmp_dir!(), "foreman-key-#{System.unique_integer([:positive])}")
      File.write!(key_file, "-----BEGIN KEY-----")
      on_exit(fn -> File.rm(key_file) end)

      System.put_env("FOREMAN_ALLOWED_ORG", "")
      System.put_env("FOREMAN_BASE_URL", " ")
      System.put_env("FOREMAN_GITHUB_PRIVATE_KEY", "")
      System.put_env("FOREMAN_GITHUB_PRIVATE_KEY_FILE", key_file)

      config = read_config()
      assert config[:allowed_org] == nil
      assert config[:base_url] == nil
      assert config[:github_app].private_key == "-----BEGIN KEY-----"
    end
  end

  test "a release built for Postgres uses DATABASE_URL without FOREMAN_DB set at runtime" do
    Application.put_env(:foreman, :database, "postgres")

    repo = read_repo_config()
    assert repo[:url] == @env["DATABASE_URL"]
    refute repo[:database]
  end

  test "a release built for SQLite uses DATABASE_PATH" do
    Application.put_env(:foreman, :database, "sqlite")
    System.delete_env("DATABASE_URL")

    repo = read_repo_config()
    assert repo[:database] == "/var/lib/foreman/foreman.db"
    refute repo[:url]
  end

  # The SQLite image given a team's settings would come up on an empty
  # database, and its tailnet sweep would delete every environment's device.
  test "a release built for SQLite refuses a DATABASE_URL" do
    Application.put_env(:foreman, :database, "sqlite")

    assert_raise RuntimeError, ~r/built for SQLite; use the -pg image/, fn ->
      read_repo_config()
    end

    System.put_env("DATABASE_URL", "")
    assert read_repo_config()[:database] == "/var/lib/foreman/foreman.db"
  end

  test "FOREMAN_DB at runtime that disagrees with the build is refused" do
    Application.put_env(:foreman, :database, "sqlite")
    System.put_env("FOREMAN_DB", "postgres")

    assert_raise RuntimeError, ~r/built for sqlite/, fn -> read_repo_config() end
  end

  test "an empty FOREMAN_DB counts as unset" do
    Application.put_env(:foreman, :database, "postgres")
    System.put_env("FOREMAN_DB", "")

    assert read_repo_config()[:url] == @env["DATABASE_URL"]
  end

  test "FOREMAN_TAILSCALE_DEPLOYMENT_TAG sets the deployment tag" do
    Application.put_env(:foreman, :database, "postgres")
    System.put_env("FOREMAN_TAILSCALE_DEPLOYMENT_TAG", "tag:foreman-dev")

    assert read_config()[:tailscale][:deployment_tag] == "tag:foreman-dev"
  end

  # A typo would leave the sweep off without saying so, and an auth key
  # with a tag the OAuth client doesn't own fails every create.
  test "a FOREMAN_TAILSCALE_DEPLOYMENT_TAG that isn't a tag is refused" do
    Application.put_env(:foreman, :database, "postgres")
    System.put_env("FOREMAN_TAILSCALE_DEPLOYMENT_TAG", "foreman-dev")

    assert_raise RuntimeError, ~r/FOREMAN_TAILSCALE_DEPLOYMENT_TAG/, fn -> read_config() end
  end

  defp vault_keys do
    Application.put_env(:foreman, :database, "postgres")
    {Foreman.Vault.Cipher, opts} = read_config()[Foreman.Vault][:ciphers][:default]
    opts[:keys]
  end

  test "FOREMAN_ENCRYPTION_KEY is the key everything is encrypted with" do
    assert vault_keys() == [Base.decode64!(@env["FOREMAN_ENCRYPTION_KEY"])]
  end

  # It would boot, and the first encryption (saving the GitHub App at
  # the end of setup, after the manifest code is spent) would fail.
  test "a FOREMAN_ENCRYPTION_KEY that isn't 32 bytes is refused" do
    for key <- [
          # SECRET_KEY_BASE's recipe, and `openssl rand -hex 32`
          Base.encode64(:crypto.strong_rand_bytes(48)),
          Base.encode16(:crypto.strong_rand_bytes(32)),
          Base.encode64(:crypto.strong_rand_bytes(16))
        ] do
      System.put_env("FOREMAN_ENCRYPTION_KEY", key)

      assert_raise RuntimeError, ~r/FOREMAN_ENCRYPTION_KEY is \d+ bytes, not 32/, fn ->
        vault_keys()
      end
    end
  end

  test "a FOREMAN_ENCRYPTION_KEY that isn't base64 is refused" do
    System.put_env("FOREMAN_ENCRYPTION_KEY", "not base64!")

    assert_raise RuntimeError, ~r/FOREMAN_ENCRYPTION_KEY isn't base64/, fn -> vault_keys() end
  end

  test "a trailing newline on FOREMAN_ENCRYPTION_KEY is ignored" do
    System.put_env("FOREMAN_ENCRYPTION_KEY", @env["FOREMAN_ENCRYPTION_KEY"] <> "\n")

    assert vault_keys() == [Base.decode64!(@env["FOREMAN_ENCRYPTION_KEY"])]
  end

  test "FOREMAN_ENCRYPTION_KEYS_RETIRED are kept for reading, after the current key" do
    old = for _ <- 1..2, do: :crypto.strong_rand_bytes(32)
    System.put_env("FOREMAN_ENCRYPTION_KEYS_RETIRED", Enum.map_join(old, ", ", &Base.encode64/1))

    assert vault_keys() == [Base.decode64!(@env["FOREMAN_ENCRYPTION_KEY"]) | old]
  end

  test "a retired key that isn't 32 bytes is refused" do
    System.put_env("FOREMAN_ENCRYPTION_KEYS_RETIRED", Base.encode64("short"))

    assert_raise RuntimeError, ~r/FOREMAN_ENCRYPTION_KEYS_RETIRED/, fn -> vault_keys() end
  end
end
