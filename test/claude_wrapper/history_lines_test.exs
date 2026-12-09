defmodule ClaudeWrapper.HistoryLinesTest do
  # Ported from the Rust crate's `TranscriptLines` tests in
  # src/history/follow.rs.
  use ExUnit.Case, async: true

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.{Entry, Line}

  setup do
    dir = Path.join(System.tmp_dir!(), "history-lines-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "session.jsonl")}
  end

  defp record(uuid), do: ~s({"type":"user","uuid":"#{uuid}","message":{}}\n)

  defp read(path, opts) do
    path |> History.lines(opts) |> Enum.map(&{&1.offset, &1.bytes})
  end

  test "lines are given as written from any place", %{path: path} do
    text = record("a") <> "not json\r\n\n" <> record("b")
    File.write!(path, text)
    size = byte_size(text)

    {all, ^size} =
      text
      |> String.split(~r/(?<=\n)/, trim: true)
      |> Enum.map_reduce(0, fn line, offset -> {{offset, line}, offset + byte_size(line)} end)

    assert length(all) == 4

    for offset <- 0..size do
      expected = Enum.filter(all, fn {start, _} -> start >= offset end)
      assert read(path, from: offset) == expected, "from #{offset}"
      assert read(path, from: {:before_end, size - offset}) == expected, "from #{offset}"
    end

    assert read(path, from: {:before_end, size + 1}) == all

    assert_raise ClaudeWrapper.Error, fn -> read(path, from: size + 1) end

    assert %ClaudeWrapper.Error{kind: :io, reason: :eof} =
             catch_error(read(path, from: size + 1))
  end

  test "an incomplete line is given when its end is written", %{path: path} do
    a = record("a")
    start = byte_size(a)
    {b, c} = {record("b"), record("c")}
    File.write!(path, a <> binary_part(b, 0, 20))

    assert read(path, from: start) == []
    assert read(path, from: {:before_end, 5}) == []

    File.write!(path, binary_part(b, 20, byte_size(b) - 20) <> c, [:append])
    assert [{^start, ^b}, {second, ^c}] = read(path, from: start)
    # From inside the line that was incomplete, the next one is found.
    assert read(path, from: start + 20) == [{second, c}]
  end

  test "a long line is cut and passed over", %{path: path} do
    text = "ab\n" <> String.duplicate("x", 100_000) <> "\ncdefg\n"
    File.write!(path, text)
    last = byte_size(text) - 6

    assert read(path, max_line_bytes: 5) == [{0, "ab\n"}, {3, "xxxxx"}, {last, "cdefg"}]
    # From inside the long line, as where the cut line ends, the next one
    # is found.
    assert read(path, from: 3 + 5) == [{last, "cdefg\n"}]
  end

  test "a line up to the limit, counting its line end, is given whole", %{path: path} do
    File.write!(path, "abcd\nabcde\nab")
    assert read(path, max_line_bytes: 5) == [{0, "abcd\n"}, {5, "abcde"}]
    assert read(path, max_line_bytes: 6) == [{0, "abcd\n"}, {5, "abcde\n"}]
    # A cut line is given without waiting for its end.
    assert read(path, max_line_bytes: 2) == [{0, "ab"}, {5, "ab"}, {11, "ab"}]
    assert read(path, max_line_bytes: 0) == [{0, "a"}, {5, "a"}, {11, "a"}]
  end

  test "an invalid byte does not lose the line", %{path: path} do
    bytes = ~s({"type":"user","message":{"content":"a) <> <<0xFF>> <> ~s(b"}}\n)
    File.write!(path, bytes)
    assert [%Line{offset: 0, bytes: ^bytes} = line] = Enum.to_list(History.lines(path))
    assert {:ok, entry} = Line.entry(line)
    assert Entry.text(entry) == "a�b"
  end

  test "a line that is not JSON has no entry", %{path: path} do
    File.write!(path, "not json\n\n")
    assert [:error, :error] = path |> History.lines() |> Enum.map(&Line.entry/1)
  end

  test "lines are read lazily, one chunk at a time", %{path: path} do
    File.write!(path, String.duplicate(record("a"), 10_000))
    assert [%Line{offset: 0}, %Line{offset: offset}] = path |> History.lines() |> Enum.take(2)
    assert offset == byte_size(record("a"))
  end

  test "a missing file raises an io error", %{path: path} do
    assert %ClaudeWrapper.Error{kind: :io, reason: :enoent} =
             catch_error(path |> History.lines() |> Enum.to_list())
  end
end
