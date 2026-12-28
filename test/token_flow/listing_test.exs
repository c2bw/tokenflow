defmodule TokenFlow.ListingTest do
  use ExUnit.Case, async: true

  alias TokenFlow.Listing

  @moduletag :tmp_dir
  @day 86_400

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "r[o]*t")
    File.mkdir_p!(root)
    %{root: root, now: System.os_time(:second)}
  end

  defp file(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "")
    path
  end

  # Also its folders, up to the root.
  defp age(root, path, days) do
    time = System.os_time(:second) - days * @day

    path
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take_while(&(&1 != root))
    |> Enum.each(&File.touch!(&1, time))
  end

  test "a full look has all files of the last 31 days, a quick one those of two", context do
    %{root: root, now: now} = context

    [new, week, _old, _text] =
      for n <- ~w(p/new.jsonl q/week.jsonl r/old.jsonl p/x.txt), do: file(root, n)

    age(root, week, 7)
    age(root, Path.join(root, "r/old.jsonl"), 32)

    assert {files, listing} = Listing.full(root, now)
    assert files == [new, week]
    # What is no session is met once.
    assert {[^new], listing} = Listing.quick(listing)
    assert {[^new], ^listing} = Listing.quick(listing)
  end

  test "a quick look finds what is new, wherever a session can begin", %{root: root, now: now} do
    for name <- ~w(quiet/old.jsonl quiet/sub/deep/old.jsonl busy/a/s.jsonl), do: file(root, name)

    for name <- ~w(quiet/old.jsonl quiet/sub/deep/old.jsonl),
        do: age(root, Path.join(root, name), 5)

    {_, listing} = Listing.full(root, now)

    new =
      for name <-
            ~w(top.jsonl quiet/new.jsonl project/new.jsonl busy/a/b/c/new.jsonl busy/a/t.jsonl),
          do: file(root, name)

    assert {files, listing} = Listing.quick(listing)
    assert files == Enum.sort([Path.join(root, "busy/a/s.jsonl") | new])

    # Also below a folder that a quick look found.
    more = file(root, "project/s/run/more.jsonl")
    assert {files, listing} = Listing.quick(listing)
    assert more in files

    # This folder was quiet for days, so it waits for a full look.
    late = file(root, "quiet/sub/deep/late.jsonl")
    assert {^files, _} = Listing.quick(listing)
    assert {files, _} = Listing.full(root, now)
    assert late in files
  end

  test "the first import also takes files of the last year", %{root: root, now: now} do
    [month, year, older] =
      for {name, days} <- [{"a/month.jsonl", 40}, {"a/year.jsonl", 364}, {"a/older.jsonl", 370}] do
        path = file(root, name)
        age(root, path, days)
        path
      end

    assert {[], _} = Listing.full(root, now)
    assert {files, _} = Listing.full(root, now, true)
    assert files == [month, year]
    refute older in files
  end

  test "links are not followed, and a missing root has no files", %{root: root, now: now} do
    path = file(root, "p/s.jsonl")
    {_, listing} = Listing.full(root, now)
    File.ln_s!(root, Path.join(root, "p/loop"))
    File.ln_s!("s.jsonl", Path.join(root, "p/again.jsonl"))
    assert {[^path], listing} = Listing.quick(listing)
    assert {[^path], ^listing} = Listing.quick(listing)

    File.rm_rf!(root)
    assert {[], listing} = Listing.full(root, now)
    path = file(root, "p/s.jsonl")
    assert {[^path], _} = Listing.quick(listing)
  end
end
