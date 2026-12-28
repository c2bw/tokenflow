defmodule TokenFlow.Reader do
  @moduledoc """
  Reads the finished model calls that one harness writes to disk.

  A reader only reads: it writes nothing into the harness's folders. Only
  counts, model names, harness names, times and the ids of calls may leave it.

  ## Positions

  A position says how far a file has been read. It is a map with string keys
  and JSON-safe values, so it can be stored and handed back unchanged. `nil`
  means "from the start".

  `c:read/2` may return only part of what is new. A caller repeats it, passing
  the position it got back, until the position stops changing.

  ## Skipped calls

  A line that should be a call, but cannot be understood, is skipped, so that it
  does not hold up the others. A read that skipped some says how many, as these
  calls are missing in the counts.

  ## Errors

  Errors are bare atoms. They never carry file content.
  """

  alias TokenFlow.Call

  @type position :: %{optional(String.t()) => term()}

  @doc """
  Lists the files under `root` that this reader reads.

  A missing `root` gives `[]`. To tell that apart from a folder without files,
  the caller checks the folder.
  """
  @callback files(root :: Path.t()) :: [Path.t()]

  @doc """
  Whether the files are the `*.jsonl` ones at any depth of `root`, so that
  `TokenFlow.Listing` can find those that changed.

  Without this callback, `c:files/1` is asked each time.
  """
  @callback jsonl?() :: boolean()
  @optional_callbacks jsonl?: 0

  @doc """
  Returns the calls in the file at `path` that are new since `position`,
  together with the position to continue from, and the number of skipped calls if
  there are any.
  """
  @callback read(path :: Path.t(), position() | nil) ::
              {:ok, [Call.t()], position()}
              | {:ok, [Call.t()], position(), skipped :: pos_integer()}
              | {:error, atom()}
end
