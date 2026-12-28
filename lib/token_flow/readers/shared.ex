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
  def jsonl_files(root), do: root |> walk() |> Enum.sort()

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
  read that should have one: there are some, and none has both `input_tokens` and
  `output_tokens`.
  """
  @spec check_usages([term()]) :: :ok | {:error, :unexpected_format}
  def check_usages(usages) do
    if usages != [] and not Enum.any?(usages, &usage?/1),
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

  # Not `Path.wildcard/2`: folder names may contain glob characters.
  defp walk(folder) do
    case list(folder) do
      {:ok, names} -> Enum.flat_map(names, &entry(Path.join(folder, &1)))
      {:error, _} -> []
    end
  end

  defp entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        walk(path)

      {:ok, %File.Stat{type: :regular}} ->
        if String.ends_with?(path, ".jsonl"), do: [path], else: []

      _ ->
        []
    end
  end
end
