defmodule TokenFlow.Readers.Pi do
  @moduledoc """
  Reads the session files of Pi.

  `root` is its sessions folder, `~/.pi/agent/sessions`.

  A call is an entry with usage: a reply of the assistant, the summary of a
  compaction or of a branch that was left, or a `usage` entry, as for keeping a
  cache warm. A summary doesn't name its model, and then has the one in use,
  which the position remembers. An entry is written when its call ends, and its
  time is that of the end. One without any tokens, as after an error, is no call.

  The sum in `totalTokens` is not used, as for some providers it is the size of
  the context.

  Forks copy entries to another file, which the store sorts out by their ids.
  An id has only eight characters and is unique in its session only, so the time
  of the entry is part of the id of a call.

  Subagents have session files of their own below the one that started them. A
  tool result can repeat their usage, so usage in tool results is not counted.

  If a read has entries that should have usage, and none has it as expected, the
  format is taken to have changed. A single one like that is skipped and reported.
  """

  @behaviour TokenFlow.Reader

  alias TokenFlow.Call
  alias TokenFlow.JsonLines
  alias TokenFlow.Readers.Shared

  @summaries ~w(compaction branch_summary)

  @impl true
  defdelegate files(root), to: Shared, as: :jsonl_files

  @impl true
  def jsonl?, do: true

  @impl true
  def read(path, position) do
    with {:ok, position} <- JsonLines.resume(path, position),
         {:ok, lines, offset} <- JsonLines.read(path, position["offset"]),
         :ok <- lines |> Enum.flat_map(&usage/1) |> Shared.check_usages(&usage?/1) do
      {results, model} = Enum.map_reduce(lines, position["model"] || "unknown", &line/2)
      {calls, position} = JsonLines.new_calls(for({:ok, call} <- results, do: call), position)

      position = Map.merge(position, %{"offset" => offset, "model" => model})
      Shared.read_result(calls, position, Enum.count(results, &(&1 == :skip)))
    end
  end

  # The usage of an entry that should have one, whatever is in its place.
  defp usage(%{"type" => "message", "message" => %{"role" => "assistant"} = message}),
    do: [message["usage"]]

  defp usage(%{"type" => "usage"} = entry), do: [entry["usage"]]

  defp usage(%{"type" => type, "usage" => usage}) when type in @summaries and usage != nil,
    do: [usage]

  defp usage(_entry), do: []

  defp usage?(%{"input" => input, "output" => output}),
    do: is_integer(input) and is_integer(output)

  defp usage?(_usage), do: false

  # Returns the call of a line, `:skip` or `:none`, and the model in use after it.
  defp line(%{"type" => "model_change", "modelId" => model}, _model) when is_binary(model),
    do: {:none, model}

  defp line(entry, model) do
    case {usage(entry), entry} do
      {[], _} ->
        {:none, model}

      {[usage], %{"type" => "message", "message" => %{"model" => own}}} ->
        {call(entry, usage, own), if(is_binary(own), do: own, else: model)}

      {[usage], %{"type" => type}} when type in @summaries ->
        {call(entry, usage, model), model}

      {[usage], _} ->
        {call(entry, usage, entry["model"]), model}
    end
  end

  defp call(entry, usage, model) do
    with true <- usage?(usage) and is_binary(model),
         {:ok, input} <- Shared.count(usage, "input"),
         {:ok, cache_write} <- Shared.count(usage, "cacheWrite"),
         {:ok, cache_read} <- Shared.count(usage, "cacheRead"),
         {:ok, output} <- Shared.count(usage, "output"),
         %{"id" => id, "timestamp" => timestamp} when is_binary(id) and is_binary(timestamp) <-
           entry,
         {:ok, time, _} <- DateTime.from_iso8601(timestamp) do
      if input + cache_write + cache_read + output == 0 do
        :none
      else
        {:ok,
         %Call{
           harness: :pi,
           model: model,
           at: DateTime.to_unix(time, :microsecond),
           id: id <> " " <> timestamp,
           input: input,
           cache_write: cache_write,
           cache_read: cache_read,
           output: output
         }}
      end
    else
      _ -> :skip
    end
  end
end
