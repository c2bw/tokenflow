defmodule TokenFlow.ApplicationTest do
  # The service has the default names, so only one test can run it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias TokenFlow.Collector
  alias TokenFlow.Store

  @token String.duplicate("t0ken-", 6)

  setup_all do
    Mix.ensure_application!(:inets)
    {:ok, _} = Application.ensure_all_started(:inets)
    :ok
  end

  test "without settings the application starts no children" do
    assert Application.get_env(:token_flow, :settings) == nil
    assert Supervisor.which_children(TokenFlow.Supervisor) == []
  end

  test "the store starts first, then the collector, then the server" do
    assert [{Store, _}, {Collector, _}, {Bandit, _}] =
             TokenFlow.Application.children(settings("/nowhere"))
  end

  @tag :tmp_dir
  @tag :capture_log
  test "calls written by Claude are served over HTTP", %{tmp_dir: dir} do
    path = Path.join([dir, "claude", "project", "session.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, line("msg_1", 10, 1) <> line("msg_2", 20, 2))

    url = "http://127.0.0.1:#{serve(dir)}"

    assert {200, %{"status" => "ok"}} = get(url <> "/health", [])
    assert {401, _} = get(url <> "/v1/usage?range=1h", [])

    body = eventually(url <> "/v1/usage?range=1h", &(&1["totals"]["claude"]["input"] == 30))

    assert body["totals"]["claude"] ==
             %{"input" => 30, "cache_write" => 6, "cache_read" => 8, "output" => 3}

    assert body["readers"] == %{
             "claude" => %{"state" => "ok"},
             "codex" => %{"state" => "not_found"},
             "agy" => %{"state" => "not_found"},
             "pi" => %{"state" => "not_found"}
           }

    assert body["store"] == %{"state" => "ok"}
    assert is_boolean(body["importing"])
  end

  @tag :tmp_dir
  test "a malformed Authorization line leaves no token in the log", %{tmp_dir: dir} do
    log =
      capture_log(fn ->
        port = serve(dir)
        {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
        # Without the colon.
        request = "GET /v1/now HTTP/1.1\r\nHost: x\r\nAuthorization Bearer #{@token}\r\n\r\n"
        :ok = :gen_tcp.send(socket, request)

        assert {:ok, "HTTP/1.1 400" <> _} = :gen_tcp.recv(socket, 0, 5_000)
        # Bandit logs before it closes.
        assert drain(socket) == :closed
      end)

    refute log =~ @token
  end

  # Runs the service on the folders in `dir` and returns its port.
  defp serve(dir) do
    children = TokenFlow.Application.children(settings(dir))
    supervisor = start_supervised!(supervisor(children))

    {_, server, _, _} =
      Enum.find(Supervisor.which_children(supervisor), &match?({{Bandit, _}, _, _, _}, &1))

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    port
  end

  defp drain(socket) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, _} -> drain(socket)
      {:error, reason} -> reason
    end
  end

  # Port 0 is a free one. The settings themselves do not allow it.
  defp settings(dir) do
    %{
      token_hash: :crypto.hash(:sha256, @token),
      data_dir: Path.join(dir, "data"),
      bind: {127, 0, 0, 1},
      port: 0,
      interval: 5,
      claude_dir: Path.join(dir, "claude"),
      codex_dir: Path.join(dir, "codex"),
      agy_dir: Path.join(dir, "agy"),
      pi_dir: Path.join(dir, "pi")
    }
  end

  defp supervisor(children) do
    %{id: :service, start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}}
  end

  defp get(url, headers) do
    headers = for {name, value} <- headers, do: {~c"#{name}", ~c"#{value}"}
    request = {String.to_charlist(url), headers}
    {:ok, {{_, status, _}, _, body}} = :httpc.request(:get, request, [], body_format: :binary)
    {status, Jason.decode!(body)}
  end

  defp eventually(url, fun, tries \\ 200) do
    {200, body} = get(url, authorization: "Bearer " <> @token)

    cond do
      fun.(body) ->
        body

      tries == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(25)
        eventually(url, fun, tries - 1)
    end
  end

  defp line(id, input, output) do
    usage = %{
      "input_tokens" => input,
      "cache_creation_input_tokens" => 3,
      "cache_read_input_tokens" => 4,
      "output_tokens" => output
    }

    Jason.encode!(%{
      "type" => "assistant",
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "message" => %{"id" => id, "model" => "claude-test", "usage" => usage}
    }) <> "\n"
  end
end
