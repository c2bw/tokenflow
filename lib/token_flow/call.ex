defmodule TokenFlow.Call do
  @moduledoc """
  One finished model call, as counted by a harness.

  It holds counts, names, a time and an id only, never conversation content.

    * `at` is the finish time in Unix microseconds.
    * `id` is the id that the harness has for the call, or `nil`. It is the same
      in every file that repeats the call. The store keeps only a hash of it.
    * `input` is input neither read from nor written to a cache.
    * `cache_write` is input written to a cache.
    * `cache_read` is input read from a cache.
    * `output` includes reasoning.
  """

  @enforce_keys [:harness, :model, :at]
  defstruct [:harness, :model, :at, :id, input: 0, cache_write: 0, cache_read: 0, output: 0]

  @type t :: %__MODULE__{
          harness: :claude | :codex | :agy | :pi,
          model: String.t(),
          at: integer(),
          id: String.t() | nil,
          input: non_neg_integer(),
          cache_write: non_neg_integer(),
          cache_read: non_neg_integer(),
          output: non_neg_integer()
        }
end
