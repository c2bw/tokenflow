defmodule TokenFlow.Readers.Shared do
  @moduledoc """
  What the readers have in common.
  """

  @doc """
  Lists the `*.jsonl` files under `root`, at any depth, sorted.

  Links inside `root` are not followed, so that no file is found twice. This
  means that what is in a symlinked folder is not found. A missing `root`
  gives `[]`.
  """
  @spec jsonl_files(Path.t()) :: [Path.t()]
  def jsonl_files(root), do: root |> walk() |> elem(0) |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  @doc """
  Like `File.ls/1`, but with the names that are not UTF-8.

  `File.ls/1` leaves those out and logs them.
  """
  @spec list(Path.t()) :: {:ok, [binary()]} | {:error, File.posix()}
  def list(folder) do
    with {:ok, names} <- :file.list_dir_all(folder) do
      # The others are binaries already, with the bytes of the name.
      {:ok, Enum.map(names, &if(is_list(&1), do: List.to_string(&1), else: &1))}
    end
  end

  @doc """
  Returns the token count under `key`, which is 0 if it is missing or null.
  """
  @spec count(map(), String.t()) :: {:ok, non_neg_integer()} | :error
  def count(usage, key) do
    case Map.get(usage, key) do
      nil -> {:ok, 0}
      n when is_integer(n) and n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  @doc """
  Says whether the format looks changed, given the usage objects of all lines of a
  read that should have one: there are some, and `valid?` holds for none of them.
  """
  @spec check_usages([term()], (term() -> boolean())) :: :ok | {:error, :unexpected_format}
  def check_usages(usages, valid? \\ &usage?/1) do
    if usages != [] and not Enum.any?(usages, valid?),
      do: {:error, :unexpected_format},
      else: :ok
  end

  @doc "The result of a read that skipped this many calls, see `TokenFlow.Reader`."
  @spec read_result([TokenFlow.Call.t()], TokenFlow.Reader.position(), non_neg_integer()) ::
          {:ok, [TokenFlow.Call.t()], TokenFlow.Reader.position()}
          | {:ok, [TokenFlow.Call.t()], TokenFlow.Reader.position(), pos_integer()}
  def read_result(calls, position, 0), do: {:ok, calls, position}
  def read_result(calls, position, skipped), do: {:ok, calls, position, skipped}

  @doc "Whether this is a usage object with both `input_tokens` and `output_tokens`."
  @spec usage?(term()) :: boolean()
  def usage?(%{"input_tokens" => input, "output_tokens" => output}),
    do: is_integer(input) and is_integer(output)

  def usage?(_usage), do: false

  @doc """
  Finds all `*.jsonl` files and all folders below `folder`, each with the Unix time
  of its last change. Links are not followed.
  """
  @spec walk(Path.t()) :: {files :: [{Path.t(), integer()}], folders :: [{Path.t(), integer()}]}
  # Not `Path.wildcard/2`: folder names may contain glob characters.
  def walk(folder), do: walk(folder, {[], []})

  @doc "Like `walk/1`, for these entries themselves and what is below them."
  @spec walk_entries([Path.t()]) ::
          {files :: [{Path.t(), integer()}], folders :: [{Path.t(), integer()}]}
  def walk_entries(paths), do: Enum.reduce(paths, {[], []}, &entry/2)

  defp walk(folder, found) do
    case list(folder) do
      {:ok, names} -> Enum.reduce(names, found, &entry(Path.join(folder, &1), &2))
      {:error, _} -> found
    end
  end

  defp entry(path, {files, folders} = found) do
    # Raw, as asking the file server for each file takes much longer.
    case :file.read_link_info(path, [:raw, time: :posix]) do
      {:ok, info} ->
        %File.Stat{type: type, mtime: changed} = File.Stat.from_record(info)

        cond do
          type == :directory -> walk(path, {files, [{path, changed} | folders]})
          type == :regular and jsonl?(path) -> {[{path, changed} | files], folders}
          true -> found
        end

      {:error, _} ->
        found
    end
  end

  defp jsonl?(path), do: String.ends_with?(path, ".jsonl")
end
