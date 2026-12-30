defmodule TokenFlow.Readers.AgyTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Exqlite.Sqlite3
  alias TokenFlow.Call
  alias TokenFlow.Readers.Agy

  @moduletag :tmp_dir

  # Finish times in the tests are this many seconds plus a small number.
  @base 1_798_000_000

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "conversation.db")}
  end

  # A small protobuf encoder: messages are lists of {field, value}, where a
  # value is an integer, a string or another message.
  defp encode(fields), do: for({field, value} <- fields, into: "", do: field(field, value))

  defp field(field, value) when is_integer(value), do: varint(field <<< 3) <> varint(value)
  defp field(field, value) when is_list(value), do: field(field, encode(value))

  defp field(field, value) when is_binary(value),
    do: varint(field <<< 3 ||| 2) <> varint(byte_size(value)) <> value

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: <<1::1, n::7>> <> varint(n >>> 7)

  defp usage(id, input \\ 10) do
    [{2, input}, {3, 7}, {5, 30}, {9, 5}, {10, 2}] ++ if(id, do: [{11, id}], else: [])
  end

  defp gen(idx, usage, rest \\ [{19, "gemini-test"}]) do
    {:gen, idx, encode([{1, [{1, "invented text"}, {4, usage}] ++ rest}])}
  end

  defp step(idx, id, second, nanos \\ []) do
    finish = [{1, @base + second}] ++ nanos
    {:step, idx, encode([{1, [{1, @base}]}, {8, finish}, {9, [{7, "other"}, {11, id}]}])}
  end

  # A row with its step.
  defp call(idx, id, second, input \\ 10),
    do: [gen(idx, usage(id, input)), step(idx * 2, id, second)]

  defp open(path) do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA journal_mode=WAL")
    db
  end

  # Closing the only connection moves everything into the database file and
  # removes the side files.
  defp write(path, rows) do
    db = open(path)
    create(db)
    insert(db, rows)
    :ok = Sqlite3.close(db)
    touch(path)
  end

  defp create(db) do
    :ok =
      Sqlite3.execute(db, """
      CREATE TABLE IF NOT EXISTS gen_metadata (idx integer primary key, data blob, size integer);
      CREATE TABLE IF NOT EXISTS steps
        (idx integer primary key, step_type integer, status integer, metadata blob);
      """)
  end

  defp insert(db, rows) do
    :ok = Sqlite3.execute(db, "BEGIN")

    for row <- List.flatten([rows]) do
      {sql, values} =
        case row do
          {:gen, idx, data} ->
            {"INSERT INTO gen_metadata VALUES (?, ?, 0)", [idx, blob(data)]}

          {:step, idx, metadata} ->
            {"INSERT INTO steps VALUES (?, 1, 3, ?)", [idx, blob(metadata)]}
        end

      {:ok, statement} = Sqlite3.prepare(db, sql)
      :ok = Sqlite3.bind(statement, values)
      :done = Sqlite3.step(db, statement)
      :ok = Sqlite3.release(db, statement)
    end

    :ok = Sqlite3.execute(db, "COMMIT")
  end

  defp blob(nil), do: nil
  defp blob(data), do: {:blob, data}

  defp execute(path, sql) do
    db = open(path)
    :ok = Sqlite3.execute(db, sql)
    :ok = Sqlite3.close(db)
    touch(path)
  end

  defp at(second), do: (@base + second) * 1_000_000

  # File times have whole seconds, so changes in one test need different ones.
  defp touch(path),
    do: File.touch!(path, @base + 1000 + System.unique_integer([:positive, :monotonic]))

  defp mtime(path), do: File.stat!(path, time: :posix).mtime

  # A clock that is `age` seconds past the last change of the file.
  defp aged(path, age), do: fn -> mtime(path) + age end

  # Reads a file that has not changed for a minute.
  defp read(path, position), do: Agy.read(path, position, aged(path, 60))

  # Reads as a caller does, until the position stops changing.
  defp read_all(path, position, clock) do
    case Agy.read(path, position, clock) do
      {:ok, calls, ^position} ->
        {calls, position}

      {:ok, calls, next} ->
        with {more, last} <- read_all(path, next, clock), do: {calls ++ more, last}
    end
  end

  test "maps a row to a call, with the finish time of its step", %{path: path, tmp_dir: tmp_dir} do
    write(path, [gen(0, usage("r1")), step(4, "r0", 1), step(5, "r1", 2, [{2, 345_678_999}])])

    # In WAL mode, with its side files gone.
    assert <<_::binary-size(18), 2, 2, _::binary>> = File.read!(path)
    assert File.ls!(tmp_dir) == ["conversation.db"]

    assert {:ok, [call], position} = read(path, nil)

    assert call == %Call{
             harness: :agy,
             model: "gemini-test",
             at: at(2) + 345_678,
             id: "r1",
             input: 10,
             cache_write: 0,
             cache_read: 30,
             output: 7
           }

    assert File.ls!(tmp_dir) == ["conversation.db"]
    assert position |> Jason.encode!() |> Jason.decode!() == position
    assert {:ok, [], _} = read(path, position)
  end

  test "takes missing counts as zero and a missing model as unknown", %{path: path} do
    write(path, [
      gen(0, [{11, "r0"}], []),
      gen(1, usage("r1"), [{19, ""}]),
      step(0, "r0", 1),
      step(1, "r1", 2)
    ])

    assert {:ok, [first, second], _} = read(path, nil)
    assert {first.model, second.model} == {"unknown", "unknown"}
    assert {first.input, first.cache_read, first.output} == {0, 0, 0}
  end

  test "reads only the rows after the last one", %{path: path} do
    write(path, call(0, "r0", 1))
    assert {:ok, [_], position} = read(path, nil)

    write(path, call(1, "r1", 2, 20))
    assert {:ok, [%Call{input: 20} = call], _} = read(path, position)
    assert call.at == at(2)
  end

  test "reads a long conversation in parts", %{path: path} do
    write(path, for(n <- 0..449, do: call(n, "r#{n}", n, n)))

    assert {:ok, calls, _} = read(path, nil)
    assert length(calls) < 450

    {calls, _} = read_all(path, nil, aged(path, 60))
    assert Enum.map(calls, & &1.input) == Enum.to_list(0..449)
  end

  test "does not open an unchanged file again", %{path: path} do
    write(path, call(0, "r0", 1))
    clock = aged(path, 60)
    {[_], position} = read_all(path, nil, clock)

    # Same file, size and time, but no longer a database.
    %{size: size, mtime: mtime} = File.stat!(path, time: :posix)
    File.write!(path, String.duplicate("x", size))
    File.touch!(path, mtime)

    assert Agy.read(path, position, clock) == {:ok, [], position}

    File.touch!(path, mtime + 1)
    assert Agy.read(path, position, clock) == {:error, :unreadable}
  end

  test "leaves a file alone that changed in the last two seconds", %{path: path} do
    write(path, call(0, "r0", 1))

    for age <- [-2, -1, 0, 1] do
      assert Agy.read(path, nil, aged(path, age)) == {:error, :changed}
    end

    assert {:ok, [_], position} = Agy.read(path, nil, aged(path, 2))

    write(path, call(1, "r1", 2))
    assert Agy.read(path, position, aged(path, 1)) == {:error, :changed}
    assert {:ok, [_], _} = Agy.read(path, position, aged(path, 2))
  end

  test "does not lose a row that is written during a read", %{path: path} do
    write(path, call(0, "r0", 1))
    mtime = mtime(path)

    # A write in the same second as the one before, which the file does not
    # show. The clock is two seconds on once it is done.
    clock = fn ->
      unless Process.put(:written, true) do
        write(path, call(1, "r1", 2))
        File.touch!(path, mtime)
      end

      mtime + 2
    end

    {calls, _} = read_all(path, nil, clock)
    assert Enum.map(calls, & &1.at) == [at(1), at(2)]
  end

  test "reads a file with a time in the future", %{path: path} do
    write(path, call(0, "r0", 1))
    clock = aged(path, -3)

    assert {:ok, [_], position} = Agy.read(path, nil, clock)
    assert Agy.read(path, position, clock) == {:ok, [], position}
  end

  test "a row without a time takes that of the next timed row", %{path: path} do
    write(path, [gen(0, usage(nil)), gen(1, usage("no step")), call(2, "r2", 5)])

    assert {:ok, calls, _} = read(path, nil)
    assert Enum.map(calls, & &1.at) == [at(5), at(5), at(5)]
    assert Enum.map(calls, & &1.id) == [nil, "no step", "r2"]
  end

  test "finds the next timed row past the limit of one read", %{path: path} do
    write(path, [for(n <- 0..449, do: gen(n, usage(nil))), call(450, "last", 5)])

    {calls, _} = read_all(path, nil, aged(path, 60))
    assert length(calls) == 451
    assert Enum.all?(calls, &(&1.at == at(5)))
  end

  test "a last row without a time waits ten minutes, then takes the file's", %{path: path} do
    # The step of r1 has no finish time yet.
    unfinished = {:step, 9, encode([{9, [{11, "r1"}]}])}
    write(path, [call(0, "r0", 1), gen(1, usage("r1")), unfinished])

    assert {:ok, [%Call{at: at}], position} = Agy.read(path, nil, aged(path, 599))
    assert at == at(1)
    assert {:ok, [], ^position} = Agy.read(path, position, aged(path, 599))

    assert {:ok, [call], position} = Agy.read(path, position, aged(path, 600))
    assert call.at == mtime(path) * 1_000_000
    assert {:ok, [], ^position} = Agy.read(path, position, aged(path, 601))
  end

  test "a waiting row takes the time of a row that comes later", %{path: path} do
    write(path, gen(0, usage(nil)))
    assert {:ok, [], position} = read(path, nil)

    write(path, call(1, "r1", 5))
    assert {:ok, calls, _} = read(path, position)
    assert Enum.map(calls, & &1.at) == [at(5), at(5)]
  end

  test "starts again when the conversation was rewound", %{path: path} do
    write(path, for(n <- 0..3, do: call(n, "r#{n}", n)))
    assert {:ok, [_, _, _, _], position} = read(path, nil)

    # Rewound, with nothing new yet.
    execute(path, "DELETE FROM gen_metadata WHERE idx > 1; DELETE FROM steps WHERE idx > 2")
    assert {:ok, [%Call{id: "r0"}, %Call{id: "r1"}], rewound} = read(path, position)

    # The last index is taken again, by another call.
    write(path, [call(2, "s2", 10), call(3, "s3", 11)])

    # The store drops the calls that it has by their ids.
    for {position, ids} <- [{position, ~w(r0 r1 s2 s3)}, {rewound, ~w(s2 s3)}] do
      assert {:ok, calls, position} = read(path, position)
      assert Enum.map(calls, & &1.id) == ids
      assert calls |> Enum.take(-2) |> Enum.map(& &1.at) == [at(10), at(11)]
      assert {:ok, [], _} = read(path, position)
    end
  end

  test "does not count a row without a time again after a rewind", %{path: path} do
    write(path, [
      call(0, "r0", 1),
      gen(1, usage(nil, 11)),
      gen(2, usage("no step", 12)),
      call(3, "r3", 5)
    ])

    assert {:ok, [_, _, _, _], position} = read(path, nil)

    # Twice, as the rows must also be known after the first time.
    Enum.reduce([10, 20], position, fn second, position ->
      execute(path, "DELETE FROM gen_metadata WHERE idx > 2; DELETE FROM steps WHERE idx > 0")
      write(path, call(3, "s#{second}", second))

      assert {:ok, [%Call{id: "r0"}, call], position} = read(path, position)
      assert call.at == at(second)
      assert position |> Jason.encode!() |> Jason.decode!() == position
      position
    end)
  end

  test "does not count a row again that gets its response id later", %{path: path} do
    write(path, [call(0, "r0", 1), gen(1, usage(nil, 11))])
    assert {:ok, [_, _], position} = Agy.read(path, nil, aged(path, 600))

    execute(path, "DELETE FROM gen_metadata WHERE idx = 1")
    # Later than the file's time, which the row was counted at.
    write(path, [call(1, "r1", 90_000_000, 11), call(2, "r2", 90_000_001, 12)])

    assert {:ok, [%Call{id: "r0"}, %Call{id: "r2", input: 12}], _} = read(path, position)
  end

  test "notices that a last row without an id was replaced", %{path: path} do
    write(path, [call(0, "r0", 1), gen(1, usage(nil, 11))])
    assert {:ok, [_, _], position} = Agy.read(path, nil, aged(path, 600))

    execute(path, "DELETE FROM gen_metadata WHERE idx = 1")
    write(path, [gen(1, usage(nil, 12)), call(2, "r2", 90_000_000, 13)])

    assert {:ok, calls, _} = read(path, position)
    assert Enum.map(calls, &{&1.id, &1.input}) == [{"r0", 10}, {nil, 12}, {"r2", 13}]
  end

  test "steps over a row without usage", %{path: path} do
    no_usage = &{:gen, &1, encode([{1, [{1, "invented text"}]}])}
    write(path, [no_usage.(0), call(1, "r1", 1), no_usage.(2), call(3, "r3", 2), no_usage.(4)])

    assert {:ok, [_, _], position} = read(path, nil)
    assert position["idx"] == 4
    assert read(path, position) == {:ok, [], position}

    # The usage of the last row arrives later.
    execute(path, "DELETE FROM gen_metadata WHERE idx = 4")
    write(path, call(4, "r4", 3))
    assert {:ok, calls, position} = read(path, position)
    assert Enum.map(calls, &{&1.id, &1.at}) == [{"r1", at(1)}, {"r3", at(2)}, {"r4", at(3)}]

    # Without any usage the format may have changed.
    write(path, [no_usage.(5), no_usage.(6)])
    assert read(path, position) == {:error, :unexpected_format}

    write(path, call(7, "r7", 4))
    assert {:ok, [_], %{"idx" => 7}} = read(path, position)
  end

  test "starts again when a conversation was rewound to nothing", %{path: path} do
    write(path, call(0, "r0", 5))
    assert {:ok, [_], position} = read(path, nil)

    execute(path, "DELETE FROM gen_metadata; DELETE FROM steps")
    assert {:ok, [], position} = read(path, position)

    write(path, [call(0, "r0", 5), call(1, "r1", 6)])
    assert {:ok, [%Call{id: "r0"}, call], _} = read(path, position)
    assert call.at == at(6)
  end

  test "gives old calls the same ids again when another file took the path", %{
    path: path,
    tmp_dir: tmp_dir
  } do
    write(path, call(0, "r0", 1))
    assert {:ok, [_], position} = read(path, nil)

    other = Path.join(tmp_dir, "other")
    write(other, [call(0, "r0", 1), call(1, "r1", 2)])
    File.rename!(other, path)

    assert {:ok, calls, _} = read(path, position)
    assert Enum.map(calls, &{&1.id, &1.at}) == [{"r0", at(1)}, {"r1", at(2)}]
  end

  test "reads what is in the file while AGY has it open", %{path: path, tmp_dir: tmp_dir} do
    write(path, call(0, "r0", 1))
    db = open(path)
    insert(db, call(1, "r1", 2))
    files = File.ls!(tmp_dir)
    assert File.stat!(path <> "-wal").size > 0

    assert {:ok, [%Call{} = first], position} = read(path, nil)
    assert first.at == at(1)

    :ok = Sqlite3.execute(db, "PRAGMA wal_checkpoint(PASSIVE)")
    touch(path)
    assert {:ok, [second], _} = read(path, position)
    assert second.at == at(2)

    assert File.ls!(tmp_dir) == files
    :ok = Sqlite3.close(db)
  end

  test "reads from a read-only folder", %{path: path, tmp_dir: tmp_dir} do
    write(path, call(0, "r0", 1))
    File.chmod!(tmp_dir, 0o500)
    on_exit(fn -> File.chmod!(tmp_dir, 0o700) end)

    assert {:ok, [_], _} = read(path, nil)
    assert File.ls!(tmp_dir) == ["conversation.db"]
  end

  test "reads a path with characters that mean something in a URI", %{tmp_dir: tmp_dir} do
    folder = Path.join(tmp_dir, "a b?mode=rwc#c%20d")
    File.mkdir!(folder)
    path = Path.join(folder, "é 100%?#.db")
    write(path, call(0, "r0", 1))

    assert Agy.files(folder) == [path]
    assert {:ok, [_], _} = read(path, nil)
    assert File.ls!(folder) == [Path.basename(path)]
    assert File.ls!(tmp_dir) == [Path.basename(folder)]
  end

  test "lists and reads a file whose name is not UTF-8", %{path: path, tmp_dir: tmp_dir} do
    write(path, call(0, "r0", 1))
    odd = Path.join(tmp_dir, <<"a", 0xFF, ".db">>)
    File.rename!(path, odd)

    assert Agy.files(tmp_dir) == [odd]
    assert {:ok, [_], _} = read(odd, nil)
  end

  test "discards what was read when the file changed meanwhile", %{path: path} do
    write(path, for(n <- 0..199, do: call(n, "r#{n}", n)))
    mtime = mtime(path)
    test = self()

    # Changes the file all the time, so also during the read.
    writer =
      spawn_link(fn ->
        for n <- Stream.iterate(1, &(&1 + 1)) do
          File.touch!(path, mtime + n)
          if n == 1, do: send(test, :writing)
        end
      end)

    assert_receive :writing
    assert Agy.read(path, nil, fn -> 0 end) == {:error, :changed}

    Process.unlink(writer)
    Process.exit(writer, :kill)
  end

  test "refuses rows that do not look as expected", %{path: path, tmp_dir: tmp_dir} do
    bad_rows = [
      # Output is not the sum of its parts.
      gen(0, [{3, 8}, {9, 5}, {10, 2}, {11, "r0"}]),
      # A count, an id and a model of another type.
      gen(0, [{2, "ten"}, {11, "r0"}]),
      gen(0, [{11, 7}]),
      gen(0, [{11, <<0xFF>>}]),
      gen(0, usage("r0"), [{19, 7}]),
      # No usage, no message, not protobuf, nothing.
      {:gen, 0, encode([{1, [{19, "gemini-test"}]}])},
      {:gen, 0, ""},
      {:gen, 0, "SECRET"},
      {:gen, 0, nil},
      # Bad steps.
      [gen(0, usage("r0")), {:step, 0, "SECRET"}],
      [gen(0, usage("r0")), {:step, 0, encode([{8, 5}, {9, [{11, "r0"}]}])}],
      [gen(0, usage("r0")), step(0, "r0", 1 <<< 60)]
    ]

    for {row, n} <- Enum.with_index(bad_rows) do
      path = Path.join(tmp_dir, "#{n}.db")
      write(path, row)
      assert {n, read(path, nil)} == {n, {:error, :unexpected_format}}
    end

    {:gen, 0, data} = gen(0, usage("r0"))
    execute(path, "CREATE TABLE gen_metadata (idx integer primary key, data blob)")
    assert read(path, nil) == {:error, :unexpected_format}

    # Both tables, but the steps have no metadata.
    execute(path, "CREATE TABLE steps (idx integer primary key)")
    execute(path, "INSERT INTO gen_metadata VALUES (0, x'#{Base.encode16(data)}')")
    assert read(path, nil) == {:error, :unexpected_format}
  end

  test "a database without tables or rows has no calls", %{path: path} do
    File.write!(path, "")
    assert {:ok, [], position} = read(path, nil)

    write(path, [])
    assert {:ok, [], position} = read(path, position)

    write(path, call(0, "r0", 1))
    assert {:ok, [_], _} = read(path, position)
  end

  test "tells a broken file from one that is being written", %{path: path} do
    assert Agy.read(path, nil) == {:error, :enoent}

    File.write!(path, String.duplicate("SECRET", 1000))
    assert read(path, nil) == {:error, :unreadable}

    File.write!(path <> "-wal", "")
    assert read(path, nil) == {:error, :unreadable}

    File.write!(path <> "-wal", "x")
    assert read(path, nil) == {:error, :changed}
  end

  test "lists only the databases directly in the folder", %{tmp_dir: tmp_dir} do
    for name <- ~w(b.db a.db a.db-wal a.db-shm notes.txt) do
      File.write!(Path.join(tmp_dir, name), "")
    end

    File.mkdir_p!(Path.join(tmp_dir, "sub.db"))
    File.write!(Path.join(tmp_dir, "sub.db/c.db"), "")

    assert Agy.files(tmp_dir) == [Path.join(tmp_dir, "a.db"), Path.join(tmp_dir, "b.db")]
    assert Agy.files(Path.join(tmp_dir, "missing")) == []
  end
end
