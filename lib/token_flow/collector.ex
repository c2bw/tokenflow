defmodule TokenFlow.Collector do
  @moduledoc """
  Runs the readers every few seconds and hands their calls to the store.

  A round runs in its own process, so that `status/1` answers at once also
  during a long import. There is never more than one. The next one starts an
  interval after the last one started, or at once if that one took longer.

  A round takes the positions from the store and keeps none for the next one,
  see `TokenFlow.Store.commit/3`. It hands calls and positions over together,
  about every 5,000 calls and after each reader, and ends at the first commit
  that fails.

  Of a harness with `*.jsonl` files, most rounds only look at those that are likely to
  have changed, see `TokenFlow.Listing`. Once a minute, and as long as something
  fails, a round goes through all of them.

  A position belongs to `"<harness>/<path below the root>"`, so it still fits when
  the folder is mounted elsewhere. A path that is not UTF-8 does not fit into the
  journal, so its key is `"<harness>//<path in Base64>"`. No other key looks like
  that, as no path below a root begins with a slash. In the first round and then once a day, a round
  ends by dropping the positions of files that are gone, as the store writes all
  positions with every commit.

  The first import, for which the store takes the calls of a year, ends with the first
  round that could hand over everything. A file that could not be read by then only
  has its calls of the last 30 days counted later.

  Trouble with the store is logged when it begins and when it ends. While it
  lasts, a round ends with an empty commit, which first writes what is pending.
  That it succeeds shows only that the store answers and has nothing pending,
  not that its disk works: with nothing pending, it writes nothing.

  A call that a reader had to skip is missing in the counts for good. So its
  harness counts as failing for an hour after the last one, with the reason
  `:skipped_calls`, although later rounds read it without trouble.

  Exceptions, exit reasons and error terms can hold file content, so none of
  them is logged. The log gets names of harnesses, modules, atoms and numbers, and
  of AGY also a file name, which is only an id. Paths of the others hold the names
  of projects.

  ## Options

    * `:store` - the store, `TokenFlow.Store` by default.
    * `:readers` - a list of `{harness, module, root}`, required.
    * `:interval` - the milliseconds between rounds, 5,000 by default.
    * `:full_look` - the milliseconds between two rounds that go through all files,
      60,000 by default.
    * `:report_skipped` - the milliseconds for which skipped calls are reported,
      an hour by default.
    * `:name` - a name to register, `TokenFlow.Collector` by default.
  """

  use GenServer

  require Logger

  alias TokenFlow.CrashReport
  alias TokenFlow.Listing
  alias TokenFlow.Readers.Shared
  alias TokenFlow.Store

  # A commit is made once this many calls are gathered.
  @commit_calls 5_000

  @no_calls %{calls: [], positions: %{}, count: 0}

  # How reading a harness went: `detail` and `first` are the name of an exception
  # and the path of the first file that failed, and `failed` is their number.
  # `skipped` is the number of calls that could not be understood.
  @good %{status: :ok, detail: nil, failed: 0, first: nil, skipped: 0}

  @day 86_400

  # A file that comes back after this long has no calls that are still counted.
  @forget_days 32

  @type reader_status :: :ok | :not_found | {:failing, atom()}

  @type status :: %{
          readers: %{atom() => reader_status()},
          store: :ok | {:failing, atom()},
          importing?: boolean()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts =
      Keyword.validate!(opts, [
        :readers,
        store: Store,
        interval: 5_000,
        full_look: 60_000,
        report_skipped: 3_600_000,
        name: __MODULE__
      ])

    {name, opts} = Keyword.pop!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns how each harness and the store are doing.

  Of a harness, `:not_found` means that its folder does not exist.
  `{:failing, reason}` means that not all of it could be read in the last round,
  where `:crashed` stands for a fault of the reader, or that calls were skipped
  within the last hour, with `:skipped_calls`.

  The store is failing if the last round could not hand over everything, with
  `:enospc` for a full disk, and `:crashed` if the store did not answer or the
  round itself died.

  `importing?` is true until the first round has ended.
  """
  @spec status(GenServer.server(), timeout()) :: status()
  def status(server \\ __MODULE__, timeout \\ 5_000),
    do: GenServer.call(server, :status, timeout)

  ## Process

  @impl true
  def init(opts) do
    # So that a round that dies does not take the collector with it, and so
    # that `terminate/2` can end the round.
    Process.flag(:trap_exit, true)
    readers = Keyword.fetch!(opts, :readers)

    statuses =
      Map.new(readers, fn {harness, _module, root} ->
        {harness, if(Shared.list(root) == {:error, :enoent}, do: :not_found, else: :ok)}
      end)

    state = %{
      store: opts[:store],
      readers: readers,
      interval: opts[:interval],
      full_look: opts[:full_look],
      report_skipped: opts[:report_skipped],
      # What the last full look at a harness found, as `{at, listing}`.
      listings: %{},
      statuses: statuses,
      # When a harness last had skipped calls.
      skipped_at: %{},
      # How the last round went for the store.
      store_status: :ok,
      # No round has ended yet.
      importing?: true,
      # When the positions were last looked through.
      pruned_at: nil,
      # The running round as `{pid, monitor, start}`.
      round: nil
    }

    send(self(), :round)
    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      readers: state.statuses,
      store: state.store_status,
      importing?: state.importing?
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info(:round, %{round: nil} = state) do
    started = now()

    prune? = state.pruned_at == nil or started - state.pruned_at >= @day * 1_000

    round = %{
      collector: self(),
      store: state.store,
      listings: if(prune?, do: %{}, else: listings(state, started)),
      readers: state.readers,
      store_failing?: state.store_status != :ok,
      prune?: prune?
    }

    # Linked, so that no round outlives a collector that is killed.
    {pid, monitor} = :erlang.spawn_opt(fn -> run_round(round) end, [:link, :monitor])
    {:noreply, %{state | round: {pid, monitor, started}}}
  end

  def handle_info({:harness, pid, harness, result}, %{round: {pid, _, _}} = state) do
    state = if result.skipped > 0, do: put_in(state.skipped_at[harness], now()), else: state
    result = with_skipped(result, state.skipped_at[harness], state.report_skipped)
    if result.status != state.statuses[harness], do: log_change(harness, result)
    {:noreply, put_in(state.statuses[harness], result.status)}
  end

  def handle_info({:store, pid, result}, %{round: {pid, _, _}} = state) do
    status = with {:error, reason} <- result, do: {:failing, reason}

    case {state.store_status, status} do
      {status, status} -> :ok
      {_, {:failing, reason}} -> Logger.error("Collector: the store is failing: #{reason}")
      {_, :ok} -> Logger.info("Collector: the store answers again, with nothing pending")
    end

    {:noreply, %{state | store_status: status}}
  end

  # A quick look keeps the time of the full one before it.
  def handle_info({:listing, pid, harness, look, listing}, %{round: {pid, _, started}} = state) do
    at = if look == :full, do: started, else: elem(state.listings[harness], 0)
    {:noreply, put_in(state.listings[harness], {at, listing})}
  end

  def handle_info({:pruned, pid}, %{round: {pid, _, started}} = state),
    do: {:noreply, %{state | pruned_at: started}}

  def handle_info({:DOWN, monitor, :process, _, reason}, %{round: {_, monitor, started}} = state) do
    Process.send_after(self(), :round, max(started + state.interval - now(), 0))
    state = %{state | round: nil, importing?: false}

    if reason == :normal do
      {:noreply, state}
    else
      Logger.error("Collector round died")
      {:noreply, %{state | store_status: {:failing, :crashed}}}
    end
  end

  # The exit of a round, which its monitor reports too.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{round: {pid, monitor, _}}) do
    # A link alone would not end it if the collector stops normally.
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^monitor, _, _, _} -> :ok
    end
  end

  def terminate(_reason, _state), do: :ok

  @impl true
  defdelegate format_status(status), to: CrashReport

  # Those that can be used for a quick look. After any trouble all files count, as
  # one that could not be read may not have changed lately.
  defp listings(%{store_status: :ok} = state, now) do
    for {harness, {at, listing}} <- state.listings,
        now - at < state.full_look,
        state.statuses[harness] in [:ok, {:failing, :skipped_calls}],
        into: %{},
        do: {harness, listing}
  end

  defp listings(_state, _now), do: %{}

  defp now, do: System.monotonic_time(:millisecond)

  # Any other trouble is named first.
  defp with_skipped(%{status: :ok} = result, at, report) when is_integer(at) do
    if now() - at < report, do: %{result | status: {:failing, :skipped_calls}}, else: result
  end

  defp with_skipped(result, _at, _report), do: result

  defp log_change(harness, %{status: :ok}),
    do: Logger.info("Collector: #{harness} is ok again")

  defp log_change(harness, %{status: :not_found}),
    do: Logger.info("Collector: the folder of #{harness} is not found")

  defp log_change(harness, %{status: {:failing, :skipped_calls}, skipped: skipped}) do
    calls = if skipped == 1, do: "1 call", else: "#{skipped} calls"
    Logger.warning("Collector: #{harness} is failing: skipped_calls, #{calls}")
  end

  defp log_change(harness, %{status: {:failing, reason}} = result) do
    detail = if result.detail, do: " (#{result.detail})", else: ""
    files = files(harness, result)
    Logger.warning("Collector: #{harness} is failing: #{reason}#{detail}#{files}")
  end

  # None if it was the folder that could not be read.
  defp files(_harness, %{failed: 0}), do: ""

  defp files(harness, %{failed: failed, first: first}) do
    files = if failed == 1, do: ", 1 file", else: ", #{failed} files"

    case {harness, failed} do
      {:agy, 1} -> "#{files}, #{name(first)}"
      {:agy, _} -> "#{files}, the first is #{name(first)}"
      _ -> files
    end
  end

  # A name can hold any bytes, also a new line.
  defp name(path) do
    name = Path.basename(path)
    if String.printable?(name), do: name, else: inspect(name, binaries: :as_strings)
  end

  ## Round

  # Nothing may escape, as the report of a crash would show the terms.
  defp run_round(round) do
    case safely(fn -> read_all(round) end) do
      {:ok, result} ->
        tell(round, {:store, self(), result})

      {:crashed, what} ->
        Logger.error("Collector round failed: #{what}")
        tell(round, {:store, self(), {:error, :crashed}})
    end
  end

  defp tell(round, message), do: send(round.collector, message)

  # Returns how the store did.
  defp read_all(%{store: store} = round) do
    with {:ok, positions} <- ask_store(fn -> Store.positions(store) end),
         {:ok, history?} <- ask_store(fn -> Store.importing_history?(store) end),
         round = Map.put(round, :history?, history?),
         {:ok, gone} <- read_harnesses(round, positions),
         :ok <- if(round.store_failing?, do: store_commit(store, [], %{}), else: :ok),
         :ok <- if(history?, do: finish_import(store), else: :ok) do
      if round.prune?, do: prune(round, gone), else: :ok
    end
  end

  defp finish_import(store) do
    with {:ok, :ok} <- ask_store(fn -> Store.finish_import(store) end), do: :ok
  end

  defp prune(round, gone) do
    with :ok <- if(gone == [], do: :ok, else: store_forget(round.store, gone)) do
      tell(round, {:pruned, self()})
      :ok
    end
  end

  # Returns the keys of the positions to drop, if this round looks for them.
  defp read_harnesses(round, positions) do
    Enum.reduce_while(round.readers, {:ok, []}, fn {harness, _, _} = reader, {:ok, gone} ->
      case read_harness(round, reader, positions) do
        {:ok, paths, batch, result, listing} ->
          # Before the commit: it says how the reading went, not the store.
          tell(round, {:harness, self(), harness, result})

          case commit(round.store, batch) do
            :ok ->
              # Only now, as a later quick look relies on all of this being read.
              with {look, listing} <- listing,
                   do: tell(round, {:listing, self(), harness, look, listing})

              gone = if round.prune?, do: gone(reader, paths, positions) ++ gone, else: gone
              {:cont, {:ok, gone}}

            error ->
              {:halt, error}
          end

        # A commit on the way failed. Not all was read, so only a failure or a
        # skipped call that was found says something about the harness.
        {:error, reason, result} ->
          if result.status != :ok or result.skipped > 0,
            do: tell(round, {:harness, self(), harness, result})

          {:halt, {:error, reason}}
      end
    end)
  end

  # Returns the files, what is left to commit, how the reading went and what was
  # found for a quick look, if any. If a
  # commit on the way fails, returns its reason and how the reading went until
  # then.
  defp read_harness(round, {_harness, _module, root} = reader, positions) do
    case Shared.list(root) do
      {:ok, _} -> read_files(round, reader, positions)
      {:error, :enoent} -> {:ok, [], @no_calls, %{@good | status: :not_found}, nil}
      {:error, reason} -> {:ok, [], @no_calls, %{@good | status: {:failing, reason}}, nil}
    end
  end

  defp read_files(round, {_harness, module, _root} = reader, positions) do
    case safely(fn -> look(reader, round) end) do
      {:ok, {paths, listing}} ->
        start = {:ok, paths, @no_calls, @good, listing}

        Enum.reduce_while(paths, start, fn path, {:ok, _, batch, result, _} ->
          key = key(reader, path)

          {read, skipped} = read_file(round.store, module, {path, key}, positions[key], batch, 0)
          result = %{result | skipped: result.skipped + skipped}

          case read do
            {:ok, batch} ->
              {:cont, {:ok, paths, batch, result, listing}}

            {:failed, batch, reason, detail} ->
              {:cont, {:ok, paths, batch, failed(result, path, reason, detail), listing}}

            {:error, reason} ->
              {:halt, {:error, reason, result}}
          end
        end)

      {:crashed, what} ->
        {:ok, [], @no_calls, %{@good | status: {:failing, :crashed}, detail: what}, nil}
    end
  end

  # Returns the files to read, and what a later quick look needs.
  defp look({harness, module, root}, round) do
    cond do
      not jsonl?(module) ->
        {Enum.to_list(module.files(root)), nil}

      listing = round.listings[harness] ->
        {paths, listing} = Listing.quick(listing)
        {paths, {:quick, listing}}

      true ->
        {paths, listing} = Listing.full(root, System.os_time(:second), round.history?)
        {paths, {:full, listing}}
    end
  end

  defp jsonl?(module),
    do: Code.ensure_loaded?(module) and function_exported?(module, :jsonl?, 0) and module.jsonl?()

  # The first failure gives the reason.
  defp failed(%{failed: 0} = result, path, reason, detail),
    do: %{result | status: {:failing, reason}, detail: detail, failed: 1, first: path}

  defp failed(result, _path, _reason, _detail), do: %{result | failed: result.failed + 1}

  defp key({harness, _module, root}, path) do
    relative = Path.relative_to(path, root)

    if String.valid?(relative),
      do: prefix(harness) <> relative,
      else: prefix(harness) <> "/" <> Base.url_encode64(relative)
  end

  # The path of the file that a key of this harness belongs to.
  defp path({harness, _module, root}, key) do
    relative =
      case String.replace_prefix(key, prefix(harness), "") do
        "/" <> encoded -> Base.url_decode64!(encoded)
        relative -> relative
      end

    Path.join(root, relative)
  end

  defp prefix(harness), do: "#{harness}/"

  # Reads on until the position stops changing. Returns the outcome and the number
  # of skipped calls.
  defp read_file(store, module, {path, key} = file, position, batch, skipped) do
    result =
      safely(fn ->
        case module.read(path, position) do
          {:ok, calls, next} when is_list(calls) and is_map(next) ->
            {:ok, calls, next, 0}

          {:ok, calls, next, skipped}
          when is_list(calls) and is_map(next) and is_integer(skipped) and skipped > 0 ->
            {:ok, calls, next, skipped}

          {:error, reason} when is_atom(reason) ->
            {:error, reason}
        end
      end)

    case result do
      {:ok, {:ok, _, ^position, _}} ->
        {{:ok, batch}, skipped}

      {:ok, {:ok, calls, next, more}} ->
        skipped = skipped + more

        batch = %{
          calls: [calls | batch.calls],
          positions: Map.put(batch.positions, key, next),
          count: batch.count + length(calls)
        }

        if batch.count < @commit_calls do
          read_file(store, module, file, next, batch, skipped)
        else
          case commit(store, batch) do
            :ok -> read_file(store, module, file, next, @no_calls, skipped)
            error -> {error, skipped}
          end
        end

      # The file changed or went away while it was read: the next round.
      {:ok, {:error, reason}} when reason in [:changed, :enoent] ->
        {{:ok, batch}, skipped}

      {:ok, {:error, reason}} ->
        {{:failed, batch, reason, nil}, skipped}

      {:crashed, what} ->
        {{:failed, batch, :crashed, what}, skipped}
    end
  end

  defp commit(_store, %{positions: positions}) when positions == %{}, do: :ok

  defp commit(store, batch),
    do: store_commit(store, batch.calls |> Enum.reverse() |> Enum.concat(), batch.positions)

  defp store_commit(store, calls, positions) do
    with {:ok, :ok} <- ask_store(fn -> Store.commit(calls, positions, store) end), do: :ok
  end

  # The positions of files that are gone and have no calls that could still count.
  # Without any files, the folder may just not be mounted.
  defp gone(_reader, [], _positions), do: []

  defp gone({harness, _module, _root} = reader, paths, positions) do
    listed = MapSet.new(paths, &key(reader, &1))
    limit = System.os_time(:microsecond) - @forget_days * @day * 1_000_000

    for {key, position} <- positions,
        String.starts_with?(key, prefix(harness)),
        key not in listed,
        old?(position["last_at"], limit),
        File.lstat(path(reader, key)) in [{:error, :enoent}, {:error, :enotdir}],
        do: key
  end

  defp old?(last_at, limit), do: is_nil(last_at) or last_at < limit

  defp store_forget(store, keys) do
    with {:ok, :ok} <- ask_store(fn -> Store.forget(keys, store) end), do: :ok
  end

  # Returns `{:ok, reply}`, or `{:error, atom}` if the store fails or is down.
  defp ask_store(fun) do
    case safely(fun) do
      {:ok, {:error, reason}} -> {:error, kind(reason)}
      {:ok, reply} -> {:ok, reply}
      {:crashed, _} -> {:error, :crashed}
    end
  end

  # Runs `fun`, and of a failure keeps only a name that is safe to log.
  defp safely(fun) do
    {:ok, fun.()}
  rescue
    error -> {:crashed, inspect(error.__struct__)}
  catch
    kind, _ -> {:crashed, Atom.to_string(kind)}
  end

  # A full disk is named also where TempoDB has it as the reason of another error.
  defp kind(reason) do
    cond do
      full_disk?(reason) -> :enospc
      is_atom(reason) -> reason
      match?({kind, _} when is_atom(kind), reason) -> elem(reason, 0)
      true -> :unknown
    end
  end

  defp full_disk?(:enospc), do: true
  defp full_disk?({_, %{reason: reason}}), do: full_disk?(reason)
  defp full_disk?(_reason), do: false
end
