defmodule TokenFlow.JsonLines do
  @moduledoc """
  Reads a JSON Lines file that another program is still appending to, and
  keeps track of how far it has been read.

  It also starts again on a file that was cut or replaced (`resume/2`), and
  then skips the calls without an id that were counted before (`new_calls/2`).

  Lines that are not JSON objects are skipped without a word, so that no file
  content reaches a log or an error.
  """

  alias TokenFlow.Call

  # About how much one `read/3` takes in.
  @max_bytes 16 * 1024 * 1024

  @doc """
  Returns the objects on the complete lines from byte `offset` on, and the
  offset to continue from.

  Reads about `max_bytes` at most, and more only to finish a longer line. A
  last line without its newline is left for later.
  """
  @spec read(Path.t(), non_neg_integer(), pos_integer()) ::
          {:ok, [map()], non_neg_integer()} | {:error, atom()}
  def read(path, offset, max_bytes \\ @max_bytes) do
    # Most files have nothing new, and need not be opened.
    case stat(path) do
      {:ok, %File.Stat{size: ^offset}} -> {:ok, [], offset}
      _ -> read_new(path, offset, max_bytes)
    end
  end

  defp read_new(path, offset, max_bytes) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, data} <- read_lines(file, offset, max_bytes, []) do
          {:ok, decode(data), offset + byte_size(data)}
        end
      after
        :file.close(file)
      end
    end
  end

  @doc """
  Returns the position to read the file at `path` from, given the position
  reached before, or `nil`.

  A position has at least `"offset"`, `"inode"`, `"last_at"` (the time of the
  newest call counted) and `"skip_until"`. A file that is now shorter than the
  offset, or is another file than before, is read from the start again. The
  store then drops the calls counted before by their ids, and those without an
  id are skipped by time, see `new_calls/2`. Whatever else the reader had put
  into the position is dropped.
  """
  @spec resume(Path.t(), map() | nil) :: {:ok, map()} | {:error, atom()}
  def resume(path, position) do
    with {:ok, %File.Stat{inode: inode, size: size}} <- stat(path) do
      case position do
        %{"inode" => ^inode, "offset" => offset} when offset <= size ->
          {:ok, position}

        _ ->
          last_at = position["last_at"]

          {:ok, %{"offset" => 0, "inode" => inode, "last_at" => last_at, "skip_until" => last_at}}
      end
    end
  end

  @doc """
  Drops the calls without an id that may have been counted before the file was
  started again, and notes the newest time of the others in the position.

  Such calls are dropped up to the time of the newest call counted, as nothing
  else tells them apart. Calls with an id are all kept, since an unseen one can
  have the same time or an earlier one. The store drops those that it has.
  """
  @spec new_calls([Call.t()], map()) :: {[Call.t()], map()}
  def new_calls(calls, %{"last_at" => last_at, "skip_until" => skip_until} = position) do
    calls = Enum.filter(calls, &(is_nil(skip_until) or id?(&1) or &1.at > skip_until))

    last_at =
      Enum.reduce(calls, last_at, fn call, newest ->
        if is_nil(newest) or call.at > newest, do: call.at, else: newest
      end)

    {calls, %{position | "last_at" => last_at}}
  end

  # The store takes an empty id for none.
  defp id?(%Call{id: id}), do: is_binary(id) and id != ""

  # Like `File.stat/1`, but without asking a process, which there is only one of.
  defp stat(path) do
    with {:ok, info} <- :file.read_file_info(path, [:raw]),
         do: {:ok, File.Stat.from_record(info)}
  end

  # The bytes from `offset` up to and including a newline, or "" if there is
  # no complete line yet.
  defp read_lines(file, offset, max_bytes, chunks) do
    case :file.pread(file, offset, max_bytes) do
      {:ok, chunk} ->
        case :binary.matches(chunk, "\n") do
          [] ->
            read_lines(file, offset + byte_size(chunk), max_bytes, [chunks, chunk])

          newlines ->
            {last, 1} = List.last(newlines)
            {:ok, IO.iodata_to_binary([chunks, binary_part(chunk, 0, last + 1)])}
        end

      :eof ->
        {:ok, ""}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode(data) do
    data
    |> :binary.split("\n", [:global, :trim_all])
    |> Enum.flat_map(fn line ->
      # Copied strings do not keep the whole chunk alive.
      case Jason.decode(line, strings: :copy) do
        {:ok, %{} = object} -> [object]
        _ -> []
      end
    end)
  end
end
