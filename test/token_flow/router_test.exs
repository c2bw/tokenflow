defmodule TokenFlow.RouterTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias TokenFlow.Call
  alias TokenFlow.Router
  alias TokenFlow.Store

  @token String.duplicate("t0ken-", 6)
  @zero %{"input" => 0, "cache_write" => 0, "cache_read" => 0, "output" => 0}
  @status %{
    readers: %{claude: :ok, codex: :not_found, agy: {:failing, :unexpected_format}},
    store: :ok,
    importing?: false
  }
  @readers %{
    "claude" => %{"state" => "ok"},
    "codex" => %{"state" => "not_found"},
    "agy" => %{"state" => "failing", "reason" => "unexpected_format"}
  }

  # Stands in for the store or the collector and answers every call as told.
  defmodule Fake do
    use GenServer

    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call(_request, _from, :never), do: {:noreply, :never}

    def handle_call(_request, _from, {:after, delay, reply} = state) do
      Process.sleep(delay)
      {:reply, reply, state}
    end

    def handle_call(_request, _from, reply), do: {:reply, reply, reply}
  end

  defp fake(reply), do: start_supervised!({Fake, reply}, id: make_ref())

  defp opts(more) do
    defaults = [token_hash: :crypto.hash(:sha256, @token), collector: fake(@status)]
    Router.init(Keyword.merge(defaults, more))
  end

  defp request(opts, method, path, headers \\ [{"authorization", "Bearer " <> @token}]) do
    conn = %{conn(method, path) | req_headers: headers}
    conn = Router.call(conn, opts)

    assert get_resp_header(conn, "content-type") == ["application/json"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert Enum.filter(conn.resp_headers, fn {name, _} -> name =~ "access-control" end) == []

    # A reply to HEAD has no body.
    body = if method == :head, do: nil, else: Jason.decode!(conn.resp_body)
    {conn.status, body, conn}
  end

  defp reply(opts, method, path) do
    {status, body, _} = request(opts, method, path)
    {status, body}
  end

  # A store that must not be asked.
  defp untouched, do: opts(store: :no_store, collector: :no_collector)

  describe "/health" do
    test "needs no token and does not ask the store" do
      opts = opts(store: :no_store)
      assert {200, %{"status" => "ok"} = body, _} = request(opts, :get, "/health", [])
      assert map_size(body) == 1
    end

    test "is ok during an import and with a reader that fails" do
      opts = opts(store: :no_store, collector: fake(%{@status | importing?: true}))
      assert {200, %{"status" => "ok"}, _} = request(opts, :get, "/health", [])
    end

    test "is failing without a reason when counts cannot be stored" do
      collector = fake(%{@status | store: {:failing, :enospc}})
      opts = opts(store: :no_store, collector: collector)
      assert {503, body, _} = request(opts, :get, "/health", [])
      assert body == %{"status" => "failing"}
    end

    test "is failing when the collector is down or too slow" do
      for collector <- [:no_collector, fake(:never)] do
        opts = opts(store: :no_store, collector: collector, timeout: 50)
        assert {503, %{"status" => "failing"}, _} = request(opts, :get, "/health", [])
      end
    end

    test "allows only GET" do
      for method <- [:post, :put, :delete, :options] do
        {status, body, conn} = request(untouched(), method, "/health", [])
        assert {status, body} == {405, %{"error" => "method_not_allowed"}}
        assert get_resp_header(conn, "allow") == ["GET"]
      end

      assert {405, nil, _} = request(untouched(), :head, "/health", [])
    end
  end

  describe "the token" do
    test "is needed for everything under /v1, before any other check" do
      wrong = [
        [],
        [{"authorization", @token}],
        [{"authorization", "Bearer"}],
        [{"authorization", "Bearer "}],
        [{"authorization", "Basic " <> @token}],
        [{"authorization", "Bearer " <> @token <> "x"}],
        [{"authorization", "Bearer " <> String.slice(@token, 0..-2//1)}],
        [{"authorization", <<255, 32, 255>>}],
        [{"authorization", "Bearer " <> @token}, {"authorization", "Bearer " <> @token}]
      ]

      for headers <- wrong,
          {method, path} <- [
            {:get, "/v1/now"},
            {:get, "/v1/usage?range=1h"},
            {:get, "/v1/usage?range=nope"},
            {:post, "/v1/now"},
            {:get, "/v1/nothing"},
            {:get, "/v1"}
          ] do
        {status, body, conn} = request(untouched(), method, path, headers)
        assert {status, body} == {401, %{"error" => "unauthorized"}}
        assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
      end
    end

    test "is accepted with the scheme in any case" do
      opts = opts(store: fake({:ok, %{}}))

      for scheme <- ["Bearer", "bearer", "BEARER"] do
        headers = [{"authorization", "#{scheme} #{@token}"}]
        assert {200, _, _} = request(opts, :get, "/v1/now", headers)
      end
    end
  end

  describe "paths and methods" do
    test "an unknown path is not found" do
      for path <- ["/", "/nothing", "/health/x", "/v2/now"] do
        assert {404, %{"error" => "not_found"}, _} = request(untouched(), :get, path, [])
      end

      assert reply(untouched(), :get, "/v1/nothing") == {404, %{"error" => "not_found"}}
    end

    test "other methods on known paths are not allowed" do
      for path <- ["/v1/now", "/v1/usage"], method <- [:post, :delete] do
        assert reply(untouched(), method, path) == {405, %{"error" => "method_not_allowed"}}
      end
    end
  end

  describe "with a store" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      store = start_supervised!({Store, dir: dir, name: :"router_#{System.unique_integer()}"})
      at = System.system_time(:microsecond)

      call = %Call{
        harness: :claude,
        model: "model-a",
        at: at,
        input: 60,
        cache_write: 120,
        cache_read: 7,
        output: 30
      }

      :ok = Store.commit([call], %{}, store)
      %{opts: opts(store: store)}
    end

    test "/v1/now has the rates and the readers", %{opts: opts} do
      before = System.os_time(:second)
      assert {200, body} = reply(opts, :get, "/v1/now")

      assert %{"at" => at, "rates" => rates, "readers" => @readers} = body
      assert %{"store" => %{"state" => "ok"}, "importing" => false} = body
      assert map_size(body) == 5
      assert at in before..System.os_time(:second)

      assert rates == %{
               "claude" => %{"input" => 6.0, "output" => 1.0},
               "codex" => %{"input" => 0.0, "output" => 0.0},
               "agy" => %{"input" => 0.0, "output" => 0.0},
               "pi" => %{"input" => 0.0, "output" => 0.0}
             }
    end

    test "/v1/usage has the totals, the bars and the readers", %{opts: opts} do
      assert {200, body} = reply(opts, :get, "/v1/usage?range=1h")

      assert %{"range" => "1h", "bar_seconds" => 120, "from" => from, "to" => to} = body
      assert %{"totals" => totals, "bars" => bars, "readers" => @readers} = body
      assert %{"store" => %{"state" => "ok"}, "importing" => false} = body
      assert map_size(body) == 10
      assert to - from == 3_600

      counts = %{"input" => 60, "cache_write" => 120, "cache_read" => 7, "output" => 30}
      assert totals == %{"claude" => counts, "codex" => @zero, "agy" => @zero, "pi" => @zero}

      assert body["models"] ==
               %{
                 "claude" => [Map.put(counts, "model", "model-a")],
                 "codex" => [],
                 "agy" => [],
                 "pi" => []
               }

      assert Enum.map(bars, & &1["start"]) == Enum.to_list(from..(to - 120)//120)
      assert Enum.all?(bars, &(Map.keys(&1) == ["harnesses", "models", "start"]))

      used = Enum.reject(bars, &(&1["harnesses"]["claude"] == @zero))
      assert [%{"harnesses" => %{"claude" => ^counts, "codex" => @zero}} = bar] = used
      assert bar["models"] == body["models"]
    end

    test "both say when the store is failing and when an import runs", %{opts: opts} do
      status = %{@status | store: {:failing, :enospc}, importing?: true}
      opts = %{opts | collector: fake(status)}

      for path <- ["/v1/now", "/v1/usage?range=1h"] do
        assert {200, body} = reply(opts, :get, path)
        assert body["store"] == %{"state" => "failing", "reason" => "enospc"}
        assert body["importing"] == true
      end
    end

    test "a missing or unknown range is refused", %{opts: opts} do
      for query <- ["", "?range=", "?range=2h", "?range[]=1h", "?range=%ff", "?range=%zz"] do
        assert reply(opts, :get, "/v1/usage" <> query) == {400, %{"error" => "unknown_range"}}
      end
    end
  end

  describe "/v1/backup" do
    test "makes a backup, only with the token and only by POST" do
      opts = opts(store: fake({:ok, "2026-12-28T123456Z"}), collector: :no_collector)
      assert reply(opts, :post, "/v1/backup") == {201, %{"backup" => "2026-12-28T123456Z"}}

      assert {401, _, _} = request(untouched(), :post, "/v1/backup", [])

      for method <- [:get, :put, :delete] do
        assert {405, %{"error" => "method_not_allowed"}, conn} =
                 request(untouched(), method, "/v1/backup")

        assert get_resp_header(conn, "allow") == ["POST"]
      end
    end

    test "may take longer than other requests" do
      opts = opts(store: fake({:after, 100, {:ok, "name"}}), timeout: 10)
      assert {201, _} = reply(opts, :post, "/v1/backup")
    end

    test "says only the kind of a failure" do
      for {reason, expected} <- [
            {:eexist, {409, %{"error" => "backup_exists"}}},
            {{:secret, "SECRET-MARKER"}, {503, %{"error" => "unavailable"}}}
          ] do
        assert reply(opts(store: fake({:error, reason})), :post, "/v1/backup") == expected
      end

      assert {503, _} = reply(opts(store: :no_store), :post, "/v1/backup")
    end
  end

  describe "trouble" do
    @unavailable {503, %{"error" => "unavailable"}}

    for path <- ["/v1/now", "/v1/usage?range=1h"] do
      test "#{path}: a store that fails, is down or is too slow is unavailable" do
        down = fake(:ok)
        GenServer.stop(down)

        stores = [fake({:error, {:secret, "SECRET-MARKER"}}), down, fake(:never)]

        log =
          capture_log(fn ->
            for store <- stores do
              opts = opts(store: store, timeout: 50)
              assert reply(opts, :get, unquote(path)) == @unavailable
            end
          end)

        refute log =~ "SECRET-MARKER"
        # The reason of an exit would name the process that was called. Other
        # tests log at the same time, so only these are looked for.
        for store <- stores, do: refute(log =~ inspect(store))
      end
    end

    for {path, reply} <- [
          {"/v1/now", {:ok, %{}}},
          {"/v1/usage?range=1h", {:ok, %{bar: 120}}}
        ] do
      test "#{path}: the store and the collector share the time to answer in" do
        store = fake({:after, 700, unquote(Macro.escape(reply))})
        opts = opts(store: store, collector: fake(:never), timeout: 1_000)
        started = System.monotonic_time(:millisecond)

        assert reply(opts, :get, unquote(path)) == @unavailable
        # One time for each would be 1,700.
        assert System.monotonic_time(:millisecond) - started < 1_500
      end
    end

    test "a collector that is down or too slow is unavailable" do
      for collector <- [:no_collector, fake(:never)] do
        opts = opts(store: fake({:ok, %{}}), collector: collector, timeout: 50)
        assert reply(opts, :get, "/v1/now") == @unavailable
      end
    end

    test "a reply that cannot be encoded is a plain 500 that leaks nothing" do
      opts = opts(store: fake({:ok, %{"claude" => {"SECRET-MARKER"}}}))

      log =
        capture_log(fn ->
          assert reply(opts, :get, "/v1/now") == {500, %{"error" => "internal"}}
        end)

      assert log =~ "HTTP: request failed (Protocol.UndefinedError)"
      refute log =~ "SECRET-MARKER"
    end

    test "an unexpected error is a plain 500 that leaks nothing" do
      opts = opts(store: fake("SECRET-MARKER"))

      log =
        capture_log(fn ->
          assert reply(opts, :get, "/v1/now") == {500, %{"error" => "internal"}}
        end)

      assert log =~ "HTTP: request failed (WithClauseError)"
      refute log =~ "SECRET-MARKER"
      refute log =~ @token
    end
  end
end
