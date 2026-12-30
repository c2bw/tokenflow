defmodule TokenFlow.CollectorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias TokenFlow.Call
  alias TokenFlow.Collector
  alias TokenFlow.Readers.Claude
  alias TokenFlow.Store

  @moduletag :tmp_dir
  @moduletag :capture_log

  # What a test wants its readers to do is kept under their root, so that one
  # module serves every harness.
  defmodule FakeReader do
    @behaviour TokenFlow.Reader

    @impl true
    def files(root), do: :persistent_term.get({__MODULE__, root}).files.()

    @impl true
    def read(path, position),
      do: :persistent_term.get({__MODULE__, Path.dirname(path)}).read.(path, position)
  end

  # Takes the place of the store: keeps the positions, tells the test about
  # each commit and answers with what `reply` returns.
  defmodule FakeStore do
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init({test, reply, positions}),
      do: {:ok, %{test: test, reply: reply, positions: positions}}

    @impl true
    def handle_call(:positions, _from, state), do: {:reply, state.positions, state}

    def handle_call(:importing_history?, _from, state), do: {:reply, false, state}

    def handle_call({:commit, calls, positions}, _from, state) do
      send(state.test, {:commit, calls, positions})
      positions = Map.merge(state.positions, positions)
      {:reply, state.reply.(), %{state | positions: positions}}
    end

    def handle_call({:forget, keys}, _from, state) do
      send(state.test, {:forget, Enum.sort(keys)})
      reply = state.reply.()
      dropped = if reply == :ok, do: keys, else: []
      {:reply, reply, %{state | positions: Map.drop(state.positions, dropped)}}
    end
  end

  @call %Call{harness: :claude, model: "model-a", at: 0, input: 1}

  defp store(reply \\ fn -> :ok end, positions \\ %{}),
    do: start_supervised!({FakeStore, {self(), reply, positions}}, id: make_ref())

  # A reader entry with its own root. By default it has one file, `a`, which
  # holds one call.
  defp reader(context, harness, behaviour \\ []) do
    root = Path.join(context.tmp_dir, "#{harness}")
    File.mkdir_p!(root)

    behaviour =
      Map.merge(
        %{files: fn -> [Path.join(root, "a")] end, read: once([@call])},
        Map.new(behaviour)
      )

    :persistent_term.put({FakeReader, root}, behaviour)
    on_exit(fn -> :persistent_term.erase({FakeReader, root}) end)
    {harness, FakeReader, root}
  end

  # A `read` of a file that holds these calls.
  defp once(calls) do
    fn
      _path, nil -> {:ok, calls, %{"n" => 1}}
      _path, position -> {:ok, [], position}
    end
  end

  # A `files` that tells the test about each round.
  defp telling(files \\ []) do
    test = self()

    fn ->
      send(test, {:round, self()})
      files
    end
  end

  defp collector(store, readers, interval \\ 10, more \\ []) do
    name = :"collector#{System.unique_integer([:positive])}"
    opts = [store: store, readers: readers, interval: interval, name: name] ++ more
    start_supervised!({Collector, opts}, id: name)
  end

  defp readers(collector), do: Collector.status(collector).readers

  defp eventually(fun, tries \\ 500) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(5)
        eventually(fun, tries - 1)
    end
  end

  # Waits until `n` more rounds have started.
  defp rounds(n), do: for(_ <- 1..n, do: assert_receive({:round, _}, 2_000))

  describe "status" do
    test "a missing folder is not found, before and after a round", context do
      root = Path.join(context.tmp_dir, "missing")
      {_, _, present} = reader(context, :codex, files: telling())
      readers = [{:claude, FakeReader, root}, {:codex, FakeReader, present}]
      collector = collector(store(), readers)

      assert readers(collector) == %{claude: :not_found, codex: :ok}
      rounds(2)
      assert readers(collector) == %{claude: :not_found, codex: :ok}
    end

    test "a root that cannot be listed is failing with the reason", context do
      root = Path.join(context.tmp_dir, "file")
      File.write!(root, "")
      collector = collector(store(), [{:claude, FakeReader, root}])

      eventually(fn -> readers(collector) == %{claude: {:failing, :enotdir}} end)
    end

    test "answers during a long import", context do
      test = self()

      read = fn _, _ ->
        send(test, {:reading, self()})

        receive do
          :go -> {:ok, [], nil}
        end
      end

      collector = collector(store(), [reader(context, :claude, read: read)])
      assert_receive {:reading, _}

      assert readers(collector) == %{claude: :ok}
    end
  end

  describe "a round" do
    test "reads a file until its position stops changing", context do
      read = fn
        _, nil -> {:ok, [%{@call | at: 1}], %{"n" => 1}}
        _, %{"n" => 1} -> {:ok, [%{@call | at: 2}], %{"n" => 2}}
        _, position -> {:ok, [], position}
      end

      collector(store(), [reader(context, :claude, read: read)])

      assert_receive {:commit, [%{at: 1}, %{at: 2}], positions}
      assert positions == %{"claude/a" => %{"n" => 2}}
      refute_receive {:commit, _, _}, 50
    end

    test "commits about every 5,000 calls and at the end of each reader", context do
      read = fn
        _, position when position in [nil, %{"n" => 1}, %{"n" => 2}] ->
          n = (position["n"] || 0) + 1
          {:ok, List.duplicate(@call, 3_000), %{"n" => n}}

        _, position ->
          {:ok, [], position}
      end

      collector(store(), [reader(context, :claude, read: read), reader(context, :codex)])
      path = "claude/a"

      assert_receive {:commit, first, %{^path => %{"n" => 2}}}
      assert_receive {:commit, second, %{^path => %{"n" => 3}}}
      assert_receive {:commit, third, third_positions}
      assert Enum.map([first, second, third], &length/1) == [6_000, 3_000, 1]
      assert Map.keys(third_positions) == ["codex/a"]
    end

    test "stops after a commit error and starts again from the store", context do
      test = self()

      read = fn
        _, position ->
          n = position["n"] || 0
          send(test, {:read_from, n})

          if n < 2,
            do: {:ok, List.duplicate(@call, 5_000), %{"n" => n + 1}},
            else: {:ok, [], position}
      end

      failed = :counters.new(1, [])

      reply = fn ->
        :counters.add(failed, 1, 1)

        if :counters.get(failed, 1) == 1,
          do: {:error, {:unknown_outcome, "SECRET-MARKER"}},
          else: :ok
      end

      claude = reader(context, :claude, read: read)
      codex = reader(context, :codex, files: telling())

      log =
        capture_log(fn ->
          collector = collector(store(reply), [claude, codex], 500)

          assert_receive {:commit, _, _}
          assert_received {:read_from, 0}
          # The rest of the round is left out.
          refute_receive {:round, _}, 100
          refute_received {:read_from, _}

          # The store accepted the batch despite the error.
          assert_receive {:read_from, 1}, 5_000
          assert readers(collector) == %{claude: :ok, codex: :ok}
        end)

      assert log =~ "unknown_outcome"
      refute log =~ "SECRET-MARKER"
    end

    test "a store that is down ends the round, not the collector", context do
      store = store()
      GenServer.stop(store)

      log =
        capture_log(fn ->
          {_, _, root} = entry = reader(context, :claude, files: telling())
          assert File.dir?(root)
          collector = collector(store, [entry])
          Process.sleep(60)
          assert readers(collector) == %{claude: :ok}
        end)

      # Once, not every round.
      assert count(log, "the store is failing: crashed") == 1
    end

    test "logs store trouble when it begins and when it ends", context do
      commits = :counters.new(1, [])

      reply = fn ->
        :counters.add(commits, 1, 1)
        if :counters.get(commits, 1) <= 3, do: {:error, :enospc}, else: :ok
      end

      log =
        capture_log(fn ->
          collector(store(reply), [reader(context, :claude)])

          assert_receive {:commit, [_], _}
          # With nothing new to commit, the store is asked until a commit succeeds.
          for _ <- 1..3, do: assert_receive({:commit, [], positions} when positions == %{}, 2_000)
          refute_receive {:commit, _, _}, 100
        end)

      assert count(log, "the store is failing: enospc") == 1
      assert count(log, "the store answers again, with nothing pending") == 1
    end

    test "a failure found before a commit that fails still reaches the status", context do
      {_, _, root} = claude = reader(context, :claude)

      read = fn path, position ->
        cond do
          Path.basename(path) == "a" -> {:error, :eacces}
          position == nil -> {:ok, List.duplicate(@call, 5_000), %{"n" => 1}}
          true -> {:ok, [], position}
        end
      end

      files = fn -> [Path.join(root, "a"), Path.join(root, "b")] end
      claude = put_behaviour(claude, %{files: files, read: read})
      collector = collector(store(fn -> {:error, :enospc} end), [claude], 60_000)

      assert_receive {:commit, _, _}
      eventually(fn -> readers(collector) == %{claude: {:failing, :eacces}} end)
    end
  end

  describe "errors" do
    test "a file error leaves the other files and readers to be read", context do
      {_, _, root} = claude = reader(context, :claude)
      files = [Path.join(root, "a"), Path.join(root, "b")]

      read = fn path, position ->
        if Path.basename(path) == "a",
          do: {:error, :eacces},
          else: once([@call]).(path, position)
      end

      claude = put_behaviour(claude, %{files: fn -> files end, read: read})
      codex = reader(context, :codex)

      log =
        capture_log(fn ->
          collector = collector(store(), [claude, codex])

          assert_receive {:commit, [_], positions}
          assert Map.keys(positions) == ["claude/b"]
          assert_receive {:commit, [_], positions}
          assert Map.keys(positions) == ["codex/a"]
          Process.sleep(60)
          assert readers(collector) == %{claude: {:failing, :eacces}, codex: :ok}
        end)

      # Once, not every round.
      assert count(log, "claude is failing: eacces") == 1
    end

    test "a harness is ok again after a round without errors", context do
      broken = :counters.new(1, [])
      :counters.add(broken, 1, 1)

      read = fn path, position ->
        if :counters.get(broken, 1) == 1,
          do: {:error, :eio},
          else: once([@call]).(path, position)
      end

      log =
        capture_log(fn ->
          collector = collector(store(), [reader(context, :claude, read: read)])
          eventually(fn -> readers(collector) == %{claude: {:failing, :eio}} end)
          :counters.add(broken, 1, -1)
          eventually(fn -> readers(collector) == %{claude: :ok} end)
        end)

      assert log =~ "claude is ok again"
    end

    # A `read` whose file has a call and these skipped ones, all in one read.
    defp skipping(skipped) do
      fn
        _path, nil -> {:ok, [@call], %{"n" => 1}, skipped}
        _path, position -> {:ok, [], position}
      end
    end

    test "skipped calls are reported for a while, and the others are counted", context do
      files = telling([Path.join([context.tmp_dir, "claude", "a"])])
      claude = reader(context, :claude, files: files, read: skipping(3))
      codex = reader(context, :codex)
      failing = %{claude: {:failing, :skipped_calls}, codex: :ok}

      log =
        capture_log(fn ->
          collector = collector(store(), [claude, codex], 10, report_skipped: 400)
          assert_receive {:commit, [@call], _}
          eventually(fn -> readers(collector) == failing end)
          # Later rounds skip nothing.
          rounds(3)
          assert readers(collector) == failing
          eventually(fn -> readers(collector) == %{claude: :ok, codex: :ok} end)
        end)

      assert log =~ "claude is failing: skipped_calls, 3 calls"
      assert log =~ "claude is ok again"
      assert length(String.split(log, "skipped_calls")) == 2
    end

    test "a file error is named before skipped calls", context do
      root = Path.join(context.tmp_dir, "claude")
      files = fn -> [Path.join(root, "a"), Path.join(root, "b")] end

      read = fn path, position ->
        if Path.basename(path) == "b", do: {:error, :eio}, else: skipping(1).(path, position)
      end

      collector = collector(store(), [reader(context, :claude, files: files, read: read)])
      eventually(fn -> readers(collector) == %{claude: {:failing, :eio}} end)
    end

    test "skipped calls are reported also if their commit fails on the way", context do
      calls = List.duplicate(@call, 5_000)
      read = fn _, nil -> {:ok, calls, %{"n" => 1}, 1} end
      store = store(fn -> {:error, :enospc} end)
      collector = collector(store, [reader(context, :claude, read: read)], 60_000)
      eventually(fn -> readers(collector) == %{claude: {:failing, :skipped_calls}} end)
    end

    for {how, fail, reason} <- [
          {"returns an error", quote(do: {:error, :eio}), :eio},
          {"raises", quote(do: raise("boom")), :crashed}
        ] do
      test "a reader that #{how} after a chunk has that chunk committed", context do
        tries = :counters.new(1, [])

        read = fn
          _, nil ->
            {:ok, [%{@call | at: 1}], %{"n" => 1}}

          _, %{"n" => 1} ->
            :counters.add(tries, 1, 1)

            if :counters.get(tries, 1) == 1,
              do: unquote(fail),
              else: {:ok, [%{@call | at: 2}], %{"n" => 2}}

          _, position ->
            {:ok, [], position}
        end

        path = "claude/a"
        collector = collector(store(), [reader(context, :claude, read: read)], 300)

        assert_receive {:commit, [%{at: 1}], positions}
        assert positions == %{path => %{"n" => 1}}

        eventually(fn ->
          readers(collector) == %{claude: {:failing, unquote(reason)}}
        end)

        assert_receive {:commit, [%{at: 2}], positions}, 2_000
        assert positions == %{path => %{"n" => 2}}
      end
    end

    for reason <- [:changed, :enoent] do
      test "{:error, #{inspect(reason)}} is tried again and not reported", context do
        tries = :counters.new(1, [])

        read = fn path, position ->
          :counters.add(tries, 1, 1)

          if :counters.get(tries, 1) == 1,
            do: {:error, unquote(reason)},
            else: once([@call]).(path, position)
        end

        log =
          capture_log(fn ->
            collector = collector(store(), [reader(context, :claude, read: read)])
            assert_receive {:commit, [_], _}
            assert readers(collector) == %{claude: :ok}
          end)

        refute log =~ "failing"
      end
    end

    for {how, fail, logged} <- [
          {"raises", quote(do: raise("SECRET-MARKER")), "crashed (RuntimeError)"},
          {"throws", quote(do: throw("SECRET-MARKER")), "crashed (throw)"},
          {"exits", quote(do: exit({"SECRET-MARKER", []})), "crashed (exit)"},
          {"answers wrongly", quote(do: {:error, "SECRET-MARKER"}), "crashed (CaseClauseError)"}
        ],
        callback <- [:files, :read] do
      # A wrong answer of `files` is not told apart from a list here.
      if how != "answers wrongly" or callback == :read do
        test "a reader whose #{callback} #{how} is crashed and leaks nothing", context do
          behaviour =
            case unquote(callback) do
              :files -> [files: fn -> unquote(fail) end]
              :read -> [read: fn _, _ -> unquote(fail) end]
            end

          claude = reader(context, :claude, behaviour)
          codex = reader(context, :codex)

          log =
            capture_log(fn ->
              collector = collector(store(), [claude, codex])
              assert_receive {:commit, [_], _}
              eventually(fn -> readers(collector).claude == {:failing, :crashed} end)
              Process.sleep(30)
              assert readers(collector) == %{claude: {:failing, :crashed}, codex: :ok}
            end)

          assert log =~ "claude is failing: #{unquote(logged)}"
          refute log =~ "SECRET-MARKER"
        end
      end
    end
  end

  describe "the store in the status" do
    defp store_status(collector), do: Collector.status(collector).store

    for {error, reason} <- [
          {:enospc, :enospc},
          {{:unknown_outcome, %{reason: {:io, %{path: "SECRET-MARKER", reason: :enospc}}}},
           :enospc},
          {{:unavailable, %{reason: "SECRET-MARKER"}}, :unavailable},
          {"SECRET-MARKER", :unknown}
        ] do
      test "is failing with #{reason} after #{inspect(error)}, and ok again", context do
        failing = :counters.new(1, [])

        reply = fn ->
          if :counters.get(failing, 1) == 0,
            do: {:error, unquote(Macro.escape(error))},
            else: :ok
        end

        log =
          capture_log(fn ->
            collector = collector(store(reply), [reader(context, :claude)])
            eventually(fn -> store_status(collector) == {:failing, unquote(reason)} end)
            :counters.add(failing, 1, 1)
            eventually(fn -> store_status(collector) == :ok end)
          end)

        refute log =~ "SECRET-MARKER"
      end
    end

    test "is failing when it is down", context do
      store = store()
      GenServer.stop(store)
      collector = collector(store, [reader(context, :claude)])
      eventually(fn -> store_status(collector) == {:failing, :crashed} end)
    end

    test "is failing after a round died, and ok after a good one", context do
      test = self()

      files = fn ->
        send(test, {:round, self()})

        receive do
          :go -> []
          :die -> Process.exit(self(), :kill)
        end
      end

      collector = collector(store(), [reader(context, :claude, files: files)])
      assert store_status(collector) == :ok
      assert_receive {:round, round}
      send(round, :die)
      assert_receive {:round, round}, 2_000
      assert store_status(collector) == {:failing, :crashed}
      send(round, :go)
      eventually(fn -> store_status(collector) == :ok end)
    end
  end

  test "importing until the first round has ended", context do
    test = self()

    files = fn ->
      send(test, {:round, self()})
      receive(do: (:go -> []))
    end

    collector = collector(store(), [reader(context, :claude, files: files)])
    assert_receive {:round, first}
    assert Collector.status(collector).importing?
    send(first, :go)
    assert_receive {:round, second} when second != first, 2_000
    refute Collector.status(collector).importing?
  end

  describe "positions of files that are gone" do
    @old System.os_time(:microsecond) - 33 * 86_400 * 1_000_000
    @recent System.os_time(:microsecond) - 31 * 86_400 * 1_000_000

    test "are dropped once they are old, in one go and not every round", context do
      claude = reader(context, :claude)
      {_, _, root} = claude
      File.write!(Path.join(root, "a"), "")
      File.write!(Path.join(root, "unlisted"), "")

      positions = %{
        "claude/a" => %{"n" => 1, "last_at" => @old},
        "claude/unlisted" => %{"last_at" => @old},
        "claude/x/gone" => %{"last_at" => @old},
        "claude/a/gone" => %{"last_at" => @old},
        "claude/empty" => %{"last_at" => nil},
        "claude/recent" => %{"last_at" => @recent},
        "codex/gone" => %{"last_at" => @old},
        "agy/gone" => %{"last_at" => @old}
      }

      # Without a folder, or without any files, it may just not be mounted.
      codex = reader(context, :codex, files: telling())
      agy = {:agy, FakeReader, Path.join(context.tmp_dir, "missing")}
      collector(store(fn -> :ok end, positions), [claude, codex, agy])

      assert_receive {:forget, ["claude/a/gone", "claude/empty", "claude/x/gone"]}
      refute_receive {:forget, _}, 100
    end

    test "are tried again after the store failed", context do
      claude = reader(context, :claude, read: fn _, position -> {:ok, [], position} end)
      tries = :counters.new(1, [])

      reply = fn ->
        :counters.add(tries, 1, 1)
        if :counters.get(tries, 1) == 1, do: {:error, :enospc}, else: :ok
      end

      collector(store(reply, %{"claude/gone" => %{"last_at" => nil}}), [claude])
      assert_receive {:forget, ["claude/gone"]}
      assert_receive {:forget, ["claude/gone"]}, 2_000
    end
  end

  describe "logs" do
    test "say how many files fail, and name only the first file of AGY", context do
      failing = fn harness ->
        {_, _, root} = entry = reader(context, harness)
        files = for name <- ~w(secret-1 secret-2 good), do: Path.join(root, name)

        read = fn path, position ->
          if Path.basename(path) == "good",
            do: once([@call]).(path, position),
            else: {:error, :eacces}
        end

        put_behaviour(entry, %{files: fn -> files end, read: read})
      end

      log =
        capture_log(fn ->
          collector = collector(store(), Enum.map([:claude, :codex, :agy], failing))
          eventually(fn -> readers(collector).agy == {:failing, :eacces} end)
        end)

      assert log =~ "claude is failing: eacces, 2 files\n"
      assert log =~ "codex is failing: eacces, 2 files\n"
      assert log =~ "agy is failing: eacces, 2 files, the first is secret-1\n"
      assert count(log, "secret") == 1
      refute log =~ context.tmp_dir
    end

    test "show a file name of AGY that is no plain text safely", context do
      {_, _, root} = agy = reader(context, :agy)
      name = <<"a\n", 0xFF, ".db">>
      files = fn -> [Path.join(root, name)] end
      put_behaviour(agy, %{files: files, read: fn _, _ -> {:error, :eacces} end})

      log =
        capture_log(fn ->
          collector = collector(store(), [agy])
          eventually(fn -> readers(collector).agy == {:failing, :eacces} end)
        end)

      assert log =~ "agy is failing: eacces, 1 file, \"a\\n\\xFF.db\"\n"
    end

    test "of a crash show no state", context do
      collector = collector(store(), [reader(context, :claude)])
      ref = Process.monitor(collector)

      log =
        capture_log(fn ->
          catch_exit(GenServer.call(collector, {:nothing, "SECRET-MARKER"}))
          assert_receive {:DOWN, ^ref, _, _, _}
        end)

      assert log =~ "terminating"
      refute log =~ "SECRET-MARKER"
      refute log =~ context.tmp_dir
    end
  end

  describe "rounds" do
    test "never two at a time, and the next at once after a long one", context do
      test = self()

      files = fn ->
        send(test, {:round, self()})

        receive do
          :go -> []
        end
      end

      collector(store(), [reader(context, :claude, files: files)], 1_000)

      assert_receive {:round, first}, 2_000
      refute_receive {:round, _}, 1_200
      send(first, :go)
      # Sooner than an interval after the first one ended.
      assert_receive {:round, second}, 700
      assert second != first
    end

    test "start an interval after the one before started", context do
      collector(store(), [reader(context, :claude, files: telling())], 500)

      rounds(1)
      refute_receive {:round, _}, 250
      rounds(1)
    end

    test "go on after the round process died", context do
      died = :counters.new(1, [])
      test = self()

      files = fn ->
        :counters.add(died, 1, 1)
        if :counters.get(died, 1) == 1, do: Process.exit(self(), :kill)
        send(test, {:round, self()})
        []
      end

      log =
        capture_log(fn ->
          collector = collector(store(), [reader(context, :claude, files: files)])
          rounds(2)
          assert readers(collector) == %{claude: :ok}
        end)

      assert log =~ "Collector round died"
    end

    for reason <- [:normal, :shutdown, :kill] do
      test "no round outlives a collector stopped with #{reason}", context do
        test = self()

        files = fn ->
          send(test, {:round, self()})
          Process.sleep(:infinity)
        end

        opts = [
          store: store(),
          readers: [reader(context, :claude, files: files)],
          name: :"collector_#{unquote(reason)}"
        ]

        {:ok, collector} = Collector.start_link(opts)
        Process.unlink(collector)
        assert_receive {:round, round}
        ref = Process.monitor(round)

        if unquote(reason) == :kill,
          do: Process.exit(collector, :kill),
          else: GenServer.stop(collector, unquote(reason))

        assert_receive {:DOWN, ^ref, _, _, _}
      end
    end
  end

  test "imports, reads what is appended, and adds nothing after a restart", context do
    root = Path.join(context.tmp_dir, "projects")
    path = Path.join([root, "project", "session.jsonl"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, line("msg_1", 10) <> line("msg_2", 20))

    data = Path.join(context.tmp_dir, "data")
    # Tells the test about rounds, after the Claude reader is through.
    marker = reader(context, :codex, files: telling())
    readers = [{:claude, Claude, root}, marker]

    store = start_supervised!({Store, dir: data, name: :e2e_store}, id: :store)
    collector = start_supervised!(collector_spec(store, readers), id: :collector)

    eventually(fn -> totals(store) == {30, 70} end)
    File.write!(path, line("msg_3", 5), [:append])
    eventually(fn -> totals(store) == {35, 105} end)

    stop_supervised!(:collector)
    stop_supervised!(:store)
    refute Process.alive?(collector)
    flush_rounds()

    store = start_supervised!({Store, dir: data, name: :e2e_store}, id: :store)
    start_supervised!(collector_spec(store, readers), id: :collector)

    rounds(3)
    assert totals(store) == {35, 105}
  end

  describe "with the real store" do
    # Runs a store and a collector until a few rounds are done.
    defp serve(context, readers, fun) do
      data = Path.join(context.tmp_dir, "data")
      name = :"store#{System.unique_integer([:positive])}"
      store = start_supervised!({Store, dir: data, name: name}, id: :store)
      spec = {Collector, store: store, readers: readers, interval: 10, name: :"#{name}_c"}
      start_supervised!(spec, id: :collector)
      flush_rounds()
      rounds(3)
      result = fun.(store)
      stop_supervised!(:collector)
      stop_supervised!(:store)
      result
    end

    defp marker(context), do: reader(context, :agy, files: telling())

    defp session(context, folder, lines) do
      path = Path.join([context.tmp_dir, folder, "project", "session.jsonl"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, lines)
      path
    end

    test "a forked session counts once, in the same round, later and after a restart", context do
      root = Path.join(context.tmp_dir, "projects")
      readers = [{:claude, Claude, root}, marker(context)]
      old = [line("msg_1", 10), line("msg_2", 20)]
      other = ~s({"type":"mode"}\n)
      session(context, "projects", old)
      fork = &File.write!(Path.join([root, "project", &1]), [other, old, &2])

      fork.("same.jsonl", [])

      serve(context, readers, fn store ->
        assert totals(store) == {30, 70}
        fork.("later.jsonl", line("msg_3", 5))
        eventually(fn -> totals(store) == {35, 105} end)
        rounds(2)
        assert totals(store) == {35, 105}
      end)

      fork.("restarted.jsonl", line("msg_4", 1))
      assert serve(context, readers, &totals/1) == {36, 140}
    end

    test "a replaced file counts new calls at the time of the last one, and no call twice",
         context do
      root = Path.join(context.tmp_dir, "projects")
      readers = [{:claude, Claude, root}, marker(context)]
      at = DateTime.to_iso8601(DateTime.utc_now())

      line = fn id, input ->
        usage = %{"input_tokens" => input, "output_tokens" => 0}
        message = %{"id" => id, "model" => "m", "usage" => usage}
        Jason.encode!(%{"type" => "assistant", "timestamp" => at, "message" => message}) <> "\n"
      end

      input = fn store -> elem(Store.usage("24h", store), 1).totals["claude"].input end
      path = session(context, "projects", line.("msg_1", 1))

      serve(context, readers, fn store ->
        assert input.(store) == 1

        other = Path.join(context.tmp_dir, "other")
        File.write!(other, [line.("msg_1", 1), line.("msg_2", 10)])
        File.rename!(other, path)

        eventually(fn -> input.(store) == 11 end)
        rounds(2)
        assert input.(store) == 11
      end)
    end

    test "the first import takes the calls of a year, and later ones those of 30 days", context do
      root = Path.join(context.tmp_dir, "projects")
      readers = [{:claude, Claude, root}, marker(context)]
      day = 86_400

      aged = fn folder, id, days, input ->
        at = System.os_time(:second) - days * day
        usage = %{"input_tokens" => input, "output_tokens" => 0}

        line = %{
          "type" => "assistant",
          "timestamp" => at |> DateTime.from_unix!() |> DateTime.to_iso8601(),
          "message" => %{"id" => id, "model" => "m", "usage" => usage}
        }

        path = session(context, Path.join("projects", folder), Jason.encode!(line) <> "\n")
        File.touch!(path, at)
      end

      total = fn store ->
        {:ok, usage} = Store.usage("1y", store)
        usage.totals["claude"].input
      end

      aged.("a", "msg_1", 200, 1)
      aged.("b", "msg_2", 40, 10)
      aged.("c", "msg_3", 5, 100)
      aged.("d", "msg_4", 380, 1_000)

      serve(context, readers, fn store ->
        eventually(fn -> not Store.importing_history?(store) end)
        assert total.(store) == 111
      end)

      aged.("e", "msg_5", 40, 10_000)
      aged.("f", "msg_6", 5, 100_000)
      assert serve(context, readers, total) == 100_111
    end

    # The calls of such an old file have no ids, so only the positions help.
    test "another place of the same folder goes on where the last one was", context do
      count = fn total ->
        Jason.encode!(%{
          "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
          "type" => "event_msg",
          "payload" => %{
            "type" => "token_count",
            "info" => %{
              "total_token_usage" => %{"input_tokens" => total, "output_tokens" => 0}
            }
          }
        }) <> "\n"
      end

      path = session(context, "here", count.(10))
      root = &[{:codex, TokenFlow.Readers.Codex, Path.join(context.tmp_dir, &1)}, marker(context)]
      input = fn store -> elem(Store.usage("24h", store), 1).totals["codex"].input end

      serve(context, root.("here"), fn store ->
        assert input.(store) == 10
        assert Map.keys(Store.positions(store)) == ["codex/project/session.jsonl"]
      end)

      File.write!(path, count.(15), [:append])
      File.rename!(Path.join(context.tmp_dir, "here"), Path.join(context.tmp_dir, "there"))
      assert serve(context, root.("there"), input) == 15
    end

    test "names that are not UTF-8 are read, kept and pruned like others", context do
      root = Path.join(context.tmp_dir, "projects")
      readers = [{:claude, Claude, root}, marker(context)]
      session(context, "projects", line("msg_1", 1))
      folder = Path.join(root, <<"caf", 0xE9>>)
      File.mkdir_p!(folder)

      odd = [
        Path.join([root, "project", <<0xFF, ".jsonl">>]),
        Path.join([root, "project", <<0xFE, ".jsonl">>]),
        Path.join(folder, "session.jsonl")
      ]

      for {path, n} <- Enum.with_index(odd), do: File.write!(path, line("odd_#{n}", 10))

      serve(context, readers, fn store ->
        assert totals(store) == {31, 140}
        positions = Store.positions(store)
        assert map_size(positions) == 4
        assert is_map_key(positions, "claude/project/session.jsonl")
        assert Enum.all?(Map.keys(positions), &String.valid?/1)
        assert Collector.status(:"#{Process.info(store)[:registered_name]}_c").store == :ok
      end)

      for path <- odd,
          do:
            File.write!(path, line("more_#{path |> :erlang.md5() |> Base.encode16()}", 100), [
              :append
            ])

      assert serve(context, readers, &totals/1) == {331, 245}

      # Without a counted call, so that they need not get old first.
      empty = Path.join(folder, "empty.jsonl")
      File.write!(empty, "{}\n")
      serve(context, readers, fn store -> assert map_size(Store.positions(store)) == 5 end)
      File.rm!(empty)
      serve(context, readers, fn store -> assert map_size(Store.positions(store)) == 4 end)
    end

    test "a restored backup reads what is missing again, exactly once", context do
      root = Path.join(context.tmp_dir, "projects")
      readers = [{:claude, Claude, root}, marker(context)]
      path = session(context, "projects", [line("msg_1", 10)])
      data = Path.join(context.tmp_dir, "data")

      assert serve(context, readers, &totals/1) == {10, 35}
      File.cp_r!(data, data <> "-backup")

      File.write!(path, line("msg_2", 20), [:append])

      File.write!(Path.join(Path.dirname(path), "new.jsonl"), [
        line("msg_1", 10),
        line("msg_3", 5)
      ])

      assert serve(context, readers, &totals/1) == {35, 105}

      File.rm_rf!(data)
      File.rename!(data <> "-backup", data)
      for _ <- 1..2, do: assert(serve(context, readers, &totals/1) == {35, 105})
    end
  end

  defp count(log, text), do: length(String.split(log, text)) - 1

  defp put_behaviour({_, _, root} = entry, behaviour) do
    :persistent_term.put({FakeReader, root}, behaviour)
    entry
  end

  defp collector_spec(store, readers),
    do: {Collector, store: store, readers: readers, interval: 10, name: :e2e_collector}

  defp flush_rounds do
    receive do
      {:round, _} -> flush_rounds()
    after
      0 -> :ok
    end
  end

  defp totals(store) do
    {:ok, %{totals: %{"claude" => totals}}} = Store.usage("24h", store)
    {totals.input, totals.output}
  end

  defp line(id, input) do
    usage = %{"input_tokens" => input, "output_tokens" => 35}

    Jason.encode!(%{
      "type" => "assistant",
      "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
      "message" => %{"id" => id, "model" => "claude-test", "usage" => usage}
    }) <> "\n"
  end

  describe "a harness with many files" do
    defp session(root, name, id, days) do
      path = Path.join(root, name)
      File.mkdir_p!(Path.dirname(path))
      usage = %{"input_tokens" => 1, "output_tokens" => 1}
      message = %{"id" => id, "model" => "m", "usage" => usage}
      time = DateTime.to_iso8601(DateTime.utc_now())
      line = Jason.encode!(%{"type" => "assistant", "timestamp" => time, "message" => message})
      File.write!(path, line <> "\n", [:append])
      File.touch!(path, System.os_time(:second) - days * 86_400)
      path
    end

    defp ids(timeout \\ 2_000) do
      receive do
        {:commit, [_ | _] = calls, _} -> calls |> Enum.map(& &1.id) |> Enum.sort()
        {:commit, [], _} -> ids(timeout)
      after
        timeout -> []
      end
    end

    defp many(context, opts) do
      root = Path.join(context.tmp_dir, "projects")
      session(root, "p/hot.jsonl", "hot", 0)
      session(root, "p/cold.jsonl", "cold", 7)
      session(root, "p/old.jsonl", "old", 32)
      opts = [store: store(), readers: [{:claude, Claude, root}], interval: 20, name: nil] ++ opts
      start_supervised!({Collector, opts})
      # The old one is not even opened.
      assert ids() == ["cold", "hot"]
      root
    end

    test "is read at once where it is in use, and elsewhere by the next full look", context do
      root = many(context, full_look: 700)
      session(root, "p/cold.jsonl", "cold-2", 0)
      session(root, "p/hot.jsonl", "hot-2", 0)
      assert ids() == ["hot-2"]
      session(root, "q/new.jsonl", "new", 0)
      assert ids() == ["new"]
      assert ids() == ["cold-2"]
    end

    test "is looked through as long as something fails", context do
      root = many(context, full_look: 60_000)
      cold = Path.join(root, "p/cold.jsonl")
      bad = Path.join(root, "p/bad.jsonl")
      File.write!(bad, ~s({"type":"assistant"}\n))
      Process.sleep(100)
      File.touch!(bad, System.os_time(:second) - 7 * 86_400)
      session(root, "p/cold.jsonl", "cold-2", 7)
      assert ids() == ["cold-2"]
      assert File.exists?(cold)
    end
  end
end
