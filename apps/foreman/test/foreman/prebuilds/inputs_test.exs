defmodule Foreman.Prebuilds.InputsTest do
  use ExUnit.Case, async: true

  alias Foreman.Prebuilds.Inputs

  @config ".devcontainer/devcontainer.json"

  test "the devcontainer config and everything in its folder are inputs" do
    for path <- [
          @config,
          ".devcontainer/Dockerfile",
          ".devcontainer/docker-compose.yml",
          ".devcontainer/scripts/post-create.sh"
        ] do
      assert Inputs.affects_build?(path, @config), path
    end
  end

  test "a config in a folder of its own counts the rest of .devcontainer too" do
    config = ".devcontainer/web/devcontainer.json"
    assert Inputs.affects_build?(".devcontainer/web/Dockerfile", config)
    assert Inputs.affects_build?(".devcontainer/docker-compose.yml", config)
  end

  test "a config at the repo's root counts the files next to it, not the whole repo" do
    assert Inputs.affects_build?(".devcontainer.json", ".devcontainer.json")
    assert Inputs.affects_build?("setup.sh", ".devcontainer.json")
    refute Inputs.affects_build?("lib/app.ex", ".devcontainer.json")
  end

  test "a lock file or build file anywhere in the repo is an input" do
    for path <- [
          "mix.lock",
          "apps/web/assets/package-lock.json",
          "yarn.lock",
          "frontend/pnpm-lock.yaml",
          "Gemfile.lock",
          "services/api/go.sum",
          "Cargo.lock",
          "uv.lock",
          "poetry.lock",
          "composer.lock",
          "bun.lockb",
          "Dockerfile",
          "docker/app.Dockerfile",
          "docker-compose.yml",
          "compose.yaml",
          ".tool-versions"
        ] do
      assert Inputs.affects_build?(path, @config), path
    end
  end

  test "source files aren't inputs" do
    for path <- ["lib/app.ex", "README.md", "assets/js/app.js", "mix.exs", "test/app_test.exs"] do
      refute Inputs.affects_build?(path, @config), path
    end
  end
end
