defmodule TokenFlow.JsonLinesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias TokenFlow.Call
  alias TokenFlow.JsonLines

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "a.jsonl")}
  end

  test "reads complete lines and leaves a half-written one", %{path: path} do
    File.write!(path, ~s({"n":1}\n{"n":2}\n{"n":))

    assert {:ok, [%{"n" => 1}, %{"n" => 2}], 16} = JsonLines.read(path, 0)
    assert {:ok, [], 16} = JsonLines.read(path, 16)

    File.write!(path, ~s(3}\n), [:append])

    assert {:ok, [%{"n" => 3}], 24} = JsonLines.read(path, 16)
    assert {:ok, [], 24} = JsonLines.read(path, 24)
  end

  test "stops near the limit and continues from there", %{path: path} do
    File.write!(path, ~s({"n":1}\n{"n":2}\n{"n":3}\n))

    assert {:ok, [%{"n" => 1}], 8} = JsonLines.read(path, 0, 10)
    assert {:ok, [%{"n" => 2}], 16} = JsonLines.read(path, 8, 10)
    assert {:ok, [%{"n" => 3}], 24} = JsonLines.read(path, 16, 10)
  end

  test "reads past the limit to finish one longer line", %{path: path} do
    long = String.duplicate("x", 100)
    File.write!(path, ~s({"s":"#{long}"}\n{"n":2}\n))

    assert {:ok, [%{"s" => ^long}], 109} = JsonLines.read(path, 0, 10)
    assert {:ok, [%{"n" => 2}], 117} = JsonLines.read(path, 109, 10)
  end

  test "waits for a longer line that is not finished", %{path: path} do
    File.write!(path, ~s({"s":"#{String.duplicate("x", 100)}))

    assert {:ok, [], 0} = JsonLines.read(path, 0, 10)
  end

  test "skips malformed lines and other JSON values without logging", %{path: path} do
    File.write!(path, ~s(not json SECRET\n\n[1]\n7\n{"n":1}\n))

    log =
      capture_log(fn ->
        assert {:ok, [%{"n" => 1}], 31} = JsonLines.read(path, 0)
      end)

    assert log == ""
  end

  test "returns file errors as bare atoms", %{tmp_dir: tmp_dir, path: path} do
    assert JsonLines.read(path, 0) == {:error, :enoent}
    assert {:error, reason} = JsonLines.read(tmp_dir, 0)
    assert is_atom(reason)
    assert JsonLines.resume(path, nil) == {:error, :enoent}
  end

  test "resume keeps the position of the same, grown file", %{path: path} do
    File.write!(path, "{}\n")
    assert {:ok, position} = JsonLines.resume(path, nil)
    assert %{"offset" => 0, "last_at" => nil, "skip_until" => nil} = position

    read = %{position | "offset" => 3, "last_at" => 5}
    File.write!(path, "{}\n", [:append])

    assert JsonLines.resume(path, read) == {:ok, read}
  end

  test "resume starts again when the file shrank", %{path: path} do
    File.write!(path, "{}\n{}\n")
    {:ok, position} = JsonLines.resume(path, nil)
    read = Map.merge(position, %{"offset" => 6, "last_at" => 5, "last_id" => "a"})
    File.write!(path, "{}\n")

    assert {:ok, %{"offset" => 0, "last_at" => 5, "skip_until" => 5} = restarted} =
             JsonLines.resume(path, read)

    refute Map.has_key?(restarted, "last_id")
  end

  test "resume starts again when another file took the path", %{tmp_dir: tmp_dir, path: path} do
    File.write!(path, "{}\n")
    {:ok, position} = JsonLines.resume(path, nil)
    read = %{position | "offset" => 3, "last_at" => 5}

    other = Path.join(tmp_dir, "other")
    File.write!(other, "{}\n{}\n")
    File.rename!(other, path)

    assert {:ok, %{"offset" => 0, "skip_until" => 5, "inode" => inode}} =
             JsonLines.resume(path, read)

    assert inode != position["inode"]
  end

  test "new_calls drops calls up to skip_until and remembers the latest time" do
    calls = for at <- [4, 5, 7, 6], do: %Call{harness: :claude, model: "m", at: at}

    assert {[%Call{at: 7}, %Call{at: 6}], %{"last_at" => 7}} =
             JsonLines.new_calls(calls, %{"last_at" => 5, "skip_until" => 5})

    assert {^calls, %{"last_at" => 7}} =
             JsonLines.new_calls(calls, %{"last_at" => nil, "skip_until" => nil})

    assert {[], %{"last_at" => 9}} =
             JsonLines.new_calls([], %{"last_at" => 9, "skip_until" => nil})
  end

  test "new_calls leaves calls with an id to the store, whatever their time" do
    calls = for {at, id} <- [{4, "a"}, {5, "b"}, {5, nil}, {5, ""}, {6, nil}], do: call(at, id)

    assert {new, %{"last_at" => 6}} =
             JsonLines.new_calls(calls, %{"last_at" => 5, "skip_until" => 5})

    assert Enum.map(new, &{&1.at, &1.id}) == [{4, "a"}, {5, "b"}, {6, nil}]

    assert {[%Call{id: "a"}], %{"last_at" => 5}} =
             JsonLines.new_calls([call(4, "a")], %{"last_at" => 5, "skip_until" => 5})
  end

  defp call(at, id), do: %Call{harness: :claude, model: "m", at: at, id: id}

  test "the skip_until cutoff holds over several reads of a replaced file", %{
    tmp_dir: tmp_dir,
    path: path
  } do
    File.write!(path, "{}\n")
    {:ok, position} = JsonLines.resume(path, nil)
    counted = %{position | "offset" => 3, "last_at" => 2}

    other = Path.join(tmp_dir, "other")
    File.write!(other, for(at <- 1..4, do: ~s({"at":#{at}}\n)))
    File.rename!(other, path)

    {calls, position} =
      Enum.map_reduce(1..4, counted, fn _, position ->
        {:ok, position} = JsonLines.resume(path, position)
        # One line at a time: each is 9 bytes.
        {:ok, [%{"at" => at}], offset} = JsonLines.read(path, position["offset"], 9)
        call = %Call{harness: :claude, model: "m", at: at}
        {calls, position} = JsonLines.new_calls([call], position)
        {calls, %{position | "offset" => offset}}
      end)

    assert [%Call{at: 3}, %Call{at: 4}] = List.flatten(calls)
    assert %{"last_at" => 4, "skip_until" => 2} = position
  end
end
