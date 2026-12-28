defmodule TokenFlow.Store.ImportTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Backup
  alias TokenFlow.Store

  @now now()
  @day 86_400
  @new [import_history: true]

  # One call on each of these days: 1 + 10 + 100 + 1000.
  defp year, do: for({days, n} <- [{0, 0}, {40, 1}, {200, 2}, {360, 3}], do: old(days, 10 ** n))
  defp old(days, input), do: call(@now - days * @day, input: input)

  test "a new store takes the calls of a year, and keeps their hourly totals", context do
    store = start!(context, @new)
    assert Store.importing_history?(store)
    calls = year()
    too_old = old(366, 10_000)
    assert Store.commit([too_old | calls], %{"a" => %{"offset" => 1}}, store) == :ok
    assert total(store, "1y") == 1111

    assert Store.finish_import(store) == :ok
    refute Store.importing_history?(store)
    assert Store.finish_import(store) == :ok
    assert total(store, "1y") == 1111

    # Only the detail of 30 days is left, and older calls no longer count.
    assert length(points(store)) == 1
    assert Store.commit([old(40, 5) | calls], %{}, store) == :ok
    assert total(store, "1y") == 1111
    assert map_size(:sys.get_state(store).seen) == 1

    GenServer.stop(store)
    store = start!(context, @new)
    refute Store.importing_history?(store)
    maintain(store)
    assert Store.commit([old(1, 10_000) | calls], %{}, store) == :ok
    assert total(store, "1y") == 11_111
    assert Store.positions(store) == %{"a" => %{"offset" => 1}}
  end

  for step <- [:journaled, :written] do
    test "goes on after a stop when #{step}, and doubles nothing", context do
      calls = year()
      store = start!(context, @new ++ dies_at(unquote(step)))
      catch_exit(Store.commit(calls, %{"a" => %{"offset" => 1}}, store))

      store = start!(context, @new)
      assert Store.importing_history?(store)
      assert total(store, "1y") == 1111
      # The same calls in a forked session.
      assert Store.commit(calls ++ [old(300, 10_000)], %{}, store) == :ok
      assert Store.finish_import(store) == :ok
      assert total(store, "1y") == 11_111
    end
  end

  test "ends without loss whatever step on disk it is stopped at", context do
    steps = :counters.new(1, [])
    calls = year()

    run = fn dir, last ->
      context = %{context | dir: Path.join(context.dir, dir)}

      hook = fn _, _ ->
        :counters.add(steps, 1, 1)
        if :counters.get(steps, 1) == last, do: Process.exit(self(), :kill), else: :ok
      end

      :counters.put(steps, 1, 1_000_000)
      store = start!(context, @new ++ [db_options: [fault_hook: hook]])
      :ok = Store.commit(calls, %{}, store)
      :counters.put(steps, 1, 0)

      try do
        Store.finish_import(store)
      catch
        :exit, _ -> :ok
      end

      {context, store}
    end

    run.("all", -1)
    count = :counters.get(steps, 1)
    assert count > 5

    # Every step takes a minute.
    for last <- 1..count//15 do
      {context, store} = run.("#{last}", last)

      # It may be on its way down already.
      try do
        GenServer.stop(store)
      catch
        :exit, _ -> :ok
      end

      store = start!(context, @new)
      assert Store.finish_import(store) == :ok
      assert total(store, "1y") == 1111
      assert Store.commit(calls, %{}, store) == :ok
      assert total(store, "1y") == 1111
    end
  end

  test "goes on if the journal cannot be written", context do
    store = start!(context, @new)
    :ok = Store.commit(year(), %{}, store)
    blocked = Path.join(context.dir, "journal.json.tmp")
    File.mkdir!(blocked)
    assert Store.finish_import(store) == {:error, :eisdir}
    assert Store.importing_history?(store)
    File.rmdir!(blocked)
    assert Store.finish_import(store) == :ok
    assert total(store, "1y") == 1111
  end

  test "goes on after a restore", context do
    store = start!(context, @new)
    :ok = Store.commit(year(), %{}, store)
    {:ok, name} = Store.backup(store)
    other = %{context | dir: Path.join(context.tmp_dir, "restored")}
    :ok = Backup.restore(Path.join([context.dir, "backups", name]), other.dir)
    store = start!(other, @new)
    assert Store.importing_history?(store)
    assert Store.finish_import(store) == :ok
    assert total(store, "1y") == 1111
  end

  test "is not begun for data from before there was one", context do
    store = start!(context)
    :ok = Store.commit([old(0, 1)], %{}, store)
    GenServer.stop(store)
    store = start!(context, @new)
    refute Store.importing_history?(store)
    assert Store.commit([old(40, 10)], %{}, store) == :ok
    assert total(store, "1y") == 1
  end
end
