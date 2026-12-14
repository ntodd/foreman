defmodule Foreman.GitHubReqCompareTest do
  use ExUnit.Case, async: false

  alias Foreman.GitHub.Client.Req, as: GitHubReq

  setup do
    previous = Application.get_env(:foreman, :github_req_options, [])
    Application.put_env(:foreman, :github_req_options, plug: {Req.Test, __MODULE__}, retry: false)
    on_exit(fn -> Application.put_env(:foreman, :github_req_options, previous) end)
  end

  defp answer(body) do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/repos/acme/storefront/compare/abc123...main"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, JSON.encode!(body))
    end)
  end

  test "says how the branches compare and which files changed, renames by both names" do
    answer(%{
      "status" => "ahead",
      "ahead_by" => 3,
      "behind_by" => 0,
      "files" => [
        %{"filename" => "lib/app.ex", "status" => "modified"},
        %{"filename" => "mix.lock", "status" => "modified"},
        %{
          "filename" => ".devcontainer/Dockerfile",
          "previous_filename" => "Dockerfile",
          "status" => "renamed"
        }
      ]
    })

    assert GitHubReq.compare("ghs_x", "acme/storefront", "abc123", "main") ==
             {:ok,
              %{
                status: "ahead",
                ahead_by: 3,
                behind_by: 0,
                files: ["lib/app.ex", "mix.lock", ".devcontainer/Dockerfile", "Dockerfile"],
                file_count: 3
              }}
  end

  test "an answer without the list of files says so" do
    answer(%{"status" => "identical", "ahead_by" => 0, "behind_by" => 0})

    assert {:ok, %{ahead_by: 0, behind_by: 0, files: nil}} =
             GitHubReq.compare("ghs_x", "acme/storefront", "abc123", "main")
  end
end
