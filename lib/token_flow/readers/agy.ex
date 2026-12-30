defmodule TokenFlow.Readers.Agy do
  @moduledoc """
  Reads the conversation databases of AGY.

  `root` is its conversations folder, `~/.gemini/antigravity-cli/conversations`.

  There is one SQLite database per conversation. Table `gen_metadata` has one
  row per call, and table `steps` has the times. Both hold protobuf messages
  without a published schema, so anything unexpected in them is an error and
  not a guess.

  ## Opening

  A database is opened with `immutable=1`. Without it, SQLite would create
  `-wal` and `-shm` files in AGY's folder. With it, SQLite takes no locks and
  does not see what is still in a `-wal` file, so:

    * calls appear once AGY has moved them into the database file,
    * a file that changed during a read gives `{:error, :changed}`, and the
      caller tries again later.

  File times are in whole seconds, so a file that changed just now may change
  again without looking different. Until two seconds have passed, it also gives
  `{:error, :changed}`. A time further than that in the future says nothing
  about the last change, and does not hold up the read.

  ## Calls without a time

  A few rows have no response id, or no finished step with that id. Such a call
  takes the time of the next row that has one. If there is none, the row is
  left for later. Once the file is ten minutes old, it takes the file's time.

  A row without usage is no call, and is stepped over. If no row of a read has
  usage, the format is taken to have changed.

  ## Position

  The position holds the index and a fingerprint of the last row that was read.
  If that row is gone or is another one, the conversation was rewound, and is
  read from the start again. The store then drops the calls counted before by
  their ids, and those without an id are skipped by time, see
  `TokenFlow.JsonLines.new_calls/2`.

  This does not work for a call that took its time from elsewhere, as it may
  get another time when it is read again. The position therefore keeps a
  fingerprint of each such call in `"untimed"`, for good, and none of them is
  counted again.

  The time, size and inode of the file tell whether it changed. `"more"` says
  that it has to be read again even if it did not.
  """

  @behaviour TokenFlow.Reader

  alias Exqlite.Sqlite3
  alias TokenFlow.Call
  alias TokenFlow.JsonLines
  alias TokenFlow.Protobuf
  alias TokenFlow.Readers.Shared

  # The number of rows that one read takes in.
  @max_rows 200

  # The ages in seconds at which a file may still look the same after a change.
  @unsettled_ages -2..1

  # The age in seconds at which rows no longer wait for a time.
  @wait_for_time 600

  # The last second of the year 9999.
  @max_seconds 253_402_300_799

  @impl true
  def files(root) do
    case Shared.list(root) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".db"))
        |> Enum.map(&Path.join(root, &1))
        |> Enum.filter(&match?({:ok, %File.Stat{type: :regular}}, File.lstat(&1)))
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  @doc """
  See `c:TokenFlow.Reader.read/2`.

  `clock` returns the current Unix time in seconds.
  """
  @impl true
  def read(path, position, clock \\ fn -> System.os_time(:second) end) do
    # Before the file is looked at: a change after that gives it a later time.
    now = clock.()

    with {:ok, file} <- stat(path) do
      age = now - file["mtime"]

      cond do
        unchanged?(position, file) -> {:ok, [], position}
        age in @unsettled_ages -> {:error, :changed}
        true -> read_settled(path, position, file, age)
      end
    end
  end

  defp read_settled(path, position, file, age) do
    result = read_database(path, start(position, file), file, age)

    cond do
      stat(path) != {:ok, file} -> {:error, :changed}
      result == {:error, :unreadable} and wal?(path) -> {:error, :changed}
      true -> result
    end
  end

  defp stat(path) do
    with {:ok, %File.Stat{mtime: mtime, size: size, inode: inode}} <-
           File.stat(path, time: :posix) do
      {:ok, %{"mtime" => mtime, "size" => size, "inode" => inode}}
    end
  end

  defp wal?(path),
    do: match?({:ok, %File.Stat{size: size}} when size > 0, File.stat(path <> "-wal"))

  defp unchanged?(%{"more" => false} = position, file),
    do: Map.take(position, ["mtime", "size", "inode"]) == file

  defp unchanged?(_position, _file), do: false

  defp start(%{"inode" => inode} = position, %{"inode" => inode}), do: position
  defp start(position, _file), do: restart(position)

  defp restart(position) do
    last_at = position["last_at"]

    %{
      "idx" => -1,
      "row" => nil,
      "untimed" => position["untimed"] || [],
      "last_at" => last_at,
      "skip_until" => last_at
    }
  end

  defp read_database(path, position, file, age) do
    # Characters such as "?" and "%" would otherwise be taken as part of the URI.
    encoded = URI.encode(path, &(&1 == ?/ or URI.char_unreserved?(&1)))

    case Sqlite3.open("file:#{encoded}?mode=ro&immutable=1", mode: :readonly) do
      {:ok, db} ->
        try do
          read_calls(db, position, file, age)
        after
          Sqlite3.close(db)
        end

      {:error, _} ->
        {:error, :unreadable}
    end
  end

  defp read_calls(db, position, file, age) do
    with {:ok, tables?} <- tables(db),
         {:ok, position} <- if(tables?, do: resume(db, position), else: {:ok, restart(position)}),
         {:ok, rows, full?} <-
           if(tables?, do: timed_rows(db, position["idx"], @max_rows), else: {:ok, [], false}) do
      {ready, waiting} = Enum.split_while(rows, &(is_nil(&1.call) or &1.call.at != nil))

      {ready, waiting} =
        if not full? and age >= @wait_for_time do
          {ready ++ Enum.map(waiting, &borrow_time(&1, file["mtime"] * 1_000_000)), []}
        else
          {ready, waiting}
        end

      last = List.last(ready, %{idx: position["idx"], fingerprint: position["row"]})
      {calls, untimed} = Enum.flat_map_reduce(ready, position["untimed"], &count/2)
      {calls, position} = JsonLines.new_calls(calls, position)

      {:ok, calls,
       position
       |> Map.merge(file)
       |> Map.merge(%{
         "idx" => last.idx,
         "row" => last.fingerprint,
         "untimed" => untimed,
         "more" => full? or waiting != []
       })}
    end
  end

  # The call of a row, unless it was counted before with a time from elsewhere.
  defp count(%{call: nil}, untimed), do: {[], untimed}

  defp count(row, untimed) do
    cond do
      row.usage in untimed -> {[], untimed}
      row.borrowed? -> {[row.call], [row.usage | untimed]}
      true -> {[row.call], untimed}
    end
  end

  # Whether the tables are there. A new database has none in its file yet.
  defp tables(db) do
    sql = "SELECT name FROM sqlite_master WHERE type = 'table'"

    with {:ok, names} <- reduce(db, sql, [], [], fn [name], names -> {:cont, [name | names]} end) do
      cond do
        names == [] -> {:ok, false}
        "gen_metadata" in names and "steps" in names -> {:ok, true}
        true -> {:error, :unexpected_format}
      end
    end
  end

  # Starts again if the last row is no longer the one that was read.
  defp resume(_db, %{"idx" => -1} = position), do: {:ok, position}

  defp resume(db, %{"idx" => idx, "row" => fingerprint} = position) do
    sql = "SELECT idx, data FROM gen_metadata WHERE idx = ?"

    with {:ok, rows} <- rows(db, sql, [idx]) do
      case rows do
        [%{fingerprint: ^fingerprint}] -> {:ok, position}
        _ -> {:ok, restart(position)}
      end
    end
  end

  # The rows after `idx`, and whether there may be more. The time of the last
  # ones is `nil` if no row with a time follows them.
  defp timed_rows(db, idx, limit) do
    sql = "SELECT idx, data FROM gen_metadata WHERE idx > ? ORDER BY idx LIMIT ?"

    with {:ok, rows} <- rows(db, sql, [idx, limit]),
         :ok <- check_usage(rows),
         {:ok, times} <- finish_times(db, for(%{id: id} when id != nil <- rows, do: id)) do
      full? = length(rows) == limit

      {rows, first_time} =
        rows
        |> Enum.reverse()
        |> Enum.map_reduce(nil, fn row, next_time ->
          case Map.fetch(times, row.id) do
            {:ok, at} -> {put_in(row.call.at, at), at}
            :error -> {borrow_time(row, next_time), next_time}
          end
        end)

      # Without any time, reading on is the only way to get past these rows.
      if full? and is_nil(first_time),
        do: timed_rows(db, idx, limit * 2),
        else: {:ok, Enum.reverse(rows), full?}
    end
  end

  defp check_usage(rows) do
    if rows != [] and Enum.all?(rows, &is_nil(&1.call)),
      do: {:error, :unexpected_format},
      else: :ok
  end

  defp borrow_time(%{call: nil} = row, _at), do: row
  defp borrow_time(row, at), do: %{row | call: %{row.call | at: at}, borrowed?: true}

  defp rows(db, sql, params) do
    result =
      reduce(db, sql, params, [], fn [idx, data], rows ->
        case row(idx, data) do
          {:ok, row} -> {:cont, [row | rows]}
          _ -> {:halt, {:error, :unexpected_format}}
        end
      end)

    with {:ok, rows} <- result, do: {:ok, Enum.reverse(rows)}
  end

  # A row has two fingerprints. `fingerprint` tells whether it is still the same
  # row. The response id does that best; without one, any change counts, such as
  # an id that arrives later. `usage` recognises the call even then, as it is
  # made of the index and the counts only.
  defp row(idx, data) do
    with {:ok, fields} <- decode(data),
         {:ok, gen} <- message(fields, 1) do
      row = %{idx: idx, id: nil, call: nil, borrowed?: false, usage: nil}

      case message(gen, 4) do
        {:ok, usage} ->
          with {:ok, id} <- string(usage, 11),
               {:ok, call, counts} <- call(gen, usage, id) do
            {:ok,
             Map.merge(row, %{
               id: id,
               call: call,
               fingerprint: hash(id || data),
               usage: hash(Enum.join([idx | counts], " "))
             })}
          end

        :none ->
          {:ok, Map.put(row, :fingerprint, hash(data))}

        :error ->
          :error
      end
    end
  end

  defp call(gen, usage, id) do
    with {:ok, model} <- string(gen, 19),
         {:ok, input} <- number(usage, 2),
         {:ok, output} <- number(usage, 3),
         {:ok, cache_read} <- number(usage, 5),
         {:ok, part} <- number(usage, 9),
         {:ok, other_part} <- number(usage, 10),
         # What the fields mean is only known from looking at them. If this
         # no longer holds, they may mean something else.
         true <- output == part + other_part do
      call = %Call{
        harness: :agy,
        model: model || "unknown",
        at: nil,
        id: id,
        input: input,
        cache_read: cache_read,
        output: output
      }

      {:ok, call, [input, cache_read, part, other_part]}
    else
      _ -> :error
    end
  end

  defp hash(data), do: data |> :erlang.md5() |> Base.encode64(padding: false)

  # The finish times of the calls with these response ids. The newest steps
  # come first, since that is where the ids mostly are.
  defp finish_times(_db, []), do: {:ok, %{}}

  defp finish_times(db, ids) do
    sql = "SELECT metadata FROM steps WHERE metadata IS NOT NULL ORDER BY idx DESC"
    wanted = MapSet.new(ids)

    reduce(db, sql, [], %{}, fn [metadata], times ->
      case finish_time(metadata, wanted) do
        {:ok, id, at} ->
          times = Map.put(times, id, at)

          if map_size(times) == MapSet.size(wanted),
            do: {:halt, {:ok, times}},
            else: {:cont, times}

        :none ->
          {:cont, times}

        :error ->
          {:halt, {:error, :unexpected_format}}
      end
    end)
  end

  defp finish_time(metadata, wanted) do
    with {:ok, metadata} <- decode(metadata),
         {:ok, origin} <- message(metadata, 9),
         {:ok, id} <- string(origin, 11),
         true <- MapSet.member?(wanted, id),
         {:ok, finish} <- message(metadata, 8),
         {:ok, seconds} when seconds in 1..@max_seconds <- number(finish, 1),
         {:ok, nanoseconds} when nanoseconds < 1_000_000_000 <- number(finish, 2) do
      {:ok, id, seconds * 1_000_000 + div(nanoseconds, 1000)}
    else
      # No such field, another id, or no time.
      none when none in [:none, false, {:ok, 0}] -> :none
      _ -> :error
    end
  end

  defp decode(data) when is_binary(data), do: Protobuf.decode(data)
  defp decode(_data), do: :error

  defp message(fields, field) do
    case last(fields, field) do
      nil -> :none
      value -> decode(value)
    end
  end

  defp number(fields, field) do
    case last(fields, field) do
      nil -> {:ok, 0}
      value when is_integer(value) -> {:ok, value}
      _ -> :error
    end
  end

  defp string(fields, field) do
    case last(fields, field) do
      empty when empty in [nil, ""] ->
        {:ok, nil}

      # A copy does not keep the whole row in memory.
      value when is_binary(value) ->
        if String.valid?(value), do: {:ok, :binary.copy(value)}, else: :error

      _ ->
        :error
    end
  end

  # Of a field that is not repeated, the last value counts.
  defp last(fields, field), do: fields |> Map.get(field, []) |> List.last()

  # Reduces the rows of a query one by one, as they can be large.
  defp reduce(db, sql, params, acc, fun) do
    case Sqlite3.prepare(db, sql) do
      {:ok, statement} ->
        try do
          :ok = Sqlite3.bind(statement, params)
          reduce_rows(db, statement, acc, fun)
        after
          Sqlite3.release(db, statement)
        end

      {:error, reason} ->
        {:error, prepare_error(reason)}
    end
  end

  defp reduce_rows(db, statement, acc, fun) do
    case Sqlite3.step(db, statement) do
      {:row, row} ->
        case fun.(row, acc) do
          {:cont, acc} -> reduce_rows(db, statement, acc, fun)
          {:halt, result} -> result
        end

      :done ->
        {:ok, acc}

      _busy_or_error ->
        {:error, :unreadable}
    end
  end

  defp prepare_error("no such column" <> _), do: :unexpected_format
  defp prepare_error(_reason), do: :unreadable
end
