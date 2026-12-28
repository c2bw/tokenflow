defmodule TokenFlow.Listing do
  @moduledoc """
  Finds the `*.jsonl` files that can have new calls, without going through the
  whole folder each time.

  A harness can leave thousands of files and folders behind, nearly all of which
  never change again. So `full/2` goes through all of them, and `quick/1`, for the
  time until the next full one, only looks again at what is likely to change:

    * files that changed within the last two days,
    * new names in the root, in the folders in it, and in folders that changed
      within the last two days, with all that is below them.

  Anything else, such as an old session that goes on, waits for the next full one.

  A file that did not change for 31 days is left out, as its calls are too old to
  be counted. In the first import that is a year. Links are not followed, see `TokenFlow.Readers.Shared.jsonl_files/1`.
  """

  alias TokenFlow.Readers.Shared

  @day 86_400
  @hot_days 2
  @old_days 31
  @history_days 366

  @enforce_keys [:folders, :known, :files]
  defstruct [:folders, :known, :files]

  @typedoc """
  The folders to look at again, the names known in each of them, and the files that
  changed lately.
  """
  @type t :: %__MODULE__{
          folders: [Path.t()],
          known: MapSet.t(Path.t()),
          files: [Path.t()]
        }

  @doc """
  Goes through all of `root`. Returns the files to read, and what `quick/1` needs.

  `now` is in Unix seconds. With `history?` also files that did not change for up to
  a year are read.
  """
  @spec full(Path.t(), integer(), boolean()) :: {[Path.t()], t()}
  def full(root, now \\ System.os_time(:second), history? \\ false) do
    old_days = if history?, do: @history_days, else: @old_days
    {files, folders} = Shared.walk(root)
    # The folders of projects, in which new sessions begin.
    near = for {path, _} <- folders, Path.dirname(path) == root, do: path
    hot = for {path, changed} <- folders, changed >= now - @hot_days * @day, do: path
    looked_at = MapSet.new([root | near] ++ hot)

    known =
      for {path, _} <- files ++ folders,
          MapSet.member?(looked_at, Path.dirname(path)),
          into: MapSet.new(),
          do: path

    listing = %__MODULE__{
      folders: Enum.sort(looked_at),
      known: known,
      files: changed_since(files, now - @hot_days * @day)
    }

    {changed_since(files, now - old_days * @day), listing}
  end

  @doc "Returns the files that changed lately, with those that are new, and the listing after it."
  @spec quick(t()) :: {[Path.t()], t()}
  def quick(%__MODULE__{} = listing) do
    new =
      for folder <- listing.folders,
          {:ok, names} <- [Shared.list(folder)],
          name <- names,
          path = Path.join(folder, name),
          not MapSet.member?(listing.known, path),
          do: path

    {files, folders} = Shared.walk_entries(new)
    files = Enum.map(files, &elem(&1, 0))
    folders = Enum.map(folders, &elem(&1, 0))

    listing = %{
      listing
      | folders: Enum.uniq(listing.folders ++ folders),
        # Also what is neither a file to read nor a folder, so that it is met once.
        known: MapSet.union(listing.known, MapSet.new(new ++ files ++ folders)),
        files: Enum.uniq(listing.files ++ files)
    }

    {Enum.sort(listing.files), listing}
  end

  defp changed_since(files, time),
    do: Enum.sort(for {path, changed} <- files, changed >= time, do: path)
end
