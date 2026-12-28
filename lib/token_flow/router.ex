defmodule TokenFlow.Router do
  @moduledoc """
  Answers the HTTP requests, all with JSON.

  `/health` says whether the service runs and can store counts. It asks only the
  collector, which also answers during a long import, and says nothing about the
  reason. Everything under `/v1` needs the token.

  Replies and the log get nothing internal: a failure may hold file content or
  the request with its token.

  ## Options

    * `:token_hash` - `TokenFlow.Config.token_hash/1` of the token, required.
    * `:store` - the store, `TokenFlow.Store` by default.
    * `:collector` - the collector, `TokenFlow.Collector` by default.
    * `:timeout` - the milliseconds to wait for the two together, 5,000 by
      default. A backup may take longer.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias TokenFlow.Collector
  alias TokenFlow.Config
  alias TokenFlow.Store

  @impl true
  def init(opts) do
    opts =
      Keyword.validate!(opts, [:token_hash, store: Store, collector: Collector, timeout: 5_000])

    _required = Keyword.fetch!(opts, :token_hash)
    Map.new(opts)
  end

  @impl true
  def call(conn, opts) do
    # Only the sending is outside of the `try`, so that there is only ever one
    # reply.
    {status, headers, body} =
      try do
        encode(route(conn, conn.path_info, opts))
      catch
        kind, reason -> encode(failed(kind, reason, __STACKTRACE__))
      end

    headers = [{"content-type", "application/json"}, {"cache-control", "no-store"} | headers]

    conn
    |> merge_resp_headers(headers)
    |> send_resp(status, body)
  end

  defp encode({status, headers, body}), do: {status, headers, Jason.encode_to_iodata!(body)}

  defp route(conn, ["health"], opts), do: get(conn, fn -> health(opts) end)

  # The token comes first, so that without it nothing is learnt.
  defp route(conn, ["v1" | path], opts) do
    if authorized?(conn, opts.token_hash),
      do: v1(conn, path, opts),
      else: {401, [{"www-authenticate", "Bearer"}], %{error: "unauthorized"}}
  end

  defp route(_conn, _path, _opts), do: error(404, "not_found")

  defp v1(conn, ["now"], opts), do: get(conn, fn -> now(opts) end)
  defp v1(conn, ["usage"], opts), do: get(conn, fn -> usage(range(conn), opts) end)
  defp v1(conn, ["backup"], opts), do: post(conn, fn -> backup(opts) end)
  defp v1(_conn, _path, _opts), do: error(404, "not_found")

  defp get(%{method: "GET"}, reply), do: reply.()

  defp get(_conn, _reply),
    do: {405, [{"allow", "GET"}], %{error: "method_not_allowed"}}

  defp post(%{method: "POST"}, reply), do: reply.()

  defp post(_conn, _reply),
    do: {405, [{"allow", "POST"}], %{error: "method_not_allowed"}}

  defp health(opts) do
    # Less than the 5 seconds that the health check of the container waits.
    timeout = min(opts.timeout, 3_000)

    case ask(fn -> Collector.status(opts.collector, timeout) end) do
      %{store: :ok} -> ok(%{status: "ok"})
      _ -> {503, [], %{status: "failing"}}
    end
  end

  defp now(opts) do
    deadline = deadline(opts)

    with {:ok, rates} <- ask(fn -> Store.rates(opts.store, left(deadline)) end),
         {:ok, status} <- status(opts, deadline) do
      ok(Map.merge(status, %{at: System.os_time(:second), rates: rates}))
    else
      {:error, _} -> error(503, "unavailable")
    end
  end

  defp usage(range, opts) do
    deadline = deadline(opts)

    with {:ok, usage} <- ask(fn -> Store.usage(range, opts.store, left(deadline)) end),
         {:ok, status} <- status(opts, deadline) do
      {bar, usage} = Map.pop!(usage, :bar)
      ok(usage |> Map.put(:bar_seconds, bar) |> Map.merge(status))
    else
      {:error, :unknown_range} -> error(400, "unknown_range")
      {:error, _} -> error(503, "unavailable")
    end
  end

  # Without a limit, as the time depends on the size. Of a failure only the kind is
  # logged by the store.
  defp backup(opts) do
    case ask(fn -> Store.backup(opts.store) end) do
      {:ok, name} -> {201, [], %{backup: name}}
      {:error, :eexist} -> error(409, "backup_exists")
      {:error, _} -> error(503, "unavailable")
    end
  end

  # `nil` if there is none, or the query cannot be decoded.
  defp range(conn) do
    fetch_query_params(conn).query_params["range"]
  rescue
    Plug.Conn.InvalidQueryError -> nil
  end

  # How the readers and the store are doing, in both replies.
  defp status(opts, deadline) do
    ask(fn ->
      status = Collector.status(opts.collector, left(deadline))
      readers = Map.new(status.readers, fn {harness, state} -> {harness, state(state)} end)
      {:ok, %{readers: readers, store: state(status.store), importing: status.importing?}}
    end)
  end

  defp state({:failing, reason}), do: %{state: "failing", reason: reason}
  defp state(state), do: %{state: state}

  # The store and the collector share the time of one request.
  defp deadline(opts), do: System.monotonic_time(:millisecond) + opts.timeout
  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # The reason of an exit holds the call, and so it is dropped here.
  defp ask(fun) do
    fun.()
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp authorized?(conn, token_hash) do
    with [header] <- get_req_header(conn, "authorization"),
         [scheme, token] <- String.split(header, " ", parts: 2),
         "bearer" <- String.downcase(scheme, :ascii) do
      given = Config.token_hash(String.trim_leading(token, " "))
      Plug.Crypto.secure_compare(given, token_hash)
    else
      _ -> false
    end
  end

  # Only the name of the exception is logged.
  defp failed(kind, reason, stacktrace) do
    what =
      case Exception.normalize(kind, reason, stacktrace) do
        %module{} -> inspect(module)
        _ -> Atom.to_string(kind)
      end

    Logger.error("HTTP: request failed (#{what})")
    error(500, "internal")
  end

  defp ok(body), do: {200, [], body}
  defp error(status, name), do: {status, [], %{error: name}}
end
