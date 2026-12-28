defmodule TokenFlow.StoreCase do
  @moduledoc """
  What the tests of `TokenFlow.Store` share. They are in several modules, as only
  modules run at the same time.
  """

  use ExUnit.CaseTemplate

  import ExUnit.CaptureLog

  alias TokenFlow.Call
  alias TokenFlow.Store

  # A Monday, 12:34:56 UTC.
  @now DateTime.to_unix(~U[2026-12-28 12:34:56Z])

  using do
    quote do
      import TokenFlow.StoreCase

      @moduletag :tmp_dir
      @moduletag :capture_log
    end
  end

  setup %{tmp_dir: tmp_dir} do
    clock = start_supervised!({Agent, fn -> @now * 1_000_000 end})
    %{dir: Path.join(tmp_dir, "data"), clock: clock}
  end

  @doc "The time at which each test begins, in Unix seconds."
  def now, do: @now

  def start(context, opts \\ []) do
    clock = context[:ticking] || fn -> Agent.get(context.clock, & &1) end
    # Without a name, as others run at the same time.
    # Most tests are about the time after the first import.
    defaults = [dir: context.dir, clock: clock, name: nil, import_history: false]
    opts = Keyword.merge(defaults, opts)
    start_supervised({Store, opts}, id: make_ref(), restart: :temporary)
  end

  def start!(context, opts \\ []) do
    {:ok, store} = start(context, opts)
    store
  end

  def set_clock(context, seconds),
    do: Agent.update(context.clock, fn _ -> seconds * 1_000_000 end)

  # Kills the store at a step, as a crash does.
  def dies_at(step),
    do: [hook: fn at -> if at == step, do: Process.exit(self(), :kill), else: :ok end]

  # Makes steps of TempoDB on disk fail while they are in the returned agent.
  def faults do
    agent = start_supervised!({Agent, fn -> [] end}, id: make_ref())

    hook = fn step, _path ->
      if step in Agent.get(agent, & &1), do: {:error, :eio}, else: :ok
    end

    {agent, [db_options: [fault_hook: hook]]}
  end

  # Each has an id of its own, unless the test gives one, or `nil`.
  def call(second, fields \\ []) do
    id = "msg_#{System.unique_integer([:positive])}"

    struct!(
      %Call{harness: :claude, model: "model-a", at: second * 1_000_000, id: id, input: 1},
      fields
    )
  end

  def usage(store, range) do
    {:ok, usage} = Store.usage(range, store)
    usage
  end

  def total(store, range \\ "30d"), do: usage(store, range).totals["claude"].input

  # The points as TempoDB has them.
  def points(store) do
    {:ok, points} = TempoDB.query(:sys.get_state(store).db, "usage", tags: [harness: "claude"])
    Enum.map(points, &{DateTime.to_unix(&1.timestamp), &1.tags["model"], &1.fields})
  end

  def maintain(store), do: :ok = TempoDB.maintain(:sys.get_state(store).db)

  # The times in the measurement of ids.
  def seen(store) do
    case TempoDB.query(:sys.get_state(store).db, "seen") do
      {:ok, points} -> Enum.map(points, &DateTime.to_unix(&1.timestamp))
      {:error, :unknown_measurement} -> []
    end
  end

  # Only the lines of this store, as other tests log at the same time.
  def log_of(store, fun) do
    [format: "$metadata$message\n", metadata: [:pid]]
    |> capture_log(fun)
    |> String.split("\n")
    |> Enum.filter(&String.contains?(&1, "pid=#{:erlang.pid_to_list(store)} "))
    |> Enum.join("\n")
  end
end
