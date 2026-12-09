defmodule ClaudeWrapper.HistoryEntryTest do
  # Ported from the Rust crate's tests/transcripts.rs and the tests in
  # src/history/record.rs.
  #
  # test/fixtures/transcripts holds one sample transcript per CLI version,
  # copied from the Rust crate: `<version>.jsonl` has records with the
  # structure that version writes, and `<version>.expected.txt` what the
  # typed accessors report, one line per record, in the Rust crate's
  # format. All content is synthetic. To add a version, add it to the Rust
  # crate first and copy both files here.
  use ExUnit.Case, async: true

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.{Entry, Line}

  doctest ClaudeWrapper.History.Entry
  doctest ClaudeWrapper.History.Line

  @fixtures Path.expand("../fixtures/transcripts", __DIR__)

  defp versions do
    @fixtures
    |> File.ls!()
    |> Enum.flat_map(fn name ->
      if String.ends_with?(name, ".jsonl"), do: [Path.basename(name, ".jsonl")], else: []
    end)
    |> Enum.sort()
  end

  defp fixture(version), do: Path.join(@fixtures, version <> ".jsonl")

  defp read(version) do
    assert {:ok, {:appended, entries, _}} = History.read_from(fixture(version))
    entries
  end

  defp entry(line) do
    assert {:ok, entry} = History.parse_line(line)
    entry
  end

  # -- the Rust crate's `describe`, in its Debug format ---------------

  defp describe(entry) do
    [
      kind(entry),
      part(Entry.cwd(entry), &"in #{&1}"),
      part(Entry.prompt_origin(entry), &"from #{origin(&1)}"),
      Enum.map(Entry.tool_calls(entry), &"call #{&1.id} #{&1.name} #{Jason.encode!(&1.input)}"),
      Enum.map(Entry.tool_results(entry), &tool_result/1),
      part(Entry.turn_end(entry), &turn_end/1),
      part(Entry.interruption(entry), &interruption/1),
      part(Entry.message_id(entry), &"message #{&1}"),
      part(Entry.stop_reason(entry), &"stop #{&1}"),
      part(Entry.queued_mode(entry), &"queued #{&1}"),
      part(Entry.compact_summary?(entry), fn true -> "summary" end),
      content(entry)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" | ")
  end

  defp part(value, _describe) when value in [nil, false], do: nil
  defp part(value, describe), do: describe.(value)

  defp tool_result(r) do
    status = if r.is_error, do: "error", else: "result"
    "#{status} #{r.tool_use_id} #{debug(Entry.tool_result_text(r))}"
  end

  defp kind({:other, type, _raw}), do: type
  defp kind({role, _fields}), do: Atom.to_string(role)

  defp origin({:other, name}), do: "Other(#{debug(name)})"
  defp origin(origin), do: Macro.camelize(Atom.to_string(origin))

  defp turn_end({:stopped, reason, id}),
    do: "Stopped { reason: #{debug(reason)}, message_id: #{option(id)} }"

  defp turn_end({:failed, error}), do: "Failed { error: #{option(error)} }"
  defp turn_end(:tool_result), do: "ToolResult"
  defp turn_end({:timed, ms}), do: "Timed { duration_ms: #{option(ms)} }"

  defp interruption(%{during_tool_use: during, by_shutdown: shutdown}),
    do: "Interruption { during_tool_use: #{during}, by_shutdown: #{shutdown} }"

  defp content(entry) do
    case Enum.map(Entry.content(entry), &block/1) do
      [] -> nil
      blocks -> "content " <> Enum.join(blocks, ", ")
    end
  end

  defp block({:text, text}), do: debug(text)
  defp block({:tool_call, %{id: id}}) when is_binary(id), do: "call #{id}"
  defp block({:tool_result, %{tool_use_id: id}}) when is_binary(id), do: "result #{id}"
  defp block({:other, block}), do: Jason.encode!(block["type"])

  defp option(nil), do: "None"
  defp option(value) when is_binary(value), do: "Some(#{debug(value)})"
  defp option(value), do: "Some(#{value})"

  # Rust's Debug for a string.
  defp debug(string) do
    escaped =
      string
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    ~s("#{escaped}")
  end

  # -- fixtures --------------------------------------------------------

  test "there is a sample transcript for each version the Rust crate tests" do
    assert versions() == ["2.1.220", "2.1.321"]
  end

  test "every record reads as expected" do
    for version <- versions() do
      expected = @fixtures |> Path.join(version <> ".expected.txt") |> File.read!()
      actual = version |> read() |> Enum.map(&describe/1)

      assert actual == String.split(expected, "\n", trim: true),
             "#{version} reads as:\n#{Enum.join(actual, "\n")}"
    end
  end

  test "lines have the bytes and the entry of each record" do
    for version <- versions() do
      path = fixture(version)
      contents = File.read!(path)

      entries =
        for %Line{offset: offset, bytes: bytes} = line <- History.lines(path) do
          assert bytes == binary_part(contents, offset, byte_size(bytes))
          assert {:ok, entry} = Line.entry(line)
          entry
        end

      assert entries == read(version)
      assert Enum.any?(entries, &Entry.timestamp/1)
    end
  end

  test "fixtures record the version they are named for" do
    for version <- versions(), entry <- read(version) do
      assert Entry.field(entry, "version") in [nil, version]
    end
  end

  # -- single records --------------------------------------------------

  test "a prompt with the interruption text is not an interruption" do
    e =
      entry(
        ~s({"type":"user","promptSource":"typed","message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}})
      )

    assert Entry.interruption(e) == nil
    assert Entry.prompt_origin(e) == :human
  end

  test "an interruption by shutdown is marked" do
    e =
      entry(
        ~s({"type":"user","interruptedByShutdown":true,"message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}})
      )

    assert Entry.interruption(e) == %{during_tool_use: false, by_shutdown: true}
  end

  test "an automatic continuation is from the system" do
    for fields <- [
          ~s("origin":{"kind":"auto-continuation"}),
          ~s("turnOrigin":"auto_continuation")
        ] do
      e = entry(~s({"type":"user","promptSource":"sdk",#{fields},"message":{"content":"x"}}))
      assert Entry.prompt_origin(e) == :system
    end
  end

  test "an unknown origin keeps its name" do
    e = entry(~s({"type":"user","origin":{"kind":"new-kind"},"message":{"content":"x"}}))
    assert Entry.prompt_origin(e) == {:other, "new-kind"}
  end

  test "a prompt source without an origin gives one" do
    for {source, origin} <- [
          {"typed", :human},
          {"queued", :human},
          {"suggestion_accepted", :human},
          {"sdk", :sdk},
          {"system", :system},
          {"new", {:other, "new"}}
        ] do
      e = entry(~s({"type":"user","promptSource":"#{source}","message":{"content":"x"}}))
      assert Entry.prompt_origin(e) == origin
    end

    # `turnOrigin` alone, without a prompt source, is not a prompt.
    assert Entry.prompt_origin(entry(~s({"type":"user","turnOrigin":"human","message":{}}))) ==
             nil

    assert Entry.prompt_origin(entry(~s({"type":"assistant","origin":{"kind":"human"}}))) == nil
  end

  test "content has blocks without an id" do
    e =
      entry(
        ~s({"type":"assistant","message":{"content":[{"type":"text","text":"a"},{"type":"tool_use"},{"type":"tool_result","is_error":true},{"type":"text"},{"type":"text","text":"b"}]}})
      )

    assert Entry.content(e) == [
             {:text, "a"},
             {:tool_call, %{id: nil, name: nil, input: nil}},
             {:tool_result, %{tool_use_id: nil, content: nil, is_error: true}},
             {:other, %{"type" => "text"}},
             {:text, "b"}
           ]

    assert Entry.text(e) == "a\nb"
    assert Entry.tool_calls(e) == []
    assert {Entry.message_id(e), Entry.stop_reason(e)} == {nil, nil}
  end

  # No sample transcript has this record.
  test "a compaction summary is marked" do
    assert Entry.compact_summary?(
             entry(~s({"type":"user","isCompactSummary":true,"message":{"content":"x"}}))
           )

    refute Entry.compact_summary?(entry(~s({"type":"user","message":{"content":"x"}})))
  end

  test "a result without content has no text" do
    e =
      entry(~s({"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t"}]}}))

    assert [result] = Entry.tool_results(e)
    assert Entry.tool_result_text(result) == ""
    refute result.is_error
  end

  test "result text joins the text of each block" do
    content = [%{"type" => "text", "text" => "a"}, %{"type" => "image"}, %{"text" => "b"}]
    assert Entry.tool_result_text(%{content: content}) == "a\nb"
    assert Entry.tool_result_text(%{content: "s"}) == "s"
  end

  test "a tool call needs an id, a name and an input" do
    e =
      entry(
        ~s({"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash"},{"type":"tool_use","id":"t2","name":"Bash","input":null}]}})
      )

    assert Entry.tool_calls(e) == [%{id: "t2", name: "Bash", input: nil}]
    # Tool calls are read from assistant entries only, results from user ones.
    user =
      entry(
        ~s({"type":"user","message":{"content":[{"type":"tool_use","id":"t","name":"B","input":{}}]}})
      )

    assert Entry.tool_calls(user) == []
  end

  test "turn ends" do
    assert Entry.turn_end(entry(~s({"type":"assistant","message":{"stop_reason":"pause_turn"}}))) ==
             nil

    assert Entry.turn_end(entry(~s({"type":"assistant","message":{"stop_reason":"max_tokens"}}))) ==
             {:stopped, "max_tokens", nil}

    assert Entry.turn_end(entry(~s({"type":"assistant","isApiErrorMessage":true,"message":{}}))) ==
             {:failed, nil}

    assert Entry.turn_end(entry(~s({"type":"system","subtype":"turn_duration"}))) ==
             {:timed, nil}

    assert Entry.turn_end(entry(~s({"type":"system","subtype":"other","durationMs":1}))) == nil
    assert Entry.turn_end(entry(~s({"type":"user","toolEndsTurn":false,"message":{}}))) == nil
  end

  test "a queued prompt from an older version is a task notification only by its mode" do
    e = fn mode ->
      entry(
        ~s({"type":"attachment","attachment":{"type":"queued_command","prompt":"p","commandMode":"#{mode}"}})
      )
    end

    assert Entry.prompt_origin(e.("task-notification")) == :task_notification
    assert Entry.prompt_origin(e.("prompt")) == nil
    assert Entry.queued_mode(e.("prompt")) == "prompt"
    assert Entry.text(e.("prompt")) == "p"

    other = entry(~s({"type":"attachment","attachment":{"type":"file","prompt":"p"}}))
    assert {Entry.content(other), Entry.queued_mode(other)} == {[], nil}
  end

  test "field reads the rest of a user or assistant record, and all of any other" do
    user = entry(~s({"type":"user","uuid":"u","cwd":"/w","permissionMode":"default"}))
    assert {:user, %{rest: %{"permissionMode" => "default"} = rest}} = user
    assert Map.keys(rest) == ["permissionMode"]
    assert {Entry.field(user, "cwd"), Entry.cwd(user)} == {nil, "/w"}

    assistant = entry(~s({"type":"assistant","cwd":"/w","timestamp":"t"}))
    assert {Entry.field(assistant, "cwd"), Entry.cwd(assistant)} == {"/w", "/w"}
    assert Entry.timestamp(assistant) == "t"

    other = entry(~s({"type":"system","cwd":"/w","timestamp":"t"}))

    assert {Entry.field(other, "type"), Entry.cwd(other), Entry.timestamp(other)} ==
             {"system", "/w", "t"}
  end
end
