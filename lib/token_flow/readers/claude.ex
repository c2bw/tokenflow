defmodule TokenFlow.Readers.Claude do
  @moduledoc """
  Reads the session files of Claude Code.

  `root` is its projects folder, `~/.claude/projects`.

  One message is often written on several lines with equal usage. These lines
  follow each other among the lines with usage, so the position remembers the
  id of the last message, and the call takes the time of its first line. A forked
  session repeats them in another file, which the store sorts out by their ids.

  If a read has lines that should have usage, and none has it as expected, the
  format is taken to have changed. A single line like that is skipped and reported.
  """

  @behaviour TokenFlow.Reader

  alias TokenFlow.Call
  alias TokenFlow.JsonLines
  alias TokenFlow.Readers.Shared

  @impl true
  defdelegate files(root), to: Shared, as: :jsonl_files

  @impl true
  def jsonl?, do: true

  @impl true
  def read(path, position) do
    with {:ok, position} <- JsonLines.resume(path, position),
         {:ok, lines, offset} <- JsonLines.read(path, position["offset"]),
         :ok <- lines |> Enum.flat_map(&usage/1) |> Shared.check_usages() do
      {calls, last_id} = Enum.flat_map_reduce(lines, position["last_id"], &new_message/2)
      {calls, position} = JsonLines.new_calls(calls, position)

      position = Map.merge(position, %{"offset" => offset, "last_id" => last_id})
      Shared.read_result(calls, position, Enum.count(lines, &skipped?/1))
    end
  end

  # The usage of a line that should have one, whatever is in its place.
  defp usage(%{"type" => "assistant", "message" => %{"model" => "<synthetic>"}}), do: []
  defp usage(%{"type" => "assistant", "message" => %{"usage" => usage}}), do: [usage]
  defp usage(%{"type" => "assistant"}), do: [nil]
  defp usage(_line), do: []

  defp skipped?(line), do: usage(line) != [] and parse(line) == :skip

  defp new_message(line, last_id) do
    case parse(line) do
      {:ok, ^last_id, _call} -> {[], last_id}
      {:ok, id, call} -> {[call], id}
      :skip -> {[], last_id}
    end
  end

  defp parse(%{
         "type" => "assistant",
         "timestamp" => timestamp,
         "message" => %{"id" => id, "model" => model, "usage" => %{} = usage}
       })
       when is_binary(id) and is_binary(model) and model != "<synthetic>" and
              is_binary(timestamp) do
    with true <- Shared.usage?(usage),
         {:ok, time, _} <- DateTime.from_iso8601(timestamp),
         {:ok, input} <- Shared.count(usage, "input_tokens"),
         {:ok, cache_write} <- Shared.count(usage, "cache_creation_input_tokens"),
         {:ok, cache_read} <- Shared.count(usage, "cache_read_input_tokens"),
         {:ok, output} <- Shared.count(usage, "output_tokens") do
      {:ok, id,
       %Call{
         harness: :claude,
         model: model,
         at: DateTime.to_unix(time, :microsecond),
         id: id,
         input: input,
         cache_write: cache_write,
         cache_read: cache_read,
         output: output
       }}
    else
      _ -> :skip
    end
  end

  defp parse(_line), do: :skip
end
