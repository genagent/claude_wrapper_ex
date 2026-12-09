defmodule ClaudeWrapper.HistoryFollowTest do
  # Ported from the Rust crate's src/history/follow.rs tests.
  use ExUnit.Case, async: true

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.Position

  setup do
    dir = Path.join(System.tmp_dir!(), "history-follow-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{path: Path.join(dir, "session.jsonl")}
  end

  defp record(uuid), do: ~s({"type":"user","uuid":"#{uuid}","message":{}}\n)

  defp uuids(entries), do: Enum.map(entries, fn {:user, %{uuid: u}} -> u end)

  # Read, expecting an append; return the uuids and the next position.
  defp appended(path, position) do
    assert {:ok, {:appended, entries, next}} = History.read_from(path, position)
    {uuids(entries), next}
  end

  defp chunk(path, position, max_bytes) do
    assert {:ok, {:appended, records, next}} =
             History.read_chunk(path, position, max_bytes: max_bytes)

    {Enum.map(records, & &1.offset), next}
  end

  describe "read_from/2" do
    test "continues from the saved position", %{path: path} do
      File.write!(path, record("a"))
      assert {["a"], pos} = appended(path, %Position{})
      assert {[], ^pos} = appended(path, pos)
      File.write!(path, record("b"), [:append])
      assert {["b"], _} = appended(path, pos)
    end

    test "leaves an incomplete last line for the next read", %{path: path} do
      {head, tail} = String.split_at(record("b"), 10)
      File.write!(path, record("a") <> head)
      assert {["a"], pos} = appended(path, %Position{})
      File.write!(path, tail, [:append])
      assert {["b"], _} = appended(path, pos)
    end

    test "a complete record without its newline is incomplete", %{path: path} do
      File.write!(path, String.trim_trailing(record("a")))
      assert {[], %Position{offset: 0}} = appended(path, %Position{})
    end

    test "skips blank and malformed lines", %{path: path} do
      File.write!(path, "\n{not json\n[1]\n" <> record("a"))
      assert {["a"], _} = appended(path, %Position{})
    end

    test "keeps a record with an invalid byte", %{path: path} do
      File.write!(path, ~s({"type":"user","uuid":"a","message":{"content":"x\xFFy"}}\n))
      assert {["a"], _} = appended(path, %Position{})
    end

    test "reports a truncated file", %{path: path} do
      File.write!(path, record("a") <> record("b"))
      {_, pos} = appended(path, %Position{})
      File.write!(path, record("a"))
      assert {:ok, :truncated} = History.read_from(path, pos)
    end

    test "reports a replaced file of any sufficient length", %{path: path} do
      File.write!(path, record("a"))
      {_, pos} = appended(path, %Position{})

      for replacement <- [record("z"), record("z") <> record("b")] do
        File.write!(path, replacement)
        assert {:ok, :replaced} = History.read_from(path, pos)
      end
    end

    test "a missing file is an error", %{path: path} do
      assert {:error, %ClaudeWrapper.Error{kind: :io}} = Position.at_offset(path, 0)
      assert {:error, %ClaudeWrapper.Error{kind: :io}} = Position.before_end(path, 0)
      assert {:error, %ClaudeWrapper.Error{kind: :io}} = History.read_from(path, %Position{})
    end
  end

  describe "Position" do
    test "starts at the first record from an offset", %{path: path} do
      File.write!(path, record("a") <> record("b") <> record("c"))
      len = byte_size(record("a"))

      for {offset, expected} <- [
            {0, ["a", "b", "c"]},
            {1, ["b", "c"]},
            {len - 1, ["b", "c"]},
            {len, ["b", "c"]},
            {len + 1, ["c"]},
            {3 * len - 1, []},
            {3 * len, []}
          ] do
        {:ok, pos} = Position.at_offset(path, offset)
        assert {^expected, next} = appended(path, pos), "at #{offset}"
        assert Position.offset(next) == 3 * len

        {:ok, pos} = Position.before_end(path, 3 * len - offset)
        assert {^expected, _} = appended(path, pos), "before end at #{offset}"
      end

      assert {:ok, %Position{offset: 0, checksum: 0}} = Position.before_end(path, 3 * len + 1)
    end

    test "an offset inside an incomplete record skips all of it", %{path: path} do
      {head, tail} = String.split_at(record("b"), 20)

      for bytes <- [0, 5] do
        File.write!(path, record("a") <> head)
        {:ok, pos} = Position.before_end(path, bytes)
        assert {[], pos} = appended(path, pos)
        File.write!(path, record("a") <> head <> tail <> record("c"))
        assert {["c"], _} = appended(path, pos)
      end
    end

    test "an offset past the end is reported by the next read", %{path: path} do
      File.write!(path, record("a"))
      {:ok, pos} = Position.at_offset(path, 60)
      assert {:ok, :truncated} = History.read_from(path, pos)
      File.write!(path, record("b"), [:append])
      assert {:ok, :replaced} = History.read_from(path, pos)
    end

    # Positions are saved, so the encoding and checksum must not change.
    # Same value as the Rust crate's test.
    test "the saved form is stable", %{path: path} do
      File.write!(path, "\n")
      {[], pos} = appended(path, %Position{})
      json = Jason.encode!(pos)
      assert Jason.decode!(json) == %{"offset" => 1, "checksum" => 252_472_541}
      assert {:ok, ^pos} = json |> Jason.decode!() |> Position.from_map()
    end
  end

  describe "read_chunk/3" do
    test "counts both bytes of CRLF when limiting a chunk and resuming", %{path: path} do
      first = String.replace_suffix(record("a"), "\n", "\r\n")
      both = first <> record("b")
      File.write!(path, both)
      second = byte_size(first)

      assert {[0], pos} = chunk(path, %Position{}, byte_size(both) - 1)
      assert Position.offset(pos) == second
      assert {[^second], done} = chunk(path, pos, 0)
      assert {[0, ^second], ^done} = chunk(path, %Position{}, byte_size(both))
      assert Position.offset(done) == byte_size(both)
      assert {[], ^done} = appended(path, done)

      File.write!(path, String.replace_suffix(record("c"), "\n", "\r"), [:append])
      assert {[], ^done} = appended(path, done)
      File.write!(path, "\n", [:append])
      assert {["c"], final} = appended(path, done)
      assert Position.offset(final) == File.stat!(path).size
      assert {[], ^final} = appended(path, final)
    end

    test "counts CRLF in skipped records and malformed lines", %{path: path} do
      first = String.replace_suffix(record("a"), "\n", "\r\n")
      skipped = first <> "\r\ninvalid\r\n"
      File.write!(path, skipped <> record("b"))
      second = byte_size(skipped)

      for start <- [1, byte_size(first) - 1, byte_size(first)] do
        {:ok, pos} = Position.at_offset(path, start)
        assert {[^second], done} = chunk(path, pos, 1)
        assert Position.offset(done) == File.stat!(path).size
      end
    end

    test "a limited read continues after its last record", %{path: path} do
      File.write!(path, record("a") <> record("b") <> record("c"))
      len = byte_size(record("a"))

      for {max, expected} <- [
            {0, [[0], [len], [2 * len]]},
            {2 * len - 1, [[0], [len], [2 * len]]},
            {2 * len, [[0, len], [2 * len]]},
            {nil, [[0, len, 2 * len]]}
          ] do
        pos =
          Enum.reduce(expected, %Position{}, fn offsets, pos ->
            assert {^offsets, next} = chunk(path, pos, max)
            assert Position.offset(next) == List.last(offsets) + len
            next
          end)

        assert {[], _} = chunk(path, pos, max)
      end
    end

    test "a limited read passes skipped lines to reach a record", %{path: path} do
      skipped = "\n{not json\n"
      File.write!(path, record("a") <> skipped <> record("b"))
      second = byte_size(record("a") <> skipped)
      {:ok, pos} = Position.at_offset(path, 1)
      assert {[^second], _} = chunk(path, pos, 1)
    end
  end

  describe "follow/2" do
    test "streams appended records and stops with :until", %{path: path} do
      File.write!(path, record("old"))

      task =
        Task.async(fn ->
          path
          |> History.follow(interval: 10, until: &match?({:user, %{uuid: "stop"}}, &1))
          |> Enum.to_list()
        end)

      Process.sleep(50)
      File.write!(path, record("a"), [:append])
      File.write!(path, record("stop") <> record("after"), [:append])
      assert uuids(Task.await(task)) == ["a", "stop"]
    end

    test "from: :start and idle_timeout", %{path: path} do
      File.write!(path, record("a") <> record("b"))

      entries =
        path |> History.follow(from: :start, interval: 10, idle_timeout: 30) |> Enum.to_list()

      assert uuids(entries) == ["a", "b"]
    end

    test "a saved position resumes", %{path: path} do
      File.write!(path, record("a"))
      {_, pos} = appended(path, %Position{})
      File.write!(path, record("b"), [:append])

      entries =
        path |> History.follow(from: pos, interval: 10, idle_timeout: 30) |> Enum.to_list()

      assert uuids(entries) == ["b"]
    end

    test "on_reset: :emit reports a replaced file and reads it again", %{path: path} do
      File.write!(path, record("a"))
      {_, pos} = appended(path, %Position{})
      File.write!(path, record("z") <> record("y"))

      items =
        path
        |> History.follow(from: pos, interval: 10, idle_timeout: 30, on_reset: :emit)
        |> Enum.to_list()

      assert [{:reset, :replaced} | entries] = items
      assert uuids(entries) == ["z", "y"]
    end

    test "on_reset: :halt ends the stream", %{path: path} do
      File.write!(path, record("a") <> record("b"))
      {_, pos} = appended(path, %Position{})
      File.write!(path, "")
      assert [] == path |> History.follow(from: pos, on_reset: :halt) |> Enum.to_list()
    end

    test "raises when the file is missing", %{path: path} do
      assert_raise ClaudeWrapper.Error, fn -> path |> History.follow() |> Enum.take(1) end
    end
  end
end
