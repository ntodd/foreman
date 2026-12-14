defmodule Foreman.GitHub.Client do
  @moduledoc """
  The GitHub API calls Foreman makes. `Foreman.GitHub.Client.Req` is the
  real implementation; tests use a Mox mock.

  `app` is the GitHub App's credentials:
  `%{app_id:, client_id:, client_secret:, private_key:, slug:}`.
  """

  @type app :: map()
  @type tokens :: %{
          access_token: String.t(),
          refresh_token: String.t() | nil,
          expires_in: integer() | nil,
          refresh_token_expires_in: integer() | nil
        }

  @callback exchange_code(
              app,
              code :: String.t(),
              verifier :: String.t(),
              redirect_uri :: String.t()
            ) ::
              {:ok, tokens} | {:error, term()}
  @callback refresh_user_token(app, refresh_token :: String.t()) ::
              {:ok, tokens} | {:error, :bad_refresh_token | term()}
  @callback get_user(token :: String.t()) :: {:ok, map()} | {:error, term()}
  @doc """
  Whether the token's user is an active member of `org`. `{:ok, false}`
  only when GitHub says so; anything else that goes wrong is an error.
  """
  @callback org_membership(token :: String.t(), org :: String.t()) ::
              {:ok, boolean()} | {:error, term()}
  @type repository_selection :: [String.t()] | {:ids, [pos_integer(), ...]}
  @callback scope_user_token(
              app,
              token :: String.t(),
              target :: String.t(),
              repos :: repository_selection(),
              permissions :: map()
            ) ::
              {:ok, %{token: String.t(), expires_at: DateTime.t() | nil}} | {:error, term()}
  @callback list_installations(app) :: {:ok, [map()]} | {:error, term()}
  @callback installation_token(app, installation_id :: integer()) ::
              {:ok, String.t()} | {:error, term()}
  @doc "An installation token that reads `repos`' contents and nothing else."
  @callback repo_read_token(app, installation_id :: integer(), repos :: repository_selection()) ::
              {:ok, String.t()} | {:error, term()}
  @callback list_installation_repos(token :: String.t()) :: {:ok, [map()]} | {:error, term()}
  @callback user_installation_membership(String.t(), integer(), MapSet.t({integer(), String.t()})) ::
              {:ok, MapSet.t({integer(), String.t()})} | {:error, term()}

  @callback get_repo(token :: String.t(), full_name :: String.t()) ::
              {:ok, map()} | {:error, term()}
  @callback list_branches(token :: String.t(), full_name :: String.t()) ::
              {:ok, [String.t()]} | {:error, term()}
  @doc "Maximum raw devcontainer configuration accepted during repository discovery."
  def max_file_bytes, do: 256 * 1024

  @callback get_file(
              token :: String.t(),
              full_name :: String.t(),
              path :: String.t(),
              ref :: String.t() | nil
            ) ::
              {:ok, binary()} | {:error, :not_found | term()}
  @callback list_dir(token :: String.t(), full_name :: String.t(), path :: String.t()) ::
              {:ok, [map()]} | {:error, :not_found | term()}
  @doc """
  How `head` compares with `base`: `ahead_by` commits in `head` that
  aren't in `base`, `behind_by` the other way round, GitHub's `status`
  ("ahead", "behind", "diverged" or "identical"), and the paths of the
  files that changed (nil when GitHub didn't list them; it lists 300 at
  most). `{:error, :not_found}` when GitHub doesn't have one of them.
  """
  @callback compare(
              token :: String.t(),
              full_name :: String.t(),
              base :: String.t(),
              head :: String.t()
            ) ::
              {:ok,
               %{
                 required(:ahead_by) => non_neg_integer(),
                 required(:behind_by) => non_neg_integer(),
                 optional(:status) => String.t() | nil,
                 optional(:files) => [String.t()] | nil,
                 optional(:file_count) => non_neg_integer() | nil
               }}
              | {:error, :not_found | term()}
  @callback convert_manifest(code :: String.t()) :: {:ok, map()} | {:error, term()}
  @doc """
  Whose personal access token this is, the scopes a classic one carries
  (a fine-grained one reports none) and when it lapses.
  """
  @callback check_token(token :: String.t()) ::
              {:ok, %{login: String.t(), scopes: [String.t()], expires_at: DateTime.t() | nil}}
              | {:error, term()}
  @doc """
  Uploads a file to `repository_id`'s attachments, the store behind the
  images in issues and pull requests, and returns the asset's URL. GitHub
  takes personal access tokens here and refuses a GitHub App's with a 404.
  """
  @callback upload_attachment(
              token :: String.t(),
              repository_id :: pos_integer(),
              name :: String.t(),
              content_type :: String.t(),
              body :: binary()
            ) ::
              {:ok, String.t()} | {:error, {:http, integer(), String.t() | nil} | term()}
  @callback check_registry_pull(
              host :: String.t(),
              username :: String.t(),
              token :: String.t(),
              ref :: String.t()
            ) ::
              :ok | {:error, term()}

  def impl, do: Application.get_env(:foreman, :github_client, Foreman.GitHub.Client.Req)
end
