defmodule TokenFlow.StoreTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias TokenFlow.Call
  alias TokenFlow.Readers.Claude
  alias TokenFlow.Store

  @moduletag :tmp_dir
  @moduletag :capture_log

  # A Monday, 12:34:56 UTC.
  @now DateTime.to_unix(~U[2026-12-28 12:34:56Z])
  @day 86_400
  @none %{input: 0, cache_write: 0, cache_read: 0, output: 0}

  setup %{tmp_dir: tmp_dir} do
    clock = start_supervised!({Agent, fn -> @now * 1_000_000 end})
    %{dir: Path.join(tmp_dir, "data"), clock: clock}
  end

  defp start(context, opts \\ []) do
    clock = context[:ticking] || fn -> Agent.get(context.clock, & &1) end
    opts = [dir: context.dir, clock: clock] ++ opts
    start_supervised({Store, opts}, id: make_ref(), restart: :temporary)
  end

  defp start!(context, opts \\ []) do
    {:ok, store} = start(context, opts)
    store
  end

  defp set_clock(context, seconds),
    do: Agent.update(context.clock, fn _ -> seconds * 1_000_000 end)

  # Kills the store at a step, as a crash does.
  defp dies_at(step),
    do: [hook: fn at -> if at == step, do: Process.exit(self(), :kill), else: :ok end]

  # Makes steps of TempoDB on disk fail while they are in the returned agent.
  defp faults do
    agent = start_supervised!({Agent, fn -> [] end}, id: make_ref())

    hook = fn step, _path ->
      if step in Agent.get(agent, & &1), do: {:error, :eio}, else: :ok
    end

    {agent, [db_options: [fault_hook: hook]]}
  end

  # Each has an id of its own, unless the test gives one, or `nil`.
  defp call(second, fields \\ []) do
    id = "msg_#{System.unique_integer([:positive])}"

    struct!(
      %Call{harness: :claude, model: "model-a", at: second * 1_000_000, id: id, input: 1},
      fields
    )
  end

  defp usage(store, range) do
    {:ok, usage} = Store.usage(range, store)
    usage
  end

  defp total(store, range \\ "30d"), do: usage(store, range).totals["claude"].input

  # The points as TempoDB has them.
  defp points(store) do
    {:ok, points} = TempoDB.query(:sys.get_state(store).db, "usage", tags: [harness: "claude"])
    Enum.map(points, &{DateTime.to_unix(&1.timestamp), &1.tags["model"], &1.fields})
  end

  defp maintain(store), do: :ok = TempoDB.maintain(:sys.get_state(store).db)

  describe "commit" do
    test "sums calls by harness, model and window", context do
      store = start!(context)
      window = @now - 16

      calls = [
        call(window, input: 1, cache_write: 2, cache_read: 3, output: 4),
        call(window + 9, input: 10, cache_write: 20, cache_read: 30, output: 40),
        call(window + 10, input: 100),
        call(window, input: 1000, model: "model-b"),
        call(window, input: 5, harness: :codex)
      ]

      assert Store.commit(calls, %{}, store) == :ok

      assert Enum.sort(points(store)) == [
               {window, "model-a",
                %{"input" => 11, "cache_write" => 22, "cache_read" => 33, "output" => 44}},
               {window, "model-b",
                %{"input" => 1000, "cache_write" => 0, "cache_read" => 0, "output" => 0}},
               {window + 10, "model-a",
                %{"input" => 100, "cache_write" => 0, "cache_read" => 0, "output" => 0}}
             ]

      assert %{
               "claude" => %{input: 1111, cache_write: 22, cache_read: 33, output: 44},
               "codex" => %{input: 5},
               "agy" => @none,
               "pi" => @none
             } = usage(store, "5m").totals
    end

    test "adds later calls of the same window", context do
      store = start!(context)
      assert Store.commit([call(@now)], %{}, store) == :ok
      assert Store.commit([call(@now)], %{}, store) == :ok
      assert total(store) == 2
    end

    test "drops calls older than 30 days", context do
      store = start!(context)
      edge = @now - 30 * @day

      calls = [
        call(edge - 1, input: 1),
        call(edge, input: 10),
        call(edge + 300, input: 100),
        call(@now, input: 1000)
      ]

      assert Store.commit(calls, %{"a" => %{"offset" => 1}}, store) == :ok
      assert store |> points() |> Enum.map(&elem(&1, 2)["input"]) == [100, 1000]
      assert Store.positions(store) == %{"a" => %{"offset" => 1}}
    end

    test "is not refused when calls expire while it runs", context do
      clock = context.clock

      # Every look at the clock takes 5 seconds.
      ticking = fn -> Agent.get_and_update(clock, &{&1, &1 + 5_000_000}) end
      store = start!(Map.put(context, :ticking, ticking))
      calls = for n <- 0..30, do: call(@now - 30 * @day + n * 10)

      assert Store.commit(calls, %{}, store) == :ok
      assert total(store, "1y") > 0
    end

    test "puts a future call into the current window", context do
      store = start!(context)
      assert Store.commit([call(@now + 3600)], %{}, store) == :ok
      assert [{start, _, _}] = points(store)
      assert start == @now - 6
      assert total(store, "5m") == 1
    end

    test "a model name that cannot be stored is unknown", context do
      store = start!(context)

      calls = [
        call(@now, model: <<255>>),
        call(@now, model: String.duplicate("a", 300)),
        call(@now, model: nil)
      ]

      assert Store.commit(calls, %{}, store) == :ok
      assert [{_, "unknown", %{"input" => 3}}] = points(store)
    end

    test "drops only the calls whose counts cannot be stored", context do
      store = start!(context)
      most = 2 ** 63 - 1

      calls = [
        call(@now, input: most + 1),
        call(@now, input: 1),
        call(@now, output: 2 ** 70),
        # Fits on its own, but not together with the first.
        call(@now, input: most),
        call(@now, input: 10)
      ]

      log =
        capture_log(fn ->
          assert Store.commit(calls, %{"a" => %{"offset" => 1}}, store) == :ok
        end)

      assert log =~ "Dropped 3 calls"
      refute log =~ "model-a"
      assert total(store) == 11
      assert Store.positions(store) == %{"a" => %{"offset" => 1}}
    end

    test "large sums do not stop TempoDB", context do
      store = start!(context)
      most = 2 ** 63 - 1
      for n <- 0..1, do: :ok = Store.commit([call(@now - n * 10, input: most)], %{}, store)
      maintain(store)
      assert total(store) == 2 * most
    end

    test "takes more points than fit into one write", context do
      store = start!(context)
      calls = for n <- 1..12_000, do: call(@now - n * 10)
      assert Store.commit(calls, %{}, store) == :ok
      assert total(store) == 12_000
    end
  end

  describe "positions" do
    test "are merged by path and outlive a restart", context do
      store = start!(context)
      assert Store.positions(store) == %{}
      assert Store.commit([], %{"a" => %{"offset" => 1}, "b" => %{"offset" => 2}}, store) == :ok
      assert Store.commit([call(@now)], %{"b" => %{"offset" => 3}}, store) == :ok

      expected = %{"a" => %{"offset" => 1}, "b" => %{"offset" => 3}}
      assert Store.positions(store) == expected

      GenServer.stop(store)
      store = start!(context)
      assert Store.positions(store) == expected
      assert total(store) == 1
    end

    test "without news nothing is written", context do
      store = start!(context)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      File.rm!(Path.join(context.dir, "journal.json"))

      assert Store.commit([], %{}, store) == :ok
      assert Store.commit([], %{"a" => %{"offset" => 1}}, store) == :ok
      refute File.exists?(Path.join(context.dir, "journal.json"))
    end

    test "alone do not write to TempoDB", context do
      store = start!(context)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)

      assert TempoDB.query(:sys.get_state(store).db, "commits") ==
               {:error, :unknown_measurement}
    end

    test "stay when the journal cannot be written", context do
      store = start!(context)
      blocked = Path.join(context.dir, "journal.json.tmp")
      File.mkdir!(blocked)

      assert Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store) == {:error, :eisdir}
      assert Store.positions(store) == %{}
      assert total(store) == 0

      File.rmdir!(blocked)
      assert Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 1
    end
  end

  describe "a stop" do
    for step <- [:journaled, :written] do
      test "after the step #{step} neither loses nor doubles calls", context do
        store = start!(context)
        assert Store.commit([call(@now, input: 1)], %{"a" => %{"offset" => 1}}, store) == :ok
        GenServer.stop(store)

        store = start!(context, dies_at(unquote(step)))

        assert {:killed, _} =
                 catch_exit(
                   Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 2}}, store)
                 )

        # Twice, because the first start may write.
        for _ <- 1..2 do
          store = start!(context)
          assert total(store) == 11
          assert Store.positions(store) == %{"a" => %{"offset" => 2}}
          GenServer.stop(store)
        end

        store = start!(context)
        assert Store.commit([call(@now, input: 100)], %{}, store) == :ok
        assert total(store) == 111
      end
    end

    test "between two writes of one commit neither loses nor doubles calls", context do
      store = start!(context, dies_at(:written))
      calls = for n <- 1..12_000, do: call(@now - n * 10)
      catch_exit(Store.commit(calls, %{}, store))

      store = start!(context)
      assert total(store) == 12_000
    end

    test "is settled also when the clock went back", context do
      store = start!(context)
      :ok = Store.commit([call(@now, input: 1)], %{}, store)
      GenServer.stop(store)

      set_clock(context, @now - 3600)
      store = start!(context, dies_at(:written))
      catch_exit(Store.commit([call(@now - 3600, input: 10)], %{}, store))

      store = start!(context)
      set_clock(context, @now)
      assert total(store) == 11
    end

    test "for longer than 30 days leaves out what has expired", context do
      store = start!(context, dies_at(:journaled))
      calls = [call(@now - 20 * @day, input: 1), call(@now, input: 10)]
      catch_exit(Store.commit(calls, %{"a" => %{"offset" => 1}}, store))

      set_clock(context, @now + 15 * @day)
      store = start!(context)
      assert total(store, "1y") == 10

      GenServer.stop(store)
      set_clock(context, @now + 50 * @day)
      store = start!(context)
      assert total(store, "1y") == 10
      assert Store.commit([call(@now + 50 * @day, input: 100)], %{}, store) == :ok
      assert total(store, "1y") == 110
    end

    test "for longer than 30 days drops a batch that has expired as a whole", context do
      store = start!(context, dies_at(:journaled))
      catch_exit(Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store))

      set_clock(context, @now + 40 * @day)
      store = start!(context)
      assert total(store, "1y") == 0
      assert Store.commit([call(@now + 40 * @day)], %{}, store) == :ok
      assert total(store, "1y") == 1
    end
  end

  describe "a write to TempoDB with an unknown outcome" do
    # The points reach the log, but not its sync, and the log cannot be cut back.
    @landed [:wal_sync, :truncate]
    @lost [:append]

    for {name, steps} <- [landed: @landed, lost: @lost] do
      test "that #{name} is settled by the next commit", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)

        assert {:error, {:unknown_outcome, _}} =
                 Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store)

        assert Store.positions(store) == %{"a" => %{"offset" => 1}}

        Agent.update(faults, fn _ -> [] end)
        assert Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store) == :ok
        assert total(store) == 111
        assert Store.positions(store) == %{"a" => %{"offset" => 2}}
      end

      test "that #{name} is settled by the next start", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)
        {:error, {:unknown_outcome, _}} = Store.commit([call(@now, input: 10)], %{}, store)
        GenServer.stop(store)

        store = start!(context)
        assert total(store) == 11
      end
    end

    test "is settled by a commit without news", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      Agent.update(faults, fn _ -> @lost end)
      {:error, {:unknown_outcome, _}} = Store.commit([call(@now)], %{}, store)

      Agent.update(faults, fn _ -> [] end)
      assert Store.commit([], %{}, store) == :ok
      assert total(store) == 1
    end

    test "is settled once TempoDB opens again", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      Agent.update(faults, fn _ -> @lost end)
      {:error, {:unknown_outcome, _}} = Store.commit([call(@now)], %{}, store)

      # A file in its place keeps TempoDB from opening.
      db = Path.join(context.dir, "db")
      File.rename!(db, db <> "-away")
      File.write!(db, "")
      Agent.update(faults, fn _ -> [] end)

      for _ <- 1..2 do
        assert {:error, _} = Store.commit([call(@now, input: 10)], %{}, store)
        assert Store.usage("1h", store) == {:error, :closed}
      end

      File.rm!(db)
      File.rename!(db <> "-away", db)
      assert Store.commit([call(@now, input: 100)], %{}, store) == :ok
      assert total(store) == 101
    end

    test "keeps later calls out until it is settled", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      :ok = Store.commit([call(@now, input: 1)], %{}, store)
      Agent.update(faults, fn _ -> @lost end)

      {:error, {:unknown_outcome, _}} =
        Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store)

      # Settling fails too, so this one is not accepted.
      assert {:error, _} =
               Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store)

      assert Store.positions(store) == %{"a" => %{"offset" => 1}}

      Agent.update(faults, fn _ -> [] end)
      assert Store.commit([call(@now, input: 100)], %{"a" => %{"offset" => 2}}, store) == :ok
      assert total(store) == 111
    end
  end

  describe "a clock that was ahead" do
    # Runs with maintenance, so that TempoDB lets points expire for good.
    defp jump(context, store, ahead) do
      set_clock(context, @now + ahead)
      maintain(store)
      set_clock(context, @now)
    end

    defp restart(context, store) do
      GenServer.stop(store)
      start!(context)
    end

    for restart? <- [false, true] do
      test "by 10 minutes drops only what TempoDB refuses, restart: #{restart?}", context do
        store = start!(context)
        :ok = Store.commit([call(@now, input: 1)], %{}, store)
        jump(context, store, 600)
        store = if unquote(restart?), do: restart(context, store), else: store

        calls = [
          call(@now - 30 * @day + 300, input: 10),
          call(@now - 30 * @day + 900, input: 100),
          call(@now, input: 1000)
        ]

        log =
          capture_log(fn ->
            assert Store.commit(calls, %{"a" => %{"offset" => 1}}, store) == :ok
          end)

        assert log =~ "Dropped 1 "
        refute log =~ "model-a"
        assert total(store, "1y") == 1101

        store = restart(context, store)
        assert total(store, "1y") == 1101
        assert Store.commit([call(@now, input: 10_000)], %{}, store) == :ok
        assert total(store, "1y") == 11_101
      end

      # 40 days: only counts are refused. 400: the batch numbers too.
      for days <- [40, 400, 4000] do
        test "by #{days} days does not block, restart: #{restart?}", context do
          store = start!(context)
          :ok = Store.commit([call(@now, input: 1)], %{}, store)
          jump(context, store, unquote(days) * @day)
          store = if unquote(restart?), do: restart(context, store), else: store

          for n <- 1..3 do
            assert Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
          end

          store = restart(context, store)
          assert Store.positions(store) == %{"a" => %{"offset" => 3}}

          # Once the clock is where it had been, calls count again.
          later = @now + unquote(days) * @day
          set_clock(context, later)
          assert Store.commit([call(later, input: 10)], %{}, store) == :ok
          store = restart(context, store)
          assert total(store) == 10
        end
      end
    end

    # The days ahead at each start before the clock is corrected.
    for starts <- [[0, 40], [0, 400], [400]] do
      test "at starts before the first call does not block, days: #{inspect(starts)}", context do
        for days <- unquote(starts) do
          set_clock(context, @now + days * @day)
          GenServer.stop(start!(context))
        end

        set_clock(context, @now)
        store = start!(context)
        assert Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store) == :ok
        store = restart(context, store)
        assert Store.positions(store) == %{"a" => %{"offset" => 1}}

        # Calls count again once TempoDB takes their time.
        later = @now + Enum.max(unquote(starts)) * @day
        set_clock(context, later)
        assert Store.commit([call(later, input: 10)], %{}, store) == :ok
        assert total(store) == 10
        assert total(store, "1y") == 10
      end
    end

    # The start with the wrong clock settles the batch, and maintenance expires
    # what it must. A year has what TempoDB had summed up before.
    for {step, ahead, expected} <- [
          {:journaled, 600, 11},
          {:written, 600, 11},
          {:journaled, 40 * @day, 0},
          {:written, 40 * @day, 10},
          {:written, 400 * @day, 0}
        ] do
      test "by #{ahead} seconds at the start after #{step} does not double a batch", context do
        store = start!(context, dies_at(unquote(step)))
        catch_exit(Store.commit([call(@now, input: 10)], %{"a" => %{"offset" => 1}}, store))

        set_clock(context, @now + unquote(ahead))
        store = start!(context)
        maintain(store)
        set_clock(context, @now)

        store = restart(context, store)
        store = restart(context, store)
        assert Store.commit([call(@now)], %{"a" => %{"offset" => 2}}, store) == :ok
        assert total(store, "1y") == unquote(expected)
      end
    end

    # The number of the batch is gone then, but not what it had counted.
    test "only when the numbers were read does not double a batch", context do
      store = start!(context, dies_at(:written))
      catch_exit(Store.commit([call(@now, input: 10)], %{}, store))

      # As TempoDB is left when just the numbers are looked at in that time.
      db =
        start_supervised!(
          {TempoDB,
           path: Path.join(context.dir, "db"),
           lock_timeout: 10_000,
           clock: fn -> (@now + 380 * @day) * 1_000_000 end,
           retention: :infinity,
           measurement_retention: %{"commits" => {:days, 365}},
           rollups: [{"usage", {:hours, 1}, retention: {:days, 800}}]}
        )

      :ok = TempoDB.maintain(db)
      stop_supervised!({TempoDB, Path.join(context.dir, "db")})

      set_clock(context, @now + 20 * @day)
      store = start!(context)
      assert total(store) == 10
      assert Store.commit([call(@now + 20 * @day, input: 1)], %{}, store) == :ok
      assert total(store) == 11
    end

    test "when a batch was numbered does not make later numbers look lost", context do
      set_clock(context, @now + 100 * @day)
      store = start!(context)
      :ok = Store.commit([call(@now + 100 * @day)], %{}, store)
      GenServer.stop(store)

      set_clock(context, @now)
      store = start!(context)
      :ok = Store.commit([call(@now)], %{}, store)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      set_clock(context, @now + 370 * @day)
      store = start!(context)
      assert Store.commit([call(@now + 370 * @day)], %{}, store) == :ok
    end
  end

  describe "start" do
    for days <- [20, 31, 364, 366, 400, 800], open <- [:nothing, :written, :journaled] do
      test "works after #{days} idle days, with #{open} left open", context do
        store = start!(context)
        for n <- 1..3, do: :ok = Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store)

        if unquote(open) == :nothing do
          :ok = Store.commit([], %{"a" => %{"offset" => 4}}, store)
          GenServer.stop(store)
        else
          GenServer.stop(store)
          store = start!(context, dies_at(unquote(open)))
          catch_exit(Store.commit([call(@now)], %{"a" => %{"offset" => 4}}, store))
        end

        later = @now + unquote(days) * @day
        set_clock(context, later)

        for n <- 1..3 do
          store = start!(context)
          assert Store.positions(store)["a"] == %{"offset" => if(n == 1, do: 4, else: n + 3)}
          maintain(store)

          assert Store.commit([call(later, input: 100)], %{"a" => %{"offset" => n + 4}}, store) ==
                   :ok

          assert usage(store, "5m").totals["claude"].input == n * 100
          GenServer.stop(store)
        end
      end
    end

    test "works after a first start that ended at any step", context do
      steps = :counters.new(1, [])

      hook = fn last ->
        fn _, _ ->
          :counters.add(steps, 1, 1)
          if :counters.get(steps, 1) == last, do: Process.exit(self(), :kill), else: :ok
        end
      end

      start!(%{context | dir: Path.join(context.dir, "all")}, db_options: [fault_hook: hook.(-1)])
      count = :counters.get(steps, 1)
      assert count > 10

      for last <- 1..count//3 do
        context = %{context | dir: Path.join(context.dir, "#{last}")}
        :counters.put(steps, 1, 0)
        start(context, db_options: [fault_hook: hook.(last)])
        stop_all()

        store = start!(context)
        assert Store.commit([call(@now - 30 * @day + 300)], %{}, store) == :ok
        assert total(store, "1y") == 1
        stop_all()
      end
    end

    defp stop_all do
      # Children of the test, apart from the clock.
      for {id, _, _, _} <- Supervisor.which_children(ExUnit.fetch_test_supervisor() |> elem(1)),
          is_reference(id),
          do: stop_supervised(id)
    end

    test "stops when the database is gone", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      db = Path.join(context.dir, "db")
      File.rename!(db, db <> "-away")
      assert {:error, {:missing_database, _}} = start(context)
      refute File.exists?(db)

      File.mkdir!(db)
      assert {:error, {:missing_database, _}} = start(context)

      # Another database without any counts.
      {:ok, other} = TempoDB.open(db)
      :ok = TempoDB.close(other)
      assert {:error, {:missing_database, _}} = start(context)

      File.rm_rf!(db)
      File.rename!(db <> "-away", db)
      assert total(start!(context)) == 1
    end

    test "stops when the database is older than the journal explains", context do
      db = Path.join(context.dir, "db")
      store = start!(context)
      GenServer.stop(store)
      File.cp_r!(db, db <> "-0")

      for n <- 1..3 do
        store = start!(context)
        :ok = Store.commit([call(@now)], %{"a" => %{"offset" => n}}, store)
        GenServer.stop(store)
        File.cp_r!(db, db <> "-#{n}")
      end

      for {n, result} <- [{0, :error}, {1, :error}, {2, :ok}, {3, :ok}] do
        File.rm_rf!(db)
        File.cp_r!(db <> "-#{n}", db)

        case result do
          :error ->
            assert {:error, {:outdated_database, _}} = start(context)

          :ok ->
            store = start!(context)
            assert total(store) == 3
            GenServer.stop(store)
        end
      end
    end

    test "begins anew without a database if nothing was ever counted", context do
      store = start!(context)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)
      File.rm_rf!(Path.join(context.dir, "db"))

      store = start!(context)
      assert Store.positions(store) == %{"a" => %{"offset" => 1}}
      assert Store.commit([call(@now)], %{}, store) == :ok
      GenServer.stop(store)
      set_clock(context, @now + 40 * @day)
      assert total(start!(context), "1y") == 1
    end

    test "stops at a damaged journal and leaves it as it is", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      GenServer.stop(store)

      path = Path.join(context.dir, "journal.json")
      File.write!(path, "{")
      assert {:error, {:damaged_journal, _}} = start(context)
      assert File.read!(path) == "{"
    end

    # Its positions would be older than the counts, so calls would be counted twice.
    test "stops when the journal is missing or older than TempoDB", context do
      path = Path.join(context.dir, "journal.json")
      store = start!(context)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      old = File.read!(path)
      :ok = Store.commit([call(@now)], %{"a" => %{"offset" => 2}}, store)
      GenServer.stop(store)

      File.write!(path, old)
      assert {:error, {:outdated_journal, _}} = start(context)
      File.rm!(path)
      assert {:error, {:outdated_journal, _}} = start(context)
    end

    test "that was stopped before the first journal is repeated", context do
      {faults, opts} = faults()
      blocked = Path.join(context.dir, "journal.json.tmp")
      File.mkdir_p!(blocked)
      assert {:error, {:eisdir, _}} = start(context, opts)
      File.rmdir!(blocked)

      Agent.update(faults, fn _ -> [:rename] end)
      assert {:error, _} = start(context, opts)

      store = start!(context)
      assert Store.commit([call(@now - 30 * @day + 300)], %{}, store) == :ok
      set_clock(context, @now + 40 * @day)
      maintain(store)
      assert total(store, "1y") == 1
    end

    test "registers a name", context do
      start!(context, name: :store_test_name)
      assert Store.positions(:store_test_name) == %{}
    end
  end

  describe "usage" do
    @ranges [
      {"5m", 30, 10},
      {"30m", 30, 60},
      {"1h", 30, 120},
      {"6h", 36, 600},
      {"24h", 24, 3600},
      {"7d", 28, 6 * 3600},
      {"30d", 30, @day},
      {"1y", 52, 7 * @day}
    ]

    for {range, count, length} <- @ranges do
      test "#{range} has #{count} bars of #{length} seconds", context do
        {range, count, length} = {unquote(range), unquote(count), unquote(length)}
        store = start!(context)
        newest = div(@now, length) * length
        from = newest - (count - 1) * length
        # The detail does not reach further back than 30 days.
        second = max(from, @now - 30 * @day + 600)

        calls = [
          call(from - 1, input: 1),
          call(second, input: 10, cache_write: 1, cache_read: 2, output: 3),
          call(newest, input: 100),
          call(@now, input: 1000, harness: :agy)
        ]

        :ok = Store.commit(calls, %{}, store)

        # The same from the points and from the hourly totals.
        for summed? <- [false, true] do
          if summed?, do: maintain(store)
          usage = usage(store, range)

          assert %{range: ^range, from: ^from, bar: ^length} = usage

          assert usage.models == %{
                   "claude" => [
                     %{model: "model-a", input: 110, cache_write: 1, cache_read: 2, output: 3}
                   ],
                   "codex" => [],
                   "agy" => [Map.put(%{@none | input: 1000}, :model, "model-a")],
                   "pi" => []
                 }

          assert usage.to == newest + length
          assert Enum.map(usage.bars, & &1.start) == Enum.to_list(from..newest//length)
          assert length(usage.bars) == count

          expected = %{input: 110, cache_write: 1, cache_read: 2, output: 3}

          assert usage.totals == %{
                   "claude" => expected,
                   "codex" => @none,
                   "agy" => %{@none | input: 1000},
                   "pi" => @none
                 }

          at = Enum.find(usage.bars, &(second in &1.start..(&1.start + length - 1)))
          assert %{input: 10, cache_write: 1, cache_read: 2, output: 3} = at.harnesses["claude"]

          # The models of a bar add up to its harnesses.
          assert at.models["codex"] == []

          assert Enum.find(at.models["claude"], &(&1.cache_read == 2)) ==
                   Map.put(at.harnesses["claude"], :model, "model-a")

          for bar <- usage.bars, {harness, counts} <- bar.harnesses, {field, sum} <- counts do
            assert sum == bar.models[harness] |> Enum.map(& &1[field]) |> Enum.sum()
          end

          assert %{"claude" => %{input: 100}, "agy" => %{input: 1000}} =
                   List.last(usage.bars).harnesses

          for %{harnesses: harnesses} <- usage.bars,
              do:
                assert(harnesses |> Map.keys() |> Enum.sort() == ["agy", "claude", "codex", "pi"])
        end
      end
    end

    test "has the models of each harness, the most used first", context do
      store = start!(context)

      calls = [
        # Cache reads do not count for the order.
        call(@now, model: "model-a", input: 1, cache_read: 9_999),
        call(@now - 700, model: "model-b", input: 1, cache_write: 5, output: 4),
        call(@now, model: "model-b", input: 1),
        call(@now, model: "model-d", input: 5),
        call(@now, model: "model-c", input: 5),
        call(@now, model: nil, input: 2),
        # Without any tokens it is left out.
        call(@now, model: "model-e", input: 0),
        call(@now, model: "model-a", harness: :codex, output: 7)
      ]

      :ok = Store.commit(calls, %{}, store)

      for {range, _, _} <- @ranges, range not in ["5m"] do
        %{models: models, totals: totals} = usage(store, range)

        assert Enum.map(models["claude"], & &1.model) ==
                 ["model-b", "model-c", "model-d", "unknown", "model-a"]

        assert hd(models["claude"]) ==
                 %{model: "model-b", input: 2, cache_write: 5, cache_read: 0, output: 4}

        assert models["codex"] ==
                 [%{model: "model-a", input: 1, cache_write: 0, cache_read: 0, output: 7}]

        assert models["agy"] == []

        for {harness, total} <- totals, {field, sum} <- total do
          assert sum == models[harness] |> Enum.map(& &1[field]) |> Enum.sum()
        end
      end

      # Each bar has its own, in its own order.
      bars = Enum.reject(usage(store, "30m").bars, &(&1.models["claude"] == []))

      assert [["model-b"], ["model-c", "model-d", "unknown", "model-a", "model-b"]] =
               for(bar <- bars, do: Enum.map(bar.models["claude"], & &1.model))

      # Only those of the range.
      assert Enum.find(usage(store, "5m").models["claude"], &(&1.model == "model-b")) ==
               Map.put(%{@none | input: 1}, :model, "model-b")
    end

    test "is all zero without any calls", context do
      store = start!(context)

      for {range, count, _} <- @ranges do
        usage = usage(store, range)
        assert usage.models == %{"claude" => [], "codex" => [], "agy" => [], "pi" => []}

        assert usage.totals == %{
                 "claude" => @none,
                 "codex" => @none,
                 "agy" => @none,
                 "pi" => @none
               }

        assert length(usage.bars) == count
      end
    end

    test "refuses an unknown range", context do
      store = start!(context)
      assert Store.usage("2h", store) == {:error, :unknown_range}
      assert Store.usage(nil, store) == {:error, :unknown_range}
    end

    test "of a year still answers after the detail has expired", context do
      store = start!(context)

      calls = [
        # In an hour whose start had expired already when it was written.
        call(@now - 30 * @day + 300, input: 1),
        call(@now, input: 10, cache_write: 20, cache_read: 30, output: 40)
      ]

      :ok = Store.commit(calls, %{}, store)
      # The service is off before TempoDB has moved the points to files.
      GenServer.stop(store)

      set_clock(context, @now + 200 * @day)
      store = start!(context)
      :ok = Store.commit([call(@now + 200 * @day, input: 100)], %{}, store)
      maintain(store)
      maintain(store)

      assert [{_, _, %{"input" => 100}}] = points(store)

      expected = %{input: 111, cache_write: 20, cache_read: 30, output: 40}
      assert usage(store, "1y").totals["claude"] == expected
      assert usage(store, "1y").models["claude"] == [Map.put(expected, :model, "model-a")]
      assert usage(store, "30d").totals["claude"] == %{@none | input: 100}

      # A year later the hourly totals are gone too.
      set_clock(context, @now + 570 * @day)
      assert usage(store, "1y").totals["claude"] == @none
    end
  end

  describe "rates" do
    test "are of the calls that came in the last 30 seconds, at once", context do
      store = start!(context)

      calls = [
        call(@now, input: 30, cache_write: 15, cache_read: 999, output: 3),
        # Harnesses write a call down up to minutes after the time that they give it.
        call(@now - 299, input: 15, output: 3),
        # As in an import.
        call(@now - 300, input: 6000, output: 6000),
        # The clock of the harness may be ahead.
        call(@now + 100, harness: :codex, input: 3)
      ]

      :ok = Store.commit(calls, %{}, store)

      assert Store.rates(store) ==
               {:ok,
                %{
                  "claude" => %{input: 2.0, output: 0.2},
                  "codex" => %{input: 0.1, output: 0.0},
                  "agy" => %{input: 0.0, output: 0.0},
                  "pi" => %{input: 0.0, output: 0.0}
                }}

      set_clock(context, @now + 29)
      assert {:ok, %{"claude" => %{input: 2.0, output: 0.2}}} = Store.rates(store)

      set_clock(context, @now + 30)
      none = %{input: 0.0, output: 0.0}
      assert Store.rates(store) == {:ok, Map.new(~w(claude codex agy pi), &{&1, none})}
    end

    test "count a call once, and none that isn't accepted or too large", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      call = call(@now, output: 30)
      :ok = Store.commit([call, call], %{}, store)
      :ok = Store.commit([call, call(@now, input: 2 ** 63)], %{}, store)
      assert {:ok, %{"claude" => %{output: 1.0}}} = Store.rates(store)

      # Accepted, although it is not in TempoDB yet, and the one after it is not.
      Agent.update(faults, fn _ -> @lost end)
      {:error, _} = Store.commit([call(@now, output: 30)], %{}, store)
      {:error, _} = Store.commit([call(@now, output: 30)], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)

      Agent.update(faults, fn _ -> [] end)
      :ok = Store.commit([], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)
    end

    test "leave out what is ahead of a clock that went back", context do
      store = start!(context)
      :ok = Store.commit([call(@now, output: 30)], %{}, store)
      set_clock(context, @now - 100)
      assert {:ok, %{"claude" => %{output: +0.0}}} = Store.rates(store)
      :ok = Store.commit([call(@now - 100, output: 60)], %{}, store)
      assert {:ok, %{"claude" => %{output: 2.0}}} = Store.rates(store)
    end

    test "of a steady flow are the same at every second", context do
      store = start!(context)

      for second <- 1..45 do
        set_clock(context, @now + second)
        # Written down a while after its time.
        :ok = Store.commit([call(@now + second - 35, output: 50)], %{}, store)
        {:ok, %{"claude" => %{output: output}}} = Store.rates(store)
        assert output == min(second, 30) * 50 / 30
      end
    end

    test "are zero without any calls", context do
      store = start!(context)
      assert {:ok, %{"claude" => %{input: +0.0, output: +0.0}}} = Store.rates(store)
    end
  end

  # The times in the measurement of ids.
  defp seen(store) do
    case TempoDB.query(:sys.get_state(store).db, "seen") do
      {:ok, points} -> Enum.map(points, &DateTime.to_unix(&1.timestamp))
      {:error, :unknown_measurement} -> []
    end
  end

  describe "a call with an id" do
    test "counts once in a commit, in later ones and after a restart", context do
      store = start!(context)
      call = call(@now - 100, id: "msg_a")

      assert Store.commit([call, call(@now), call], %{"a" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 2
      # As in a forked file, that also has something new.
      calls = [call, call(@now, input: 10)]
      assert Store.commit(calls, %{"b" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 12

      GenServer.stop(store)
      store = start!(context)
      assert Store.commit([call, call], %{"c" => %{"offset" => 1}}, store) == :ok
      assert total(store) == 12
      assert Store.positions(store) |> Map.keys() == ["a", "b", "c"]
    end

    test "is another one than that of another harness, or than one without an id", context do
      store = start!(context)
      calls = for harness <- [:claude, :codex], do: call(@now, id: "same", harness: harness)
      none = call(@now, id: nil, input: 10)

      assert Store.commit(calls ++ [none, none], %{}, store) == :ok
      assert Store.commit([none], %{}, store) == :ok
      assert %{"claude" => %{input: 31}, "codex" => %{input: 1}} = usage(store, "1h").totals
    end

    test "leaves only a hash behind, at the time of its window", context do
      store = start!(context)
      :ok = Store.commit([call(@now - 100, id: "SECRET-MARKER")], %{}, store)

      assert {:ok, [point]} = TempoDB.query(:sys.get_state(store).db, "seen")
      assert %{"hash" => hash} = point.fields
      assert map_size(point.fields) == 1 and point.tags == %{}
      assert hash in 0..(2 ** 63 - 1)
      assert DateTime.to_unix(point.timestamp) == @now - 106

      for path <- Path.wildcard(context.dir <> "/**", match_dot: true), File.regular?(path) do
        refute File.read!(path) =~ "SECRET-MARKER"
      end
    end

    test "is dropped when it is too old, and its id not kept", context do
      store = start!(context)
      :ok = Store.commit([call(@now - 30 * @day - 10)], %{}, store)
      assert seen(store) == []
      assert :sys.get_state(store).seen == %{}
    end

    for {name, id} <- [with: "msg_a", without: nil], step <- [:journaled, :written] do
      test "#{name} an id: a stop after the step #{step} does not double it", context do
        store = start!(context, dies_at(unquote(step)))
        call = call(@now, id: unquote(id))
        catch_exit(Store.commit([call], %{"a" => %{"offset" => 1}}, store))

        for n <- 1..2 do
          store = start!(context)
          # A forked file.
          again = if unquote(id), do: [call, call], else: []
          assert Store.commit(again, %{"b" => %{"offset" => n}}, store) == :ok
          assert total(store) == 1
          GenServer.stop(store)
        end
      end
    end

    for {name, days} <- [split: 1, crowded: 0] do
      test "counts once in a #{name} commit, also after a stop in it", context do
        calls = for n <- 1..12_000, do: call(@now - 20 - n * 10 * unquote(days), id: "msg_#{n}")
        store = start!(context, dies_at(:written))
        catch_exit(Store.commit(calls, %{}, store))

        {:ok, journal} = TokenFlow.Journal.read(Path.join(context.dir, "journal.json"))
        assert length(journal.batches) > 1

        for {_, points, seen} <- journal.batches do
          # A count and its hash are never apart.
          assert points |> Enum.map(&elem(&1, 3)) |> Enum.sum() == length(seen)
          assert length(points) + length(seen) + 1 <= 10_000
        end

        for _ <- 1..2 do
          store = start!(context)
          assert total(store) == 12_000
          assert Store.commit(Enum.reverse(calls), %{}, store) == :ok
          assert total(store) == 12_000
          assert length(seen(store)) == 12_000
          GenServer.stop(store)
        end
      end
    end

    for {name, steps} <- [landed: [:wal_sync, :truncate], lost: [:append]],
        restart? <- [false, true] do
      test "of a write that #{name} counts once, restart: #{restart?}", context do
        {faults, opts} = faults()
        store = start!(context, opts)
        first = call(@now)
        second = call(@now, input: 10)
        :ok = Store.commit([first], %{}, store)

        Agent.update(faults, fn _ -> unquote(steps) end)
        {:error, {:unknown_outcome, _}} = Store.commit([second], %{}, store)
        Agent.update(faults, fn _ -> [] end)

        store =
          if unquote(restart?) do
            GenServer.stop(store)
            start!(context)
          else
            store
          end

        assert Store.commit([first, second, call(@now, input: 100)], %{}, store) == :ok
        assert total(store) == 111
      end
    end

    test "that was not accepted counts when it comes again", context do
      store = start!(context)
      blocked = Path.join(context.dir, "journal.json.tmp")
      File.mkdir!(blocked)
      call = call(@now)
      assert Store.commit([call], %{}, store) == {:error, :eisdir}
      File.rmdir!(blocked)
      assert Store.commit([call], %{}, store) == :ok
      assert total(store) == 1
    end

    for days <- [20, 29, 31, 33, 400], open <- [:nothing, :journaled, :written] do
      test "does not count again after #{days} idle days, #{open} left open", context do
        store =
          start!(context, if(unquote(open) == :nothing, do: [], else: dies_at(unquote(open))))

        call = call(@now)

        if unquote(open) == :nothing do
          :ok = Store.commit([call], %{}, store)
          GenServer.stop(store)
        else
          catch_exit(Store.commit([call], %{}, store))
        end

        later = @now + unquote(days) * @day
        set_clock(context, later)
        store = start!(context)
        maintain(store)
        assert Store.commit([call, call(later, input: 10)], %{}, store) == :ok
        # What was only in the journal had expired by then.
        lost = if unquote(open) == :journaled and unquote(days) > 30, do: 1, else: 0
        assert usage(store, "5m").totals["claude"].input == 10
        if unquote(days) < 365, do: assert(total(store, "1y") == 11 - lost)
      end
    end

    # The detail is refused from 30 days on, so an id is needed no longer.
    test "is remembered for 32 days", context do
      store = start!(context)
      :ok = Store.commit([call(@now)], %{}, store)

      set_clock(context, @now + 31 * @day)
      :ok = Store.commit([call(@now + 31 * @day)], %{}, store)
      assert map_size(:sys.get_state(store).seen) == 2
      assert length(seen(store)) == 2

      set_clock(context, @now + 33 * @day)
      :ok = Store.commit([call(@now + 33 * @day)], %{}, store)
      assert map_size(:sys.get_state(store).seen) == 2
      assert length(seen(store)) == 2
    end

    # `commit` and `start` forget ids by the wrong clock, and TempoDB expires
    # nothing for good before its maintenance.
    for ahead <- [10 * 60, 3 * @day, 40 * @day, 400 * @day],
        maintained? <- [false, true],
        during <- [:commit, :start] do
      test "is not doubled by a clock #{ahead} seconds ahead at a #{during}, " <>
             "maintained: #{maintained?}",
           context do
        store = start!(context)
        old = for n <- 0..29, do: call(@now - n * @day)
        :ok = Store.commit(old, %{}, store)
        maintain(store)

        set_clock(context, @now + unquote(ahead))

        store =
          if unquote(during) == :start do
            GenServer.stop(store)
            start!(context)
          else
            :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
            store
          end

        if unquote(maintained?), do: maintain(store)
        set_clock(context, @now)

        before = total(store, "1y")
        assert Store.commit(old, %{"b" => %{"offset" => 1}}, store) == :ok
        assert total(store, "1y") == before

        GenServer.stop(store)
        store = start!(context)
        assert Store.commit(old, %{"c" => %{"offset" => 1}}, store) == :ok
        assert total(store, "1y") == before
      end
    end

    test "whose hash TempoDB refuses is dropped and does not block", context do
      store = start!(context)
      :ok = Store.commit([call(@now, id: "msg_a")], %{}, store)
      # The journal has the ids of the last commit.
      :ok = Store.commit([call(@now)], %{}, store)
      GenServer.stop(store)

      # Only the ids have expired, for good.
      db =
        start_supervised!(
          {TempoDB,
           path: Path.join(context.dir, "db"),
           lock_timeout: 10_000,
           clock: fn -> (@now + 40 * @day) * 1_000_000 end,
           retention: :infinity,
           measurement_retention: %{"seen" => {:days, 32}},
           rollups: [{"usage", {:hours, 1}, retention: {:days, 800}}]}
        )

      :ok = TempoDB.maintain(db)
      stop_supervised!({TempoDB, Path.join(context.dir, "db")})

      store = start!(context)
      before = total(store)

      log =
        capture_log(fn ->
          assert Store.commit([call(@now, id: "msg_a")], %{"a" => %{"offset" => 1}}, store) == :ok
        end)

      assert log =~ "Dropped 1 "
      assert total(store) == before
      later = @now + 9 * @day
      set_clock(context, later)
      assert Store.commit([call(later, input: 100)], %{}, store) == :ok
      assert total(store) == before + 100
    end
  end

  describe "a commit while the clock was ahead" do
    # How often the hashes are read from TempoDB.
    defp count_loads(context) do
      test = self()
      db = Path.join(context.dir, "db")
      id = "loads-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:tempo_db, :query, :stop],
        fn _, _, meta, _ ->
          if meta.path == db and meta[:measurement] == "seen", do: send(test, :loaded)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp commit_ahead(context, store, days, id \\ "msg_ahead") do
      set_clock(context, @now + days * @day)
      :ok = Store.commit([call(@now + days * @day, id: id)], %{}, store)
      set_clock(context, @now)
    end

    for days <- [40, 400] do
      test "by #{days} days does not drop new calls, nor double old ones", context do
        store = start!(context)
        old = for n <- [0, 1, 10, 29], do: call(@now - n * @day)
        :ok = Store.commit(old, %{}, store)
        ahead = call(@now + unquote(days) * @day, id: "msg_ahead")
        commit_ahead(context, store, unquote(days))
        before = total(store, "1y")
        assert before == 4
        count_loads(context)

        new = [call(@now, input: 10), call(@now - 29 * @day, input: 100)]
        log = capture_log(fn -> assert Store.commit(new ++ old, %{}, store) == :ok end)
        refute log =~ "Dropped"
        assert total(store, "1y") == before + 110

        # The one of the wrong time is still known too.
        assert Store.commit([ahead | new ++ old], %{}, store) == :ok
        assert Store.commit([call(@now, input: 1000)], %{}, store) == :ok
        assert total(store, "1y") == before + 1110

        # Once for the correction, not for each commit.
        assert_received :loaded
        refute_received :loaded
      end
    end

    # On opening, TempoDB lets the hashes expire, but notes it on disk only when
    # it deletes a file.
    test "or a start is made good by a restart if no file has expired", context do
      store = start!(context)
      old = call(@now - @day)
      :ok = Store.commit([old], %{}, store)
      GenServer.stop(store)
      set_clock(context, @now + 40 * @day)
      store = start!(context)
      set_clock(context, @now)
      GenServer.stop(store)

      store = start!(context)
      assert Store.commit([old, call(@now, input: 10)], %{}, store) == :ok
      assert total(store) == 11
    end

    test "does not load again and again when TempoDB has expired the hashes", context do
      store = start!(context)
      old = call(@now - @day)
      :ok = Store.commit([old], %{}, store)
      set_clock(context, @now + 40 * @day)
      :ok = Store.commit([call(@now + 40 * @day)], %{}, store)
      maintain(store)
      set_clock(context, @now)
      count_loads(context)
      before = total(store, "1y")

      for n <- 1..5 do
        assert Store.commit([old, call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
      end

      assert total(store, "1y") == before
      refute_received :loaded
    end

    # The limit of TempoDB then has a fraction too, unlike the times of windows.
    for scenario <- [:started_ahead, :restarted_after_deletion] do
      test "nor with fractions of a second, #{scenario}", context do
        half = &Agent.update(context.clock, fn _ -> &1 * 1_000_000 + 500_000 end)
        half.(@now)
        store = start!(context)
        old = call(@now - @day)
        :ok = Store.commit([old], %{}, store)
        # In a file, which can expire.
        maintain(store)
        GenServer.stop(store)

        half.(@now + 40 * @day)
        store = start!(context)
        maintain(store)
        half.(@now)

        store =
          if unquote(scenario) == :restarted_after_deletion do
            GenServer.stop(store)
            start!(context)
          else
            store
          end

        {:ok, info} = TempoDB.info(:sys.get_state(store).db)
        assert %DateTime{microsecond: {500_000, 6}} = info.measurements["seen"].expired_before
        count_loads(context)

        for n <- 1..5 do
          assert Store.commit([old, call(@now)], %{"a" => %{"offset" => n}}, store) == :ok
        end

        refute_received :loaded
      end
    end

    test "small steps back load nothing", context do
      store = start!(context)
      count_loads(context)

      for step <- [0, -5, -3600] do
        set_clock(context, @now + step)
        assert Store.commit([call(@now + step)], %{}, store) == :ok
      end

      assert total(store) == 3
      refute_received :loaded
    end

    test "is not accepted while the hashes cannot be loaded, and then counts once", context do
      # With one reader at a time, another one keeps the store from reading.
      store = start!(context, db_options: [max_readers: 1])
      old = call(@now - @day)
      :ok = Store.commit([old], %{"a" => %{"offset" => 1}}, store)
      commit_ahead(context, store, 40)

      db = :sys.get_state(store).db
      test = self()

      {:ok, reader} =
        Task.start_link(fn ->
          "commits"
          |> TempoDB.Query.new()
          |> TempoDB.stream(db)
          |> Enum.each(fn _ ->
            send(test, :reading)
            receive do: (:go -> :ok)
          end)

          send(test, :done)
        end)

      assert_receive :reading
      calls = [old, call(@now, input: 10)]

      for _ <- 1..2 do
        assert Store.commit(calls, %{"a" => %{"offset" => 2}}, store) == {:error, :busy}
        assert Store.positions(store) == %{"a" => %{"offset" => 1}}
      end

      for _ <- 1..2, do: send(reader, :go)
      assert_receive :done
      assert Store.commit(calls, %{"a" => %{"offset" => 2}}, store) == :ok
      assert total(store) == 11
      assert Store.positions(store) == %{"a" => %{"offset" => 2}}
    end
  end

  describe "forget" do
    test "drops positions for good, in one journal write", context do
      store = start!(context)
      positions = Map.new(~w(a b c), &{&1, %{"offset" => 1}})
      :ok = Store.commit([call(@now)], positions, store)

      assert Store.forget(["a", "b", "other"], store) == :ok
      assert Store.positions(store) == %{"c" => %{"offset" => 1}}
      GenServer.stop(store)
      store = start!(context)
      assert Store.positions(store) == %{"c" => %{"offset" => 1}}
      assert total(store) == 1
    end

    test "keeps a batch that is still open", context do
      {faults, opts} = faults()
      store = start!(context, opts)
      Agent.update(faults, fn _ -> [:append] end)
      {:error, _} = Store.commit([call(@now)], %{"a" => %{"offset" => 1}}, store)
      assert Store.forget(["a"], store) == :ok
      GenServer.stop(store)

      store = start!(context)
      assert total(store) == 1
      assert Store.positions(store) == %{}
    end

    test "leaves everything as it was if the journal cannot be written", context do
      store = start!(context)
      :ok = Store.commit([], %{"a" => %{"offset" => 1}}, store)
      File.mkdir!(Path.join(context.dir, "journal.json.tmp"))
      assert Store.forget(["a"], store) == {:error, :eisdir}
      assert Store.positions(store) == %{"a" => %{"offset" => 1}}
      # Without news there is nothing to write.
      assert Store.forget(["other"], store) == :ok
    end
  end

  test "a crash report shows neither calls, positions nor paths", context do
    store = start!(context, hook: fn _ -> raise ArgumentError, "SECRET-MARKER" end)
    ref = Process.monitor(store)
    calls = [call(@now, id: "SECRET-MARKER", model: "SECRET-MARKER")]

    log =
      capture_log(fn ->
        catch_exit(Store.commit(calls, %{"SECRET-MARKER" => %{"offset" => 1}}, store))
        assert_receive {:DOWN, ^ref, _, _, _}
      end)

    assert log =~ "terminating"
    assert log =~ "ArgumentError"
    refute log =~ "SECRET-MARKER"
    refute log =~ context.dir

    # A clause error has the arguments in its stack trace.
    store = start!(context)

    log =
      capture_log(fn ->
        catch_exit(GenServer.call(store, {:commit, [{"SECRET-MARKER"}], %{}}))

        catch_exit(
          GenServer.call(start!(context, name: :other_store), {:nothing, "SECRET-MARKER"})
        )
      end)

    assert log =~ "terminating"
    refute log =~ "SECRET-MARKER"
  end

  test "a file that got shorter is read again, but only newer calls count", context do
    store = start!(context)
    path = Path.join(context.tmp_dir, "session.jsonl")

    line = fn id, second, input ->
      Jason.encode!(%{
        "type" => "assistant",
        "timestamp" => second |> DateTime.from_unix!() |> DateTime.to_iso8601(),
        "message" => %{
          "id" => id,
          "model" => "claude-test",
          "usage" => %{"input_tokens" => input, "output_tokens" => 0}
        }
      }) <> "\n"
    end

    round = fn store ->
      {:ok, calls, position} = Claude.read(path, Store.positions(store)[path])
      Store.commit(calls, %{path => position}, store)
    end

    File.write!(path, [line.("m1", @now - 90, 1), line.("m2", @now - 80, 10)])
    assert round.(store) == :ok
    assert total(store) == 11

    # The position comes from the disk.
    GenServer.stop(store)
    store = start!(context)

    File.write!(path, line.("m2", @now - 80, 10))
    assert round.(store) == :ok
    assert total(store) == 11

    File.write!(path, line.("m3", @now - 70, 100), [:append])
    assert round.(store) == :ok
    assert round.(store) == :ok
    assert total(store) == 111
  end
end
