defmodule TokenFlow.Journal do
  @moduledoc """
  Reads and writes the journal file of `TokenFlow.Store`.

  It holds the read positions together with the last points that were on their
  way to TempoDB, so that both change at once:

    * `number` is the number of the newest batch ever made.
    * `batches` are the batches of the last commit, as `{number, points, seen}`
      in rising order. The last one has the number above.
    * `positions` maps the key of a file to its position.
    * `history` is true until the first import is done, see `TokenFlow.Store`. A
      file without it is from before there was such an import, or after it.

  The file is JSON. It is replaced as a whole and synced, so after a crash it is
  the old one or the new one. A damaged file is an error and never read as an
  empty journal, because that would count every call again.
  """

  defstruct number: 0, batches: [], positions: %{}, history: false

  @typedoc "Harness, model, start of the window in Unix seconds, and the four counts of a call."
  @type point ::
          {harness :: String.t(), model :: String.t(), start :: integer(),
           input :: non_neg_integer(), cache_write :: non_neg_integer(),
           cache_read :: non_neg_integer(), output :: non_neg_integer()}

  @typedoc "Hash of a call's harness and id, and the start of its window in Unix seconds."
  @type seen :: {hash :: 0..0x7FFFFFFFFFFFFFFF, start :: integer()}

  @type t :: %__MODULE__{
          number: non_neg_integer(),
          batches: [{pos_integer(), [point()], [seen()]}],
          positions: %{String.t() => TokenFlow.Reader.position()},
          history: boolean()
        }

  @version 2

  @max_hash 2 ** 63 - 1

  @doc "Reads the journal. Without a file it is `nil`."
  @spec read(Path.t()) :: {:ok, t() | nil} | {:error, :damaged_journal | File.posix()}
  def read(path) do
    case File.read(path) do
      {:ok, data} -> decode(data)
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Replaces the journal, and returns `:ok` once that will outlast a power cut.

  After an error the file is the old one, or already the new one if only the
  last sync failed.
  """
  @spec write(Path.t(), t()) :: :ok | {:error, :invalid_positions | File.posix()}
  def write(path, %__MODULE__{} = journal) do
    temporary = path <> ".tmp"

    with {:ok, data} <- encode(journal),
         :ok <- write_synced(temporary, data),
         :ok <- File.rename(temporary, path) do
      sync_directory(Path.dirname(path))
    end
  end

  defp encode(journal) do
    batches =
      for {number, points, seen} <- journal.batches do
        %{
          "number" => number,
          "points" => Enum.map(points, &Tuple.to_list/1),
          "seen" => Enum.map(seen, &Tuple.to_list/1)
        }
      end

    content = %{
      "version" => @version,
      "number" => journal.number,
      "batches" => batches,
      "positions" => journal.positions
    }

    content = if journal.history, do: Map.put(content, "history", true), else: content

    # The rest is made by the store. The error would hold content, so it is dropped.
    with {:error, _} <- Jason.encode_to_iodata(content), do: {:error, :invalid_positions}
  end

  defp decode(data) do
    with {:ok, %{"version" => @version, "number" => number} = content} <- Jason.decode(data),
         %{"batches" => batches, "positions" => %{} = positions} when is_list(batches) <- content,
         true <- count?(number),
         history when is_boolean(history) <- Map.get(content, "history", false),
         true <- Enum.all?(positions, fn {_, position} -> is_map(position) end),
         {:ok, batches} <- map(batches, &batch/1),
         true <- numbered?(batches, number) do
      {:ok, %__MODULE__{number: number, batches: batches, positions: positions, history: history}}
    else
      _ -> {:error, :damaged_journal}
    end
  end

  defp batch(%{"number" => number, "points" => points, "seen" => seen})
       when is_list(points) and is_list(seen) do
    with {:ok, points} <- map(points, &point/1),
         {:ok, seen} <- map(seen, &seen/1),
         do: {:ok, {number, points, seen}}
  end

  defp batch(_), do: :error

  defp point([harness, model, start | [_, _, _, _] = counts] = point)
       when is_binary(harness) and is_binary(model) and is_integer(start) do
    if Enum.all?(counts, &count?/1), do: {:ok, List.to_tuple(point)}, else: :error
  end

  defp point(_), do: :error

  defp seen([hash, start]) when hash in 0..@max_hash and is_integer(start),
    do: {:ok, {hash, start}}

  defp seen(_), do: :error

  defp count?(value), do: is_integer(value) and value >= 0

  # The numbers rise by one up to that of the journal.
  defp numbered?(batches, number) do
    first = number - length(batches) + 1
    first >= 1 and Enum.map(batches, &elem(&1, 0)) == Enum.to_list(first..number//1)
  end

  defp map(list, fun) do
    Enum.reduce_while(list, [], fn item, done ->
      case fun.(item) do
        {:ok, value} -> {:cont, [value | done]}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> :error
      done -> {:ok, Enum.reverse(done)}
    end
  end

  defp write_synced(path, data) do
    with {:ok, file} <- :file.open(path, [:write, :raw, :binary]) do
      try do
        with :ok <- :file.write(file, data), do: :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  @doc "Makes sure that new names in a directory outlast a power cut."
  @spec sync_directory(Path.t()) :: :ok | {:error, File.posix()}
  def sync_directory(path) do
    with {:ok, directory} <- :file.open(path, [:read, :raw, :directory]) do
      try do
        :file.sync(directory)
      after
        :file.close(directory)
      end
    end
  end
end
