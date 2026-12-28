defmodule TokenFlow.JournalTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Journal

  @moduletag :tmp_dir

  @journal %Journal{
    number: 7,
    batches: [
      {6, [{"claude", "model-a", 1_798_000_000, 1, 2, 3, 4}], [{2 ** 63 - 1, 1_798_000_000}]},
      {7, [{"agy", "unknown", 1_798_000_010, 0, 0, 0, 5}], []}
    ],
    positions: %{"claude/project/a.jsonl" => %{"offset" => 12, "last_at" => nil}}
  }

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "journal.json")}
  end

  test "a missing file is no journal", %{path: path} do
    assert Journal.read(path) == {:ok, nil}
  end

  test "gives back what was written, and leaves no other file", %{path: path, tmp_dir: tmp_dir} do
    assert Journal.write(path, %Journal{}) == :ok
    assert Journal.write(path, @journal) == :ok
    assert Journal.read(path) == {:ok, @journal}
    assert File.ls!(tmp_dir) == ["journal.json"]
  end

  test "keeps whether the first import goes on, which older files do not say", %{path: path} do
    :ok = Journal.write(path, %{@journal | history: true})
    assert {:ok, %Journal{history: true}} = Journal.read(path)

    :ok = Journal.write(path, @journal)
    refute File.read!(path) =~ "history"
    assert {:ok, %Journal{history: false}} = Journal.read(path)
  end

  test "a write that was cut off leaves the last one in place", %{path: path} do
    :ok = Journal.write(path, @journal)
    File.write!(path <> ".tmp", ~s({"version":1,"num))

    assert Journal.read(path) == {:ok, @journal}
    assert Journal.write(path, %{@journal | number: 8, batches: []}) == :ok
    assert {:ok, %Journal{number: 8}} = Journal.read(path)
  end

  test "a failed write says so and leaves the last one in place", %{path: path} do
    :ok = Journal.write(path, @journal)
    File.mkdir!(path <> ".tmp")

    assert Journal.write(path, %Journal{}) == {:error, :eisdir}
    assert Journal.read(path) == {:ok, @journal}
  end

  test "positions that are not JSON are refused", %{path: path} do
    assert Journal.write(path, %Journal{positions: %{"a" => %{"id" => <<255>>}}}) ==
             {:error, :invalid_positions}

    refute File.exists?(path)
  end

  test "damage is an error", %{path: path} do
    :ok = Journal.write(path, @journal)
    whole = File.read!(path)
    good = Jason.decode!(whole)

    batch = fn change ->
      batch = Map.merge(%{"number" => 7, "points" => [], "seen" => []}, change)
      Jason.encode!(%{good | "batches" => [batch]})
    end

    File.write!(path, batch.(%{}))
    assert {:ok, %Journal{}} = Journal.read(path)

    damaged = [
      "",
      binary_part(whole, 0, byte_size(whole) - 1),
      :binary.copy(<<0>>, byte_size(whole)),
      "[]",
      "{}",
      Jason.encode!(%{good | "version" => 1}),
      Jason.encode!(%{good | "number" => -1}),
      Jason.encode!(%{good | "number" => 6}),
      Jason.encode!(%{good | "number" => 8}),
      Jason.encode!(%{good | "positions" => []}),
      Jason.encode!(%{good | "positions" => %{"a" => 1}}),
      Jason.encode!(%{good | "batches" => [%{"number" => 7}]}),
      batch.(%{"points" => [["claude", "m", 1]]}),
      batch.(%{"seen" => [[1]]}),
      batch.(%{"seen" => [[-1, 1]]}),
      batch.(%{"seen" => [[2 ** 63, 1]]}),
      batch.(%{"seen" => [["1", 1]]}),
      batch.(%{"seen" => nil})
    ]

    for content <- damaged do
      File.write!(path, content)
      assert Journal.read(path) == {:error, :damaged_journal}
    end
  end

  test "a journal that cannot be read is an error", %{path: path} do
    File.mkdir!(path)
    assert Journal.read(path) == {:error, :eisdir}
  end
end
