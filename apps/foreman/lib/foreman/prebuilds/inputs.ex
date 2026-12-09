defmodule Foreman.Prebuilds.Inputs do
  @moduledoc """
  Which changed files make a prebuild worth building again: the files its
  build depends on, as opposed to source files, which an environment
  fetches and compiles itself when it starts from the prebuild.

  They are the devcontainer config and everything in its folder (the
  Dockerfile, compose files, lifecycle scripts), and anywhere in the repo,
  dependency lock files, tool version files and Docker build files. To
  count another kind of file, add its name to one of the lists below.
  """

  # Dependency lock files, by name.
  @lock_files ~w(
    mix.lock package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml
    bun.lock bun.lockb deno.lock Gemfile.lock poetry.lock uv.lock Pipfile.lock
    pdm.lock Cargo.lock go.sum composer.lock Podfile.lock pubspec.lock
    packages.lock.json gradle.lockfile flake.lock
  )

  # Files that pick a language or tool version, by name.
  @tool_files ~w(
    .tool-versions mise.toml .mise.toml .nvmrc .node-version .ruby-version
    .python-version rust-toolchain rust-toolchain.toml
  )

  # Docker build files, by name.
  @docker_files [
    ~r/\ADockerfile(\..+)?\z/,
    ~r/\.Dockerfile\z/,
    ~r/\A(docker-)?compose(\..+)?\.ya?ml\z/,
    ~r/\A\.dockerignore\z/
  ]

  @doc "Whether a change to `path` affects a prebuild of the config at `config_path`."
  @spec affects_build?(String.t(), String.t()) :: boolean()
  def affects_build?(path, config_path) do
    name = Path.basename(path)

    name in @lock_files or name in @tool_files or
      Enum.any?(@docker_files, &Regex.match?(&1, name)) or
      in_config_folder?(path, config_path)
  end

  # The config's folder, and all of .devcontainer when the config is in
  # it (compose files and scripts are often a folder up). A config at the
  # repo's root has the files next to it, not the whole repo.
  defp in_config_folder?(path, config_path) do
    folder = Path.dirname(config_path)

    cond do
      path == config_path ->
        true

      folder == "." ->
        not String.contains?(path, "/")

      String.starts_with?(path, folder <> "/") ->
        true

      String.starts_with?(config_path, ".devcontainer/") ->
        String.starts_with?(path, ".devcontainer/")

      true ->
        false
    end
  end
end
