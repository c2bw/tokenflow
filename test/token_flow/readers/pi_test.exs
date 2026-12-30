defmodule TokenFlow.Readers.PiTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Call
  alias TokenFlow.Readers.Pi

  @moduletag :tmp_dir

  @usage %{
    "input" => 4,
    "output" => 36,
    "cacheRead" => 200,
    "cacheWrite" => 12,
    "reasoning" => 30,
    "totalTokens" => 252,
    "cost" => %{"total" => 0.5}
  }
  @zero Map.merge(@usage, %{"input" => 0, "output" => 0, "cacheRead" => 0, "cacheWrite" => 0})

  setup %{tmp_dir: tmp_dir} do
    %{path: Path.join(tmp_dir, "session.jsonl")}
  end

  defp entry(type, id, second, fields) do
    %{"type" => type, "id" => id, "parentId" => "p", "timestamp" => time(second)}
    |> Map.merge(fields)
    |> Jason.encode!()
    |> Kernel.<>("\n")
  end

  defp reply(id, second, message \\ %{}) do
    message =
      Map.merge(%{"role" => "assistant", "model" => "pi-test", "usage" => @usage}, message)

    entry("message", id, second, %{"message" => message})
  end

  defp time(second), do: "2026-12-24T13:32:#{second}.048Z"

  defp at(second),
    do: DateTime.to_unix(~U[2026-12-24 13:32:00.048Z], :microsecond) + second * 1_000_000

  test "maps a reply to a call, at the time of its entry", %{path: path} do
    # The time of the message itself is that of its start.
    File.write!(path, reply("a1b2c3d4", 10, %{"timestamp" => 1_798_000_000_000}))
    assert {:ok, [call], position} = Pi.read(path, nil)

    assert call == %Call{
             harness: :pi,
             model: "pi-test",
             at: at(10),
             id: "a1b2c3d4 " <> time(10),
             input: 4,
             cache_write: 12,
             cache_read: 200,
             output: 36
           }

    assert position["offset"] == File.stat!(path).size
    assert position |> Jason.encode!() |> Jason.decode!() == position
    assert Pi.read(path, position) == {:ok, [], position}
  end

  test "the same short id at another time is another call, a copy is the same", %{path: path} do
    File.write!(path, [reply("a", 10), reply("a", 11), reply("a", 10)])
    assert {:ok, [first, second, copy], _} = Pi.read(path, nil)
    assert first.id != second.id
    assert copy == first
  end

  test "summaries count for the model in use, also in a later read", %{path: path} do
    usage = %{"summary" => "s", "usage" => @usage}
    File.write!(path, [entry("compaction", "a", 10, usage), reply("b", 11)])

    assert {:ok, [%Call{model: "unknown"}, %Call{model: "pi-test"}], position} =
             Pi.read(path, nil)

    File.write!(
      path,
      [
        entry("compaction", "c", 12, usage),
        entry("model_change", "d", 13, %{"modelId" => "other", "provider" => "x"}),
        entry("branch_summary", "e", 14, usage),
        # Without usage, as from an extension.
        entry("compaction", "f", 15, %{"summary" => "s"}),
        entry("compaction", "g", 16, %{"summary" => "s", "usage" => nil})
      ],
      [:append]
    )

    assert {:ok, [%Call{model: "pi-test", output: 36}, %Call{model: "other"}], _} =
             Pi.read(path, position)
  end

  test "a usage entry names its own model", %{path: path} do
    warm = %{"kind" => "cache_warm", "model" => "warm", "usage" => @usage}

    File.write!(path, [
      reply("a", 10),
      entry("usage", "b", 11, warm),
      entry("compaction", "c", 12, %{"usage" => @usage})
    ])

    assert {:ok, calls, _} = Pi.read(path, nil)
    assert Enum.map(calls, & &1.model) == ["pi-test", "warm", "pi-test"]
  end

  test "ignores replies without tokens, tool results and other lines", %{path: path} do
    File.write!(path, [
      ~s({"type":"session","version":3,"id":"x","timestamp":"#{time(10)}","cwd":"/"}\n),
      reply("a", 10, %{"stopReason" => "error", "usage" => @zero}),
      # A subagent has a session file of its own.
      reply("b", 11, %{"role" => "toolResult", "toolName" => "subagent"}),
      entry("custom", "c", 12, %{"data" => %{"usage" => @usage}}),
      "{\"usage\": broken\n",
      reply("d", 13)
    ])

    assert {:ok, [%Call{} = call], _} = Pi.read(path, nil)
    assert call.at == at(13)
  end

  test "takes entries without any usable usage for a changed format", %{path: path} do
    for usage <- [nil, %{}, %{"input" => 1}, %{"input" => "1", "output" => 1}, %{"in" => 1}] do
      File.write!(path, reply("a", 10, %{"usage" => usage}))
      assert Pi.read(path, nil) == {:error, :unexpected_format}

      File.write!(path, reply("b", 11), [:append])
      assert {:ok, [%Call{}], _, 1} = Pi.read(path, nil)
    end
  end

  test "skips and counts what lacks a field or has bad counts", %{path: path} do
    File.write!(path, [
      reply("a", 10),
      reply("b", 11, %{"usage" => %{@usage | "cacheRead" => -1}}),
      reply("c", 11, %{"model" => nil}),
      reply("d", "xx"),
      reply(7, 12),
      ~s({"type":"message","message":{"role":"assistant","usage":#{Jason.encode!(@usage)}}}\n)
    ])

    assert {:ok, [%Call{}], position, 5} = Pi.read(path, nil)
    assert Pi.read(path, position) == {:ok, [], position}
  end

  test "counts missing cache counts as zero", %{path: path} do
    File.write!(path, reply("a", 10, %{"usage" => %{"input" => 1, "output" => 2}}))

    assert {:ok, [%Call{input: 1, output: 2, cache_read: 0, cache_write: 0}], _} =
             Pi.read(path, nil)
  end

  test "gives old calls the same ids again after the file is rewritten", %{path: path} do
    File.write!(path, [reply("a", 10), reply("b", 20)])
    assert {:ok, [_, old], position} = Pi.read(path, nil)

    File.write!(path, reply("b", 20))
    assert {:ok, [^old], position} = Pi.read(path, position)
    File.write!(path, reply("c", 30), [:append])
    assert {:ok, [%Call{} = call], _} = Pi.read(path, position)
    assert call.at == at(30)
  end

  test "finds the sessions of subagents too", %{tmp_dir: root} do
    files =
      for name <- ["--x--/s.jsonl", "--x--/s/r/run-0/session.jsonl"], do: Path.join(root, name)

    for file <- files do
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "")
    end

    assert Pi.files(root) == Enum.sort(files)
  end
end
