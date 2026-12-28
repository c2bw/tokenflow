defmodule TokenFlow.Store.BackupTest do
  use TokenFlow.StoreCase, async: true

  alias TokenFlow.Backup
  alias TokenFlow.Store

  @now now()
  @name "2026-12-28T123456Z"

  defp backups(context), do: Path.join(context.dir, "backups")

  # A data directory made of the backup, as on another machine.
  defp restored(context), do: %{context | dir: Path.join(context.tmp_dir, "restored")}

  test "has what was committed before, and the store goes on", context do
    store = start!(context)
    old = call(@now, input: 1)
    new = call(@now, input: 10)
    :ok = Store.commit([old], %{"a" => %{"offset" => 1}}, store)

    assert Store.backup(store) == {:ok, @name}
    assert File.ls!(backups(context)) == [@name]

    :ok = Store.commit([new], %{"a" => %{"offset" => 2}}, store)
    assert total(store) == 11
    GenServer.stop(store)

    other = restored(context)
    assert Backup.restore(Path.join(backups(context), @name), other.dir) == :ok
    store = start!(other)
    assert total(store) == 1
    assert Store.positions(store) == %{"a" => %{"offset" => 1}}

    # What came after the backup is read again, and counts once.
    assert Store.commit([old, new], %{"a" => %{"offset" => 2}}, store) == :ok
    assert total(store) == 11
  end

  test "can be restored in place by its name, more than once", context do
    store = start!(context)
    :ok = Store.commit([call(@now)], %{}, store)
    {:ok, name} = Store.backup(store)
    GenServer.stop(store)
    assert Backup.restore(name, context.dir) == {:error, :not_empty}

    for _ <- 1..2 do
      File.rm_rf!(Path.join(context.dir, "db"))
      assert Backup.restore(name, context.dir) == {:error, :not_empty}
      File.rm!(Path.join(context.dir, "journal.json"))
      assert Backup.restore(name, context.dir) == :ok

      store = start!(context)
      assert total(store) == 1
      :ok = Store.commit([call(@now)], %{}, store)
      GenServer.stop(store)
    end
  end

  test "of a store without any calls can be restored", context do
    {:ok, name} = context |> start!() |> Store.backup()
    other = restored(context)
    assert Backup.restore(Path.join(backups(context), name), other.dir) == :ok
    store = start!(other)
    assert Store.commit([call(@now)], %{}, store) == :ok
    assert total(store, "1y") == 1
  end

  test "has counts that were waiting for TempoDB", context do
    {faults, opts} = faults()
    store = start!(context, opts)
    :ok = Store.commit([call(@now)], %{}, store)

    Agent.update(faults, fn _ -> [:append] end)
    assert {:error, _} = Store.commit([call(@now, input: 10)], %{}, store)
    # They cannot be written yet, so there is no backup without them.
    assert {:error, _} = Store.backup(store)
    refute File.exists?(Path.join(backups(context), @name))

    Agent.update(faults, fn _ -> [] end)
    assert {:ok, name} = Store.backup(store)
    other = restored(context)
    assert Backup.restore(Path.join(backups(context), name), other.dir) == :ok
    assert total(start!(other)) == 11
  end

  test "is not replaced, and a failed one leaves nothing behind", context do
    store = start!(context)
    :ok = Store.commit([call(@now)], %{}, store)
    File.write!(backups(context), "")
    assert {:error, _} = Store.backup(store)
    File.rm!(backups(context))

    # In the way of the copy.
    blocked = Path.join([backups(context), @name <> ".partial", "db", "file"])
    File.mkdir_p!(blocked)
    log = log_of(store, fn -> assert {:error, _} = Store.backup(store) end)
    assert log =~ "Backup failed: invalid_destination"
    refute log =~ context.dir
    assert File.ls!(backups(context)) == []

    assert Store.backup(store) == {:ok, @name}
    assert Store.backup(store) == {:error, :eexist}
    set_clock(context, @now + 1)
    assert Store.backup(store) == {:ok, "2026-12-28T123457Z"}
    assert total(store) == 1
  end

  test "that is missing or damaged is not restored", context do
    assert Backup.restore("nothing", context.dir) == {:error, :no_backup}

    store = start!(context)
    :ok = Store.commit([call(@now)], %{}, store)
    {:ok, name} = Store.backup(store)
    path = Path.join(backups(context), name)
    other = restored(context)

    File.rm_rf!(Path.join(path, "db"))
    assert {:error, _} = Backup.restore(path, other.dir)
    refute File.exists?(Path.join(other.dir, "journal.json"))
    File.write!(Path.join(path, "journal.json"), "{")
    assert Backup.restore(path, other.dir) == {:error, :damaged_journal}
  end
end
