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
  Returns the calls in the file at `path` that are new since `position`,
  together with the position to continue from.
  """
  @callback read(path :: Path.t(), position() | nil) ::
              {:ok, [Call.t()], position()} | {:error, atom()}
end
