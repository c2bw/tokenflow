defmodule TokenFlow.Store.CommitTest do
  use TokenFlow.StoreCase, async: true

  import ExUnit.CaptureLog

  alias TokenFlow.Readers.Claude
  alias TokenFlow.Store

  @now now()
  @day 86_400
  @none %{input: 0, cache_write: 0, cache_read: 0, output: 0}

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
        log_of(store, fn ->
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
