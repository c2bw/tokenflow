defmodule TokenFlow.Store do
  @moduledoc """
  Keeps the token counts in TempoDB, and in a journal how far each file was read.

  No call is lost or counted twice, whatever moment the process or the machine
  stops. For that, `commit/3` first writes the counts, their batch number and
  the new positions to a journal (`TokenFlow.Journal`), and then the counts and
  the number to TempoDB, which stores a batch as a whole or not at all. If it is
  not known whether a batch arrived, the newest number in TempoDB tells.

  ## Calls that come again

  The same call can be in several files: a forked session starts with a copy of
  the old one, and a file can move. So the store keeps a hash of the harness and
  id of each call that it counts, never the id itself, and drops a call whose hash
  it has. The hash is in the same batch as the count, so no stop can separate
  them. A call without an id is always counted.

  All hashes are in memory, read from TempoDB at the start. They stay for 32 days,
  which is longer than the 30 days for which TempoDB takes calls. The clock may
  have been ahead when hashes were read or forgotten. It is therefore noted from
  which time on all of them are known. If the clock then goes back, the next commit
  reads them again. Calls with an id from before that time are dropped, as they may
  have been counted. After the reading, that is only what TempoDB itself has let
  expire while the clock was ahead.

  ## The first import

  A new store takes calls of the last 365 days, until `finish_import/1`. As long as
  that lasts, which the journal notes, TempoDB keeps points for so long, and hashes
  a bit longer. After it both have their usual time, and of the older points
  only the hourly totals are left. TempoDB takes no older points from then on, so
  this cannot be repeated with the same data.

  ## Options

    * `:dir` - the data directory, required. It gets `db/` and `journal.json`.
    * `:name` - a name to register, `TokenFlow.Store` by default.
    * `:clock` - returns the time in Unix microseconds, for tests.
    * `:hook` - for tests: called with `:journaled` and `:written` after these
      steps of a commit.
    * `:import_history` - whether a new store takes the calls of a year, true by
      default.
    * `:db_options` - for tests: more options for TempoDB.

  ## Start

  A start settles what the last stop left open. It fails rather than count calls
  twice or go on without a part of the history:

    * `:damaged_journal` - the journal cannot be understood.
    * `:outdated_journal` - it is missing, or older than TempoDB.
    * `:missing_database` - TempoDB is gone, but the journal knows of batches.
    * `:outdated_database` - TempoDB lacks batches that it once had.

  ## A clock that was ahead

  What TempoDB let expire while the clock was ahead stays expired, also for new
  points, after the clock was corrected. It refuses such points, so they are
  dropped, and their number is logged. After a clock that was ahead by more than
  30 days this means all calls, until the time that it had shown less 30 days.
  TempoDB does this in its maintenance, every minute and on opening. It notes it on
  disk only when it deletes a file, so until then a new start takes it back.

  The batch numbers have a time too, which never goes back: it is the clock, but
  at least that of the number before, of the newest point in the batch, and the
  first that TempoDB takes. So a number never blocks a batch, and the newest
  number is the one with the highest time. If a number has expired, then the
  points of its batch are older than what TempoDB takes for `commits`. Such
  points are therefore dropped when an open batch is settled, as they may have
  been stored before.

  If TempoDB refuses a hash, the points of that time are dropped too.

  ## Stored

  Measurement `usage` has one point per batch, harness, model and window of 10
  seconds, with the tags `harness` and `model`. Points stay for 30 days, and
  their hourly totals for 365 days. Measurement `commits` has the batch numbers,
  and `seen` the hashes, each at the time of its call's window.
  """

  use GenServer, shutdown: 60_000

  require Logger

  alias TokenFlow.Backup
  alias TokenFlow.Call
  alias TokenFlow.CrashReport
  alias TokenFlow.Journal

  @microseconds 1_000_000
  @window 10
  @day 86_400
  @retention_days 30
  @seen_days 32
  @year_days 365
  # For the hashes during the first import, as long as any call of it counts.
  @seen_year_days 367

  # A call this close to its expiry is dropped too. It could expire on the way
  # to TempoDB, which would then refuse the whole batch.
  @margin 120

  # The most calls of one batch. Each adds at most two points, its counts and its
  # hash, and TempoDB takes 10,000 in one write.
  @batch_calls 2_500

  @max_count 2 ** 63 - 1
  @max_model_bytes 255

  @harnesses ~w(claude codex agy pi)
  @fields [:input, :cache_write, :cache_read, :output]
  @field_names Map.new(@fields, &{&1, Atom.to_string(&1)})
  @zero Map.new(@fields, &{&1, 0})

  # The seconds of a bar, and the number of bars.
  @ranges %{
    "5m" => {10, 30},
    "30m" => {60, 30},
    "1h" => {2 * 60, 30},
    "6h" => {10 * 60, 36},
    "24h" => {3_600, 24},
    "7d" => {6 * 3_600, 28},
    "30d" => {@day, 30},
    "1y" => {7 * @day, 52}
  }

  # The seconds over which `rates/2` takes the mean.
  @rate_seconds 30
  # A call that is older than this when it comes in is history, as in an import.
  @fresh_seconds 300

  @type counts :: %{
          input: non_neg_integer(),
          cache_write: non_neg_integer(),
          cache_read: non_neg_integer(),
          output: non_neg_integer()
        }

  @type model_counts :: %{
          model: String.t(),
          input: non_neg_integer(),
          cache_write: non_neg_integer(),
          cache_read: non_neg_integer(),
          output: non_neg_integer()
        }

  @typedoc ~S(Has all of `"claude"`, `"codex"`, `"agy"` and `"pi"`.)
  @type by_harness(value) :: %{String.t() => value}

  @typedoc """
  Times are in Unix seconds and `bar` is the length of a bar in seconds. `to` is
  the end of the newest bar, which is still filling. `models` has the models of
  each harness that were used in the range or in the bar, the one with the most
  new input and output first.
  """
  @type usage :: %{
          range: String.t(),
          from: integer(),
          to: integer(),
          bar: pos_integer(),
          totals: by_harness(counts()),
          models: by_harness([model_counts()]),
          bars: [
            %{
              start: integer(),
              harnesses: by_harness(counts()),
              models: by_harness([model_counts()])
            }
          ]
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)

    opts =
      Keyword.validate!(opts, [
        :dir,
        clock: &now/0,
        hook: fn _ -> :ok end,
        import_history: true,
        db_options: []
      ])

    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Stores calls together with the positions reached by reading them.

  `positions` maps keys of files to positions and needs only the files that
  changed. What the keys are is up to the caller.

  The commit is accepted once it is in the journal. From then on `positions/1`
  returns the new positions, **also if this returns an error** because TempoDB
  failed. The counts are then kept, and the next commit or start writes them
  first. If that fails again, the next commit returns the error and is not
  accepted.

  So a caller takes the positions from `positions/1` before each round of
  reading, whatever the last commit returned, and never hands in the calls of an
  earlier round again.

  Calls older than 30 days, or a year during the first import, are dropped, and so are calls whose harness and id were
  counted before. A call after the present moment counts as one of now. Calls with
  a count beyond 64 bits are dropped, and their number is logged.
  """
  @spec commit([Call.t()], %{String.t() => TokenFlow.Reader.position()}, GenServer.server()) ::
          :ok | {:error, term()}
  def commit(calls, positions, server \\ __MODULE__),
    do: GenServer.call(server, {:commit, calls, positions}, :infinity)

  @doc "Whether the first import is going on, so that calls of the last year count."
  @spec importing_history?(GenServer.server()) :: boolean()
  def importing_history?(server \\ __MODULE__),
    do: GenServer.call(server, :importing_history?, :infinity)

  @doc """
  Ends the first import, once all files have been read. Does nothing after that.

  After an error it may be still going on, and this can be called again.
  """
  @spec finish_import(GenServer.server()) :: :ok | {:error, term()}
  def finish_import(server \\ __MODULE__), do: GenServer.call(server, :finish_import, :infinity)

  @doc "Returns the accepted position of each file."
  @spec positions(GenServer.server()) :: %{String.t() => TokenFlow.Reader.position()}
  def positions(server \\ __MODULE__), do: GenServer.call(server, :positions, :infinity)

  @doc """
  Drops the positions of these files, in one write of the journal.

  After an error all of them are still there.
  """
  @spec forget([String.t()], GenServer.server()) :: :ok | {:error, term()}
  def forget(keys, server \\ __MODULE__),
    do: GenServer.call(server, {:forget, keys}, :infinity)

  @doc """
  Makes a backup of TempoDB and the journal in the data directory, see
  `TokenFlow.Backup`, and returns its name.

  Counts that wait for TempoDB are written first. Nothing else is answered
  meanwhile, so that the two belong together.
  """
  @spec backup(GenServer.server()) :: {:ok, String.t()} | {:error, term()}
  def backup(server \\ __MODULE__), do: GenServer.call(server, :backup, :infinity)

  @doc """
  Returns the totals and bars of a range: `"5m"`, `"30m"`, `"1h"`, `"6h"`,
  `"24h"`, `"7d"`, `"30d"` or `"1y"`.

  Bars start at multiples of their length in UTC. All are there, also empty
  ones, and the totals are their sums, and also those of the models.

  Exits if the store takes longer than `timeout`.
  """
  @spec usage(String.t(), GenServer.server(), timeout()) ::
          {:ok, usage()} | {:error, :unknown_range | term()}
  def usage(range, server \\ __MODULE__, timeout \\ :infinity) do
    case @ranges do
      %{^range => {bar, count}} -> GenServer.call(server, {:usage, range, bar, count}, timeout)
      _ -> {:error, :unknown_range}
    end
  end

  @doc """
  Returns the tokens per second of the last 30 seconds, where `input` includes
  what was written to a cache.

  A call counts for 30 seconds from the moment it is accepted, if its own time was
  within the last 5 minutes. That time is not used for more, as harnesses write a
  call down later: Claude gives it the time at which its first part was complete,
  which can be half a minute earlier, and AGY's calls come in after a pause.

  These calls are only in memory, so after a start the rates begin with the calls
  that are accepted from then on.

  Exits if the store takes longer than `timeout`.
  """
  @spec rates(GenServer.server(), timeout()) ::
          {:ok, by_harness(%{input: float(), output: float()})} | {:error, term()}
  def rates(server \\ __MODULE__, timeout \\ :infinity),
    do: GenServer.call(server, :rates, timeout)

  ## Process

  @impl true
  def init(opts) do
    # So that `terminate/2` closes TempoDB, and its failed start is an error here.
    Process.flag(:trap_exit, true)
    dir = Keyword.fetch!(opts, :dir)

    state = %{
      path: Path.join(dir, "journal.json"),
      db_path: Path.join(dir, "db"),
      db_options: opts[:db_options],
      clock: opts[:clock],
      hook: opts[:hook],
      journal: nil,
      # The batches of the journal may not be in TempoDB yet.
      pending?: true,
      db: nil,
      # A write may still land in the open TempoDB.
      uncertain?: false,
      # The time of the newest batch number in TempoDB, in microseconds.
      numbered_at: 0,
      # The hashes of counted calls, with the start of their window in seconds.
      # All from `seen_from` on are here.
      seen: %{},
      seen_from: 0,
      # The calls accepted in the last seconds as `{accepted_at, harness, input, output}`.
      recent: []
    }

    with :ok <- File.mkdir_p(dir),
         {:ok, found} <- Journal.read(state.path),
         state = %{state | journal: found || %Journal{history: opts[:import_history]}},
         :ok <- if(state.journal.number == 0, do: begin_hourly_totals(state), else: :ok),
         :ok <- if(found, do: :ok, else: Journal.write(state.path, state.journal)),
         {:ok, db} <- connect(state),
         {:ok, state} <- load_seen_at_start(%{state | db: db}) do
      {:ok, settle_at_start(state)}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:commit, calls, positions}, _from, state) do
    with {:ok, state} <- settle(state),
         {:ok, state} <- refresh_seen(state) do
      {result, state} = accept(state, calls, positions)
      {:reply, result, state}
    else
      {error, state} -> {:reply, error, state}
    end
  end

  def handle_call({:forget, keys}, _from, state) do
    # The batches stay as they are, so it does not matter whether they are open.
    journal = Map.update!(state.journal, :positions, &Map.drop(&1, keys))

    with true <- journal != state.journal,
         :ok <- Journal.write(state.path, journal) do
      {:reply, :ok, %{state | journal: journal}}
    else
      false -> {:reply, :ok, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call(:backup, _from, state) do
    with {:ok, state} <- settle(state) do
      result = Backup.create(state.db, state.journal, Path.dirname(state.path), seconds(state))
      {:reply, result, state}
    else
      {error, state} -> {:reply, error, state}
    end
  end

  def handle_call(:importing_history?, _from, state),
    do: {:reply, state.journal.history, state}

  def handle_call(:finish_import, _from, %{journal: %{history: false}} = state),
    do: {:reply, :ok, state}

  def handle_call(:finish_import, _from, state) do
    journal = %{state.journal | history: false}

    # The hourly totals must have all points before any of them expire.
    with {:ok, state} <- settle(state),
         {:maintained, :ok, _} <- {:maintained, TempoDB.maintain(state.db), state},
         {:written, :ok, _} <- {:written, Journal.write(state.path, journal), state},
         # Opens TempoDB again, now with the usual retention.
         {:ok, state} <- settle(%{state | journal: journal, pending?: true, uncertain?: true}),
         {:ok, state} <- refresh_seen(state) do
      {:reply, :ok, state}
    else
      {step, error, state} when step in [:maintained, :written] -> {:reply, error, state}
      {error, state} -> {:reply, error, state}
    end
  end

  def handle_call(:positions, _from, state), do: {:reply, state.journal.positions, state}

  def handle_call({:usage, range, bar, count}, _from, state),
    do: {:reply, read_usage(state, range, bar, count), state}

  def handle_call(:rates, _from, state), do: {:reply, {:ok, read_rates(state)}, state}

  # Without TempoDB only a new start helps, and it settles what was open.
  @impl true
  def handle_info({:EXIT, db, reason}, %{db: db} = state),
    do: {:stop, {:tempo_db_stopped, reason}, %{state | db: nil}}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: close(state.db)

  @impl true
  defdelegate format_status(status), to: CrashReport

  ## Writing

  defp accept(state, calls, positions) do
    %Journal{number: last} = journal = state.journal
    merged = Map.merge(journal.positions, positions)

    # A call and its hash are in the same batch, as it is the calls that are split.
    new = new_calls(state, calls)

    batches =
      new
      |> Enum.chunk_every(@batch_calls)
      |> Enum.map(&batch/1)
      |> Enum.reject(fn {points, _} -> points == [] end)
      |> Enum.with_index(fn {points, seen}, index -> {last + 1 + index, points, seen} end)

    if batches == [] and merged == journal.positions do
      {:ok, state}
    else
      number = last + length(batches)
      journal = %{journal | number: number, batches: batches, positions: merged}
      write_journal(state, journal, for({call, _, _} <- new, do: call))
    end
  end

  defp write_journal(state, journal, calls) do
    case Journal.write(state.path, journal) do
      :ok ->
        state.hook.(:journaled)
        state = state |> add_recent(calls) |> Map.merge(%{journal: journal, pending?: true})
        state = add_seen(state)
        write(state, journal.batches, 0)

      # TempoDB has nothing of this yet, so it does not matter which journal a
      # crash would leave.
      error ->
        {error, state}
    end
  end

  # Makes sure that TempoDB has the batches of the journal.
  defp settle(%{pending?: false} = state), do: {:ok, state}

  # A write with an unknown outcome could land after the comparison. A closed
  # TempoDB cannot do that, and on opening it knows what it has.
  defp settle(%{uncertain?: true} = state) do
    close(state.db)

    case connect(state) do
      {:ok, db} -> settle(%{state | db: db, uncertain?: false})
      error -> {error, %{state | db: nil}}
    end
  end

  defp settle(state) do
    with {:ok, newest} <- newest(state.db),
         {:ok, floor} <- floor(state.db, "commits") do
      {newest, at} = if is_atom(newest), do: {0, 0}, else: newest
      missing = Enum.filter(state.journal.batches, fn {number, _, _} -> number > newest end)
      write(%{state | numbered_at: at}, missing, floor)
    else
      error -> {error, state}
    end
  end

  # Points before `floor`, in microseconds, are dropped.
  defp write(state, batches, floor) do
    Enum.reduce_while(batches, {:ok, %{state | pending?: false}}, fn batch, {:ok, state} ->
      case write_batch(state, batch, floor) do
        {:ok, state} ->
          {:cont, {:ok, state}}

        {{:error, {:unknown_outcome, _}} = error, state} ->
          {:halt, {error, %{state | pending?: true, uncertain?: true}}}

        {error, state} ->
          {:halt, {error, %{state | pending?: true}}}
      end
    end)
  end

  # Also a batch without any points left writes its number, so that a missing
  # number always means a missing batch.
  defp write_batch(state, {number, points, seen} = batch, floor) do
    # The age is checked again, because a batch can wait for long.
    oldest = max(floor, oldest(state) * @microseconds)
    kept = Enum.filter(points, &(start(&1) >= oldest))
    # The same limit, so that a hash goes only with its count.
    hashes = for {hash, start} <- seen, start * @microseconds >= oldest, do: {hash, start}
    at = Enum.max([state.clock.(), state.numbered_at | Enum.map(kept, &start/1)])
    commit = {"commits", %{number: number}, timestamp: at}

    entries = [commit | Enum.map(kept, &entry/1)] ++ Enum.map(hashes, &seen_entry/1)

    case TempoDB.write_batch(state.db, entries) do
      :ok ->
        log_dropped(length(points) - length(kept), "points that are too old for TempoDB")
        state.hook.(:written)
        {:ok, %{state | numbered_at: at}}

      # Nothing was written. This ends, because the next try has only what is
      # not before these times.
      {:error, {:expired, %{measurement: measurement, before: before}}}
      when measurement in ["usage", "seen"] ->
        write_batch(state, batch, max(floor, microseconds(before)))

      {:error, {:expired, %{measurement: "commits", before: before}}} ->
        before = microseconds(before)
        write_batch(%{state | numbered_at: before}, batch, max(floor, before))

      error ->
        {error, state}
    end
  end

  defp start(point), do: elem(point, 2) * @microseconds

  defp log_dropped(0, _what), do: :ok
  defp log_dropped(count, what), do: Logger.warning("Dropped #{count} #{what}")

  defp entry({harness, model, start, input, cache_write, cache_read, output}) do
    fields = %{input: input, cache_write: cache_write, cache_read: cache_read, output: output}
    tags = %{harness: harness, model: model}
    {"usage", fields, tags: tags, timestamp: start * @microseconds}
  end

  defp seen_entry({hash, start}),
    do: {"seen", %{hash: hash}, timestamp: start * @microseconds}

  # The calls to count, each with the start of its window and its hash.
  defp new_calls(state, calls) do
    now = seconds(state)
    oldest = oldest(state)

    {new, {_, unknown}} =
      Enum.flat_map_reduce(calls, {MapSet.new(), 0}, fn call, {met, unknown} ->
        start = window(min(Integer.floor_div(call.at, @microseconds), now))
        hash = hash(call)

        cond do
          start < oldest -> {[], {met, unknown}}
          hash == nil -> {[{call, start, nil}], {met, unknown}}
          is_map_key(state.seen, hash) or hash in met -> {[], {met, unknown}}
          start < state.seen_from -> {[], {met, unknown + 1}}
          true -> {[{call, start, hash}], {MapSet.put(met, hash), unknown}}
        end
      end)

    log_dropped(unknown, "calls that may have been counted before")
    new
  end

  # One point for each harness, model and window, and the hashes of the calls in
  # them.
  defp batch(calls) do
    {sums, seen, dropped} =
      Enum.reduce(calls, {%{}, [], 0}, fn {call, start, hash}, {sums, seen, dropped} ->
        key = {Atom.to_string(call.harness), model(call.model), start}
        sum = call |> Map.take(@fields) |> add(Map.get(sums, key, @zero))

        if Enum.any?(sum, fn {_, count} -> count > @max_count end),
          do: {sums, seen, dropped + 1},
          else:
            {Map.put(sums, key, sum), if(hash, do: [{hash, start} | seen], else: seen), dropped}
      end)

    log_dropped(dropped, "calls with a count that is too large")

    points =
      for {{harness, model, start}, c} <- sums,
          do: {harness, model, start, c.input, c.cache_write, c.cache_read, c.output}

    {points, seen}
  end

  # TempoDB would refuse the batch because of a name that is no text.
  defp model(name)
       when is_binary(name) and name != "" and byte_size(name) <= @max_model_bytes,
       do: if(String.valid?(name), do: name, else: "unknown")

  defp model(_), do: "unknown"

  defp oldest(state), do: seconds(state) - retention_days(state) * @day + @margin

  defp retention_days(%{journal: %{history: true}}), do: @year_days
  defp retention_days(_state), do: @retention_days

  defp seen_days(%{journal: %{history: true}}), do: @seen_year_days
  defp seen_days(_state), do: @seen_days

  ## Hashes of counted calls

  defp hash(%Call{id: id, harness: harness}) when is_binary(id) and id != "" do
    <<hash::63, _::bitstring>> = :crypto.hash(:sha256, [Atom.to_string(harness), 0, id])
    hash
  end

  defp hash(_call), do: nil

  defp load_seen_at_start(state) do
    with {:error, _} = error <- load_seen(state), do: close_after(state.db, error)
  end

  # The batches of the journal may not be in TempoDB yet, but they count.
  defp load_seen(state) do
    # The query leaves out what has expired by the clock, which can change
    # meanwhile, or for good.
    before = seen_limit(state)

    with {:ok, seen} <- stored_seen(state.db),
         {:ok, floor} <- seen_floor(state.db) do
      from = Enum.max([before, seen_limit(state), floor])
      {:ok, add_seen(%{state | seen: seen, seen_from: from})}
    end
  end

  defp stored_seen(db) do
    points = "seen" |> TempoDB.Query.new() |> TempoDB.stream(db)
    {:ok, Map.new(points, &{&1.fields["hash"], DateTime.to_unix(&1.timestamp)})}
  rescue
    error in TempoDB.Error ->
      if error.reason == :unknown_measurement, do: {:ok, %{}}, else: {:error, error.reason}
  end

  defp add_seen(state) do
    new = for {_, _, seen} <- state.journal.batches, pair <- seen, into: %{}, do: pair
    %{state | seen: Map.merge(state.seen, new)}
  end

  # Forgets what is too old, for which once a day is enough. If the clock went back,
  # the hashes from before `seen_from` are needed again. That is not so before it
  # went back by two days, as calls can be only 30 days old. Returns the state, or
  # an error with the state.
  defp refresh_seen(state) do
    limit = seen_limit(state)

    cond do
      limit >= state.seen_from + @day ->
        seen = Map.filter(state.seen, fn {_, start} -> start >= limit end)
        {:ok, %{state | seen: seen, seen_from: limit}}

      limit <= state.seen_from - @day ->
        reload_seen(state)

      true ->
        {:ok, state}
    end
  end

  # Not if TempoDB has let expire for good what is missing.
  defp reload_seen(state) do
    with {:ok, floor} <- seen_floor(state.db),
         true <- floor < state.seen_from,
         {:ok, state} <- load_seen(state) do
      {:ok, state}
    else
      false -> {:ok, state}
      error -> {error, state}
    end
  end

  # The first whole second of which TempoDB has not let expire any hash for good.
  defp seen_floor(db) do
    with {:ok, floor} <- floor(db, "seen"),
         do: {:ok, -Integer.floor_div(-floor, @microseconds)}
  end

  defp seen_limit(state), do: seconds(state) - seen_days(state) * @day

  ## Reading

  defp read_usage(state, range, bar, count) do
    newest = align(seconds(state), bar)
    from = newest - (count - 1) * bar
    to = newest + bar

    # Whole bars, so that those of an hour and more can come from the hourly
    # totals, which outlive the points.
    by = [group_by: [:harness, :model], interval: {:seconds, bar}]

    with {:ok, rows} <- sums(state, from, to, by) do
      found = add_up(rows, &{DateTime.to_unix(&1.timestamp), &1.tags["harness"]})
      by_model = add_up(rows, &{&1.tags["harness"], &1.tags["model"]})
      in_bars = Enum.group_by(rows, &DateTime.to_unix(&1.timestamp))

      bars =
        for start <- from..newest//bar do
          rows = Map.get(in_bars, start, [])

          %{
            start: start,
            harnesses: Map.new(@harnesses, &{&1, found[{start, &1}] || @zero}),
            models: models(add_up(rows, &{&1.tags["harness"], &1.tags["model"]}))
          }
        end

      totals =
        Map.new(@harnesses, fn harness ->
          {harness, Enum.reduce(bars, @zero, &add(&1.harnesses[harness], &2))}
        end)

      {:ok,
       %{
         range: range,
         from: from,
         to: to,
         bar: bar,
         totals: totals,
         models: models(by_model),
         bars: bars
       }}
    end
  end

  defp add_up(rows, key) do
    Enum.reduce(rows, %{}, fn row, sums ->
      counts = counts(row)
      Map.update(sums, key.(row), counts, &add(&1, counts))
    end)
  end

  defp models(by_model), do: Map.new(@harnesses, &{&1, models(by_model, &1)})

  defp models(by_model, harness) do
    models =
      for {{^harness, model}, counts} when counts != @zero <- by_model,
          do: Map.put(counts, :model, model)

    Enum.sort_by(models, &{-(&1.input + &1.cache_write + &1.output), &1.model})
  end

  defp add_recent(state, calls) do
    now = state.clock.()

    # Counts that are too large are not stored either.
    new =
      for %{at: at} = call <- calls,
          at > now - @fresh_seconds * @microseconds,
          Enum.all?(@fields, &(Map.fetch!(call, &1) <= @max_count)),
          do: {now, Atom.to_string(call.harness), call.input + call.cache_write, call.output}

    %{state | recent: Enum.filter(new ++ state.recent, &recent?(&1, now))}
  end

  # A time to come is from before the clock went back.
  defp recent?({at, _, _, _}, now),
    do: at > now - @rate_seconds * @microseconds and at <= now

  defp read_rates(state) do
    now = state.clock.()
    recent = Enum.filter(state.recent, &recent?(&1, now))

    Map.new(@harnesses, fn harness ->
      calls = for {_, ^harness, input, output} <- recent, do: {input, output}
      {input, output} = Enum.unzip(calls)

      {harness,
       %{input: Enum.sum(input) / @rate_seconds, output: Enum.sum(output) / @rate_seconds}}
    end)
  end

  defp sums(state, from, to, opts) do
    range = {from * @microseconds, to * @microseconds}
    opts = [range: range, aggregate: :sum, select: @fields] ++ opts
    TempoDB.query(state.db, "usage", opts)
  end

  defp counts(row), do: Map.new(@field_names, fn {field, name} -> {field, row.values[name]} end)

  defp add(a, b), do: Map.merge(a, b, fn _, x, y -> x + y end)

  ## TempoDB

  defp open(state, retention_days) do
    TempoDB.start_link(
      [
        path: state.db_path,
        clock: state.clock,
        # After a crash, the last one may still be closing.
        lock_timeout: 10_000,
        retention: {:days, retention_days},
        measurement_retention: %{
          "commits" => {:days, @year_days},
          "seen" => {:days, seen_days(state)}
        },
        rollups: [{"usage", {:hours, 1}, retention: {:days, @year_days}}]
      ] ++ state.db_options
    )
  end

  # Opens TempoDB, if it is the one that the journal belongs to.
  defp connect(state) do
    with :ok <- check_directory(state),
         {:ok, db} <- open(state, retention_days(state)) do
      case check(state.journal, db) do
        :ok -> {:ok, db}
        error -> close_after(db, error)
      end
    end
  end

  # TempoDB would make a new database there.
  defp check_directory(%{journal: %{number: 0}}), do: :ok

  defp check_directory(state) do
    if File.ls(state.db_path) in [{:ok, []}, {:error, :enoent}],
      do: {:error, :missing_database},
      else: :ok
  end

  defp check(%Journal{number: number, batches: batches}, db) do
    # The batches before those in the journal were in TempoDB when it was written.
    settled = number - length(batches)

    with {:ok, newest} <- newest(db),
         {:ok, %{measurements: measurements}} <- TempoDB.info(db) do
      case newest do
        :none when number == 0 -> :ok
        _ when number == 0 -> {:error, :outdated_journal}
        _ when not is_map_key(measurements, "usage") -> {:error, :missing_database}
        {newest, _} when newest > number -> {:error, :outdated_journal}
        {newest, _} when newest < settled -> {:error, :outdated_database}
        :none when settled > 0 -> {:error, :outdated_database}
        _ -> :ok
      end
    end
  end

  # TempoDB begins the hourly totals once points are in files, with the first
  # hour of which nothing has expired by then. Calls from before that hour would
  # be missing in the year, and so would all that expire while the service is
  # off before the first file. So they are begun before the first batch, with an
  # empty point and a retention that lets them reach back a year. Until there is
  # a batch, every start repeats this, as a stop could have come in between.
  defp begin_hourly_totals(state) do
    empty = {"usage", @zero, tags: %{harness: "none", model: "none"}}

    with {:ok, db} <- open(state, @year_days) do
      result =
        with :ok <- check(state.journal, db),
             :ok <- TempoDB.write_batch(db, [empty]) do
          TempoDB.maintain(db)
        else
          # The clock was ahead at an earlier start. That one has begun them, or
          # TempoDB does it with the first points that it takes again.
          {:error, {:expired, _}} -> :ok
          error -> error
        end

      close_after(db, result)
    end
  end

  defp close_after(db, result) do
    close(db)
    result
  end

  defp close(nil), do: :ok

  defp close(db) do
    try do
      GenServer.stop(db, :shutdown, 30_000)
    catch
      :exit, _ -> Process.exit(db, :kill)
    end

    # It is linked, so this comes in any case.
    receive do
      {:EXIT, ^db, _} -> :ok
    end
  end

  # The newest batch number with its time, `:expired` if there were only older
  # ones, or `:none` if there never was one.
  defp newest(db) do
    case TempoDB.latest(db, "commits") do
      {:ok, nil} -> {:ok, :expired}
      {:ok, point} -> {:ok, {point.fields["number"], microseconds(point.timestamp)}}
      {:error, :unknown_measurement} -> {:ok, :none}
      error -> error
    end
  end

  # Points of the measurement with an earlier time, in microseconds, have expired
  # for good.
  defp floor(db, measurement) do
    with {:ok, %{measurements: measurements}} <- TempoDB.info(db) do
      case measurements do
        %{^measurement => %{expired_before: %DateTime{} = before}} -> {:ok, microseconds(before)}
        _ -> {:ok, 0}
      end
    end
  end

  # What is stored can be read even if a write fails now. The next commit tries
  # again and returns the error.
  defp settle_at_start(state) do
    case settle(state) do
      {:ok, state} ->
        state

      {{:error, reason}, state} ->
        Logger.warning("Counts wait for TempoDB: #{inspect(reason)}")
        state
    end
  end

  ## Time

  defp seconds(state), do: Integer.floor_div(state.clock.(), @microseconds)
  defp microseconds(time), do: DateTime.to_unix(time, :microsecond)
  defp window(second), do: align(second, @window)
  defp align(second, length), do: Integer.floor_div(second, length) * length
  defp now, do: System.system_time(:microsecond)
end
