defmodule TokenFlow.CrashReport do
  @moduledoc """
  Keeps what a process works with out of the report of its crash.

  The state, the last message and the reason of a crash can hold calls, positions
  and paths, and so can the arguments in a stack trace. Only names, atoms and
  places in the code are left.
  """

  @doc "For `c:GenServer.format_status/1`."
  @spec format_status(:gen_server.format_status()) :: :gen_server.format_status()
  def format_status(status) do
    Map.new(status, fn
      {:reason, reason} -> {:reason, name(reason)}
      {:log, _} -> {:log, []}
      {key, _} -> {key, :hidden}
    end)
  end

  @doc """
  A translator for `Logger.add_translator/1`, which takes the arguments out of
  stack traces.

  A process has no say in them: if no clause of a function fits, the trace has
  its arguments, and `c:GenServer.format_status/1` does not get to see it.
  """
  def translate(
        min_level,
        level,
        :report,
        {:logger, %{label: {:gen_server, :terminate}, reason: {reason, [_ | _] = trace}} = report}
      ) do
    report = %{report | reason: {reason, Enum.map(trace, &frame/1)}}
    Logger.Translator.translate(min_level, level, :report, {:logger, report})
  end

  def translate(_min_level, _level, _kind, _message), do: :none

  defp name(reason) when is_atom(reason), do: reason
  defp name(%module{}), do: module
  defp name(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: name(elem(reason, 0))
  defp name(_reason), do: :hidden

  defp frame({module, function, args, location}) when is_list(args),
    do: {module, function, length(args), location}

  defp frame(other), do: other
end
