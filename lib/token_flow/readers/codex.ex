defmodule TokenFlow.Readers.Codex do
  @moduledoc """
  Reads the session files of Codex.

  `root` is its sessions folder, `~/.codex/sessions`.

  Newer versions write one `token_usage_record` per call. A record that
  repeats the response id of the one before it is skipped. A record may lack
  a model, and then has that of the latest `turn_context` line.

  Older versions only write `token_count` lines with running totals, and a
  call is what the totals grew by since the line before. Newer files have
  these lines too, so they are ignored from the first record on. The model of
  such a call is also that of the latest `turn_context` line. It has no id.

  If a read has records, or `token_count` lines that are in use, and none of them
  has usage as expected, the format is taken to have changed. A single line like
  that is skipped and reported. A new name for the records themselves is not noticed.

  The position carries what a later read needs for this: the last response id,
  whether a record was seen, the running totals and the model. When the file
  is started again they are built up anew from its lines, including those of
  calls that are skipped because they may have been counted before.
  """

  @behaviour TokenFlow.Reader

  alias TokenFlow.Call
  alias TokenFlow.JsonLines
  alias TokenFlow.Readers.Shared

  # The counts of a usage object that are used, in the order of `call/4`.
  @keys ~w(input_tokens cached_input_tokens cache_write_input_tokens output_tokens)
  @zero Map.new(@keys, &{&1, 0})

  @impl true
  defdelegate files(root), to: Shared, as: :jsonl_files

  @impl true
  def jsonl?, do: true

  @impl true
  def read(path, position) do
    with {:ok, position} <- JsonLines.resume(path, position),
         {:ok, lines, offset} <- JsonLines.read(path, position["offset"]) do
      state = %{
        "last_id" => position["last_id"],
        "records" => position["records"] || false,
        "totals" => position["totals"] || @zero,
        "model" => position["model"] || "unknown"
      }

      {calls, state} = Enum.flat_map_reduce(lines, state, &line/2)

      with :ok <- check_format(lines, state) do
        {calls, position} = JsonLines.new_calls(calls, position)
        position = position |> Map.merge(state) |> Map.put("offset", offset)
        Shared.read_result(calls, position, skipped(lines, state))
      end
    end
  end

  # The running totals are in use as long as no record was seen, also in this read.
  defp check_format(lines, state),
    do: lines |> Enum.flat_map(&usage(&1, state)) |> Shared.check_usages()

  # How many lines in use are no call because of what is in them. A record that
  # repeats the one before is none of these.
  defp skipped(lines, state) do
    Enum.count(lines, fn line ->
      case usage(line, state) do
        [] -> false
        [usage] -> not id?(line) or time(line) == :error or counts(usage) == :error
      end
    end)
  end

  defp id?(%{"type" => "token_usage_record", "payload" => %{"response_id" => id}}),
    do: is_nil(id) or is_binary(id)

  defp id?(_line), do: true

  defp usage(line, %{"records" => true}), do: record_usage(line)
  defp usage(line, _state), do: total_usage(line)

  # The usage of a line that should have one, whatever is in its place.
  defp record_usage(%{"type" => "token_usage_record", "payload" => %{"usage" => usage}}),
    do: [usage]

  defp record_usage(%{"type" => "token_usage_record"}), do: [nil]
  defp record_usage(_line), do: []

  defp total_usage(%{
         "type" => "event_msg",
         "payload" => %{"type" => "token_count", "info" => info}
       })
       when info != nil do
    case info do
      %{"total_token_usage" => usage} -> [usage]
      _ -> [nil]
    end
  end

  defp total_usage(_line), do: []

  # Returns the calls that a line adds, and the state after it.
  defp line(%{"type" => "token_usage_record"} = line, state) do
    state = %{state | "records" => true}
    last_id = state["last_id"]

    with %{"payload" => %{"usage" => usage} = payload} <- line,
         id when is_nil(id) or (is_binary(id) and id != last_id) <- payload["response_id"],
         {:ok, at} <- time(line),
         {:ok, counts} <- counts(usage) do
      {[call(record_model(payload, state), at, id, counts)], %{state | "last_id" => id}}
    else
      _ -> {[], state}
    end
  end

  defp line(
         %{
           "type" => "event_msg",
           "payload" => %{"type" => "token_count", "info" => %{"total_token_usage" => usage}}
         } = line,
         %{"records" => false} = state
       ) do
    with {:ok, at} <- time(line),
         {:ok, totals} <- counts(usage) do
      {increase(state, totals, at), %{state | "totals" => totals}}
    else
      _ -> {[], state}
    end
  end

  defp line(%{"type" => "turn_context", "payload" => %{"model" => model}}, state)
       when is_binary(model) do
    {[], %{state | "model" => model}}
  end

  defp line(_line, state), do: {[], state}

  # Older versions leave the model out of their records.
  defp record_model(%{"model" => model}, _state) when is_binary(model), do: model
  defp record_model(_payload, state), do: state["model"]

  # The call, if any, that took the running totals to `totals`.
  defp increase(%{"totals" => before, "model" => model}, totals, at) do
    # A total that fell means that the counter was started again.
    before = if Enum.any?(@keys, &(totals[&1] < before[&1])), do: @zero, else: before

    case Map.new(@keys, &{&1, totals[&1] - before[&1]}) do
      @zero -> []
      grown -> [call(model, at, nil, grown)]
    end
  end

  # Input read from or written to a cache is part of `input_tokens`.
  defp call(model, at, id, counts) do
    [input, cached, written, output] = Enum.map(@keys, &counts[&1])

    %Call{
      harness: :codex,
      model: model,
      at: at,
      id: id,
      input: max(input - cached - written, 0),
      cache_write: written,
      cache_read: cached,
      output: output
    }
  end

  # Without input and output it is no usage, and no running total that fell to zero.
  defp counts(usage) do
    if Shared.usage?(usage) do
      Enum.reduce_while(@keys, {:ok, %{}}, fn key, {:ok, counts} ->
        case Shared.count(usage, key) do
          {:ok, n} -> {:cont, {:ok, Map.put(counts, key, n)}}
          :error -> {:halt, :error}
        end
      end)
    else
      :error
    end
  end

  defp time(%{"timestamp" => timestamp}) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, time, _} -> {:ok, DateTime.to_unix(time, :microsecond)}
      _ -> :error
    end
  end

  defp time(_line), do: :error
end
