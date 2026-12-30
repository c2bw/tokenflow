defmodule TokenFlow.Readers.ClaudeTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Call
  alias TokenFlow.Readers.Claude

  @moduletag :tmp_dir

  @usage %{
    "input_tokens" => 4,
    "cache_creation_input_tokens" => 12,
    "cache_read_input_tokens" => 200,
    "output_tokens" => 36
  }

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "session.jsonl")}
  end

  defp line(id, second, message \\ %{}) do
    Jason.encode!(%{
      "type" => "assistant",
      "timestamp" => "2026-12-24T13:32:#{second}.048Z",
      "message" => Map.merge(%{"id" => id, "model" => "claude-test", "usage" => @usage}, message)
    }) <> "\n"
  end

  defp at(second) do
    DateTime.to_unix(~U[2026-12-24 13:32:00.048Z], :microsecond) + second * 1_000_000
  end

  # Reads until the position stops moving, as a caller does.
  defp read_all(path, position, calls \\ []) do
    case Claude.read(path, position) do
      {:ok, new, ^position} -> {calls ++ new, position}
      {:ok, new, next} -> read_all(path, next, calls ++ new)
    end
  end

  test "maps a line to a call", %{path: path} do
    File.write!(path, line("msg_1", 10))

    assert {:ok, [call], position} = Claude.read(path, nil)

    assert call == %Call{
             harness: :claude,
             model: "claude-test",
             at: at(10),
             id: "msg_1",
             input: 4,
             cache_write: 12,
             cache_read: 200,
             output: 36
           }

    assert %{"offset" => offset, "inode" => _, "last_id" => "msg_1", "last_at" => last_at} =
             position

    assert offset == File.stat!(path).size
    assert last_at == at(10)
    assert position |> Jason.encode!() |> Jason.decode!() == position
    assert Claude.read(path, position) == {:ok, [], position}
  end

  test "three lines of one message give one call", %{path: path} do
    File.write!(path, [line("msg_1", 10), line("msg_1", 11), line("msg_1", 12)])

    assert {:ok, [%Call{} = call], _} = Claude.read(path, nil)
    assert call.at == at(10)
  end

  test "repeats split over two reads give one call", %{path: path} do
    File.write!(path, line("msg_1", 10))
    assert {:ok, [_], position} = Claude.read(path, nil)

    File.write!(path, [line("msg_1", 11), line("msg_2", 12)], [:append])

    assert {:ok, [%Call{} = call], _} = Claude.read(path, position)
    assert call.at == at(12)
  end

  test "ignores synthetic messages, other line types and broken lines", %{path: path} do
    user =
      Jason.encode!(%{
        "type" => "user",
        "timestamp" => "2026-12-24T13:32:11Z",
        "message" => %{"id" => "u", "model" => "m", "usage" => @usage}
      })

    File.write!(path, [
      line("msg_1", 10),
      line("msg_2", 11, %{"model" => "<synthetic>"}),
      user <> "\n",
      "{\"usage\": broken\n",
      line("msg_1", 12)
    ])

    assert {:ok, [%Call{model: "claude-test"}], %{"last_id" => "msg_1"}} =
             Claude.read(path, nil)
  end

  test "counts missing and null cache counts as zero", %{path: path} do
    usage = %{"output_tokens" => 7, "input_tokens" => 2, "cache_read_input_tokens" => nil}
    File.write!(path, line("msg_1", 10, %{"usage" => usage}))

    assert {:ok, [%Call{input: 2, cache_write: 0, cache_read: 0, output: 7}], _} =
             Claude.read(path, nil)
  end

  test "takes lines without any usable usage for a changed format", %{path: path} do
    bad = [
      nil,
      %{},
      %{"input_tokens" => 1},
      %{"output_tokens" => 1},
      %{"input_tokens" => nil, "output_tokens" => 1},
      %{"input_tokens" => "1", "output_tokens" => 1},
      %{"input" => 1, "output" => 1}
    ]

    File.write!(path, line("msg_1", 10))
    {:ok, [_], position} = Claude.read(path, nil)
    good = File.read!(path)

    for usage <- bad do
      File.write!(path, [good, line("msg_2", 11, %{"usage" => usage})])
      assert Claude.read(path, position) == {:error, :unexpected_format}

      # A single bad line is skipped once there is a good one.
      File.write!(path, line("msg_3", 12), [:append])
      assert {:ok, [%Call{id: "msg_3"}], _, 1} = Claude.read(path, position)
    end

    no_message = ~s({"type":"assistant","timestamp":"2026-12-24T13:32:14Z"}\n)
    File.write!(path, [good, no_message])
    assert Claude.read(path, position) == {:error, :unexpected_format}

    # Lines that never have usage are no reason.
    synthetic = line("msg_2", 11, %{"model" => "<synthetic>", "usage" => nil})
    File.write!(path, [good, synthetic, ~s({"type":"user","message":{}}\n)])
    assert {:ok, [], _} = Claude.read(path, position)
  end

  test "skips lines with bad counts or missing fields", %{path: path} do
    no_time =
      Jason.encode!(%{
        "type" => "assistant",
        "message" => %{"id" => "a", "model" => "m", "usage" => @usage}
      })

    File.write!(path, [
      for bad <- [-1, 1.5, "3", false] do
        line("msg_bad", 10, %{"usage" => %{"output_tokens" => bad}})
      end,
      line(nil, 11),
      line("msg_2", 12, %{"model" => nil}),
      line("msg_3", 13, %{"usage" => nil}),
      line("msg_4", "xx"),
      no_time <> "\n",
      ~s({"type":"assistant","timestamp":"2026-12-24T13:32:14Z","message":"usage"}\n)
    ])

    assert {:ok, [], %{"last_id" => nil, "last_at" => nil}, 10} = Claude.read(path, nil)
  end

  test "says how many calls it skipped in this read", %{path: path} do
    unknown = %{"usage" => %{"prompt" => 1, "completion" => 1}}
    File.write!(path, [line("msg_1", 10), line("msg_2", 11, unknown), line("msg_3", 12, unknown)])
    assert {:ok, [%Call{id: "msg_1"}], position, 2} = Claude.read(path, nil)
    assert Claude.read(path, position) == {:ok, [], position}
  end

  test "reads a half-written last line the next time", %{path: path} do
    {head, tail} = String.split_at(line("msg_2", 11), 20)
    File.write!(path, [line("msg_1", 10), head])

    assert {:ok, [_], position} = Claude.read(path, nil)
    assert {:ok, [], ^position} = Claude.read(path, position)

    File.write!(path, tail, [:append])

    assert {:ok, [%Call{} = call], _} = Claude.read(path, position)
    assert call.at == at(11)
  end

  test "gives old calls the same ids again after the file is cut", %{path: path} do
    File.write!(path, [line("msg_1", 10), line("msg_2", 20), line("msg_3", 30)])
    assert {[_, _, _], position} = read_all(path, nil)

    # The store knows msg_3 by its id. Its second line is still a repeat.
    File.write!(path, [line("msg_3", 30), line("msg_3", 31)])

    assert {:ok, [%Call{id: "msg_3"}], position} = Claude.read(path, position)
    File.write!(path, line("msg_4", 40), [:append])
    assert {:ok, [%Call{} = call], _} = Claude.read(path, position)
    assert call.at == at(40)
  end

  test "gives new calls at the time of the last one after the file is replaced", %{
    tmp_dir: tmp_dir,
    path: path
  } do
    File.write!(path, line("msg_1", 10))
    assert {:ok, [_], position} = Claude.read(path, nil)

    other = Path.join(tmp_dir, "other")
    File.write!(other, [line("msg_1", 10), line("msg_2", 10)])
    File.rename!(other, path)

    assert {:ok, calls, _} = Claude.read(path, position)
    assert Enum.map(calls, &{&1.id, &1.at}) == [{"msg_1", at(10)}, {"msg_2", at(10)}]
  end

  test "returns file errors as bare atoms", %{path: path} do
    assert Claude.read(path, nil) == {:error, :enoent}
  end

  test "finds session files at any depth, also in dot and glob-named folders", %{
    tmp_dir: tmp_dir
  } do
    root = Path.join(tmp_dir, "pro[j]{e}c*ts?")

    wanted =
      for name <- [
            "-home-x/s.jsonl",
            "-home-x/s/subagents/agent-1.jsonl",
            ".hidden/[a]/.s.jsonl",
            "top.jsonl"
          ] do
        Path.join(root, name)
      end

    others = [Path.join(root, "-home-x/notes.txt"), Path.join(root, "folder.jsonl/x.json")]

    for file <- wanted ++ others do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "")
    end

    assert Claude.files(root) == Enum.sort(wanted)
  end

  test "does not follow links inside the root", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "root")
    File.mkdir_p!(Path.join(root, "p"))
    File.write!(Path.join(root, "p/s.jsonl"), "")
    File.ln_s!(root, Path.join(root, "p/loop"))
    File.ln_s!("s.jsonl", Path.join(root, "p/again.jsonl"))

    assert Claude.files(root) == [Path.join(root, "p/s.jsonl")]
  end

  test "a missing folder has no files", %{tmp_dir: tmp_dir} do
    assert Claude.files(Path.join(tmp_dir, "nope")) == []
  end
end
