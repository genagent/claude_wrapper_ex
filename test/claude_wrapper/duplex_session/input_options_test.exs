defmodule ClaudeWrapper.DuplexSession.InputOptionsTest do
  @moduledoc "Input and result sequences observed with Claude Code 2.1.346 (#382)."
  use ExUnit.Case, async: true

  alias ClaudeWrapper.{Config, DuplexSession, Error, Result}

  defmodule Wire do
    @moduledoc false
    @behaviour ClaudeWrapper.DuplexSession.Adapter

    @impl true
    def open(opts), do: {:ok, Keyword.fetch!(opts, :test)}

    @impl true
    def command(test, data) do
      send(test, {:stdin, IO.iodata_to_binary(data)})
      :ok
    end

    @impl true
    def close(_), do: :ok
  end

  setup do
    {:ok, pid} =
      DuplexSession.start_link(
        config: Config.new(binary: "unused"),
        adapter: Wire,
        adapter_opts: [test: self()]
      )

    :ok = DuplexSession.subscribe(pid, tag_turns: true)
    %{pid: pid}
  end

  defp input do
    assert_receive {:stdin, line}
    Jason.decode!(line)
  end

  defp emit(pid, frames) do
    chunk = Enum.map_join(List.wrap(frames), fn frame -> Jason.encode!(frame) <> "\n" end)
    send(pid, {self(), {:data, chunk}})
    :sys.get_state(pid)
  end

  defp init_frame(version) do
    %{type: "system", subtype: "init", session_id: "fixture", claude_code_version: version}
  end

  defp result(text, turns, ids \\ nil) do
    frame = %{type: "result", subtype: "success", result: text, num_turns: turns, is_error: false}
    if ids, do: Map.put(frame, :user_message_uuids, ids), else: frame
  end

  defp running(pid) do
    {:ok, ref} = DuplexSession.send_async(pid, "run tool")
    %{"uuid" => uuid} = input()

    emit(pid, [
      init_frame("2.1.346"),
      %{type: "assistant", message: %{content: [%{type: "tool_use"}]}}
    ])

    assert_received {:claude, ^ref, {:system_init, _}}
    assert_received {:claude, ^ref, {:assistant, _}}
    {ref, uuid}
  end

  test "plain stdin is unchanged and busy sends without priority never reach the CLI", %{pid: pid} do
    {:ok, _} = DuplexSession.send_async(pid, "hello", 10_000)
    assert_receive {:stdin, line}
    %{"uuid" => uuid} = Jason.decode!(line)

    original = %{
      type: "user",
      uuid: uuid,
      message: %{role: "user", content: "hello"},
      parent_tool_use_id: nil
    }

    assert line == Jason.encode!(original) <> "\n"
    assert {:error, %Error{kind: :turn_in_flight}} = DuplexSession.send(pid, "busy")
    assert {:error, %Error{kind: :turn_in_flight}} = DuplexSession.send_async(pid, "busy")
    refute_received {:stdin, _}
  end

  for {priority, first_text, count} <- [{:later, "first done", 4}, {:now, "", 2}] do
    test "#{priority} gives each turn its own frames and successful outcome", %{pid: pid} do
      priority = unquote(priority)
      text = unquote(first_text)
      {first, id} = running(pid)
      assert {:ok, second} = DuplexSession.send_async(pid, "second", priority: priority)
      assert second != first
      %{"priority" => wire, "uuid" => next_id} = input()
      assert wire == Atom.to_string(priority)

      assert {:error, %Error{kind: :turn_in_flight}} =
               DuplexSession.send_async(pid, "third", priority: :later)

      refute_received {:stdin, _}

      emit(pid, [
        %{type: "user", message: %{content: [%{type: "tool_result"}]}},
        result(text, unquote(count), [id]),
        init_frame("2.1.346"),
        %{type: "assistant", message: %{content: "second done"}},
        result("second done", 1, [next_id])
      ])

      assert_received {:claude, ^first, {:user, _}}

      assert_received {:claude, ^first,
                       {:result, %Result{result: ^text, num_turns: unquote(count)} = old}}

      assert_received {:duplex_turn, ^first, {:ok, ^old}}
      assert_received {:claude, ^second, {:system_init, _}}
      assert_received {:claude, ^second, {:assistant, _}}
      assert_received {:claude, ^second, {:result, %Result{result: "second done"} = new}}
      assert_received {:duplex_turn, ^second, {:ok, ^new}}
    end
  end

  test "synchronous priority waits for its own unmarked result", %{pid: pid} do
    {first, _} = running(pid)

    task =
      Task.async(fn -> DuplexSession.send(pid, "second", priority: :later, timeout: 2000) end)

    assert %{"priority" => "later"} = input()
    emit(pid, [result("first", 4), result("second", 1)])
    assert_received {:duplex_turn, ^first, {:ok, %Result{result: "first"}}}
    assert {:ok, %Result{result: "second"}} = Task.await(task)
  end

  test "idle priorities all start real turns even before the version is known", %{pid: pid} do
    for priority <- [:next, :later, :now] do
      {:ok, ref} = DuplexSession.send_async(pid, "go", priority: priority)
      assert input()["priority"] == Atom.to_string(priority)
      emit(pid, result("done", 1))
      assert_received {:duplex_turn, ^ref, {:ok, _}}
    end
  end

  test "busy next and shouldQuery false join the turn, including UUID-marked echoes", %{pid: pid} do
    {ref, uuid} = running(pid)
    assert :ok = DuplexSession.inject(pid, "note")
    assert %{"priority" => "next"} = note = input()
    assert :ok = DuplexSession.send_async(pid, "async", priority: :next)
    assert %{"priority" => "next"} = input()
    assert :ok = DuplexSession.send(pid, "sync", priority: :next)
    assert %{"priority" => "next"} = input()
    assert :ok = DuplexSession.inject(pid, "context", should_query: false)
    assert %{"shouldQuery" => false} = context = input()
    refute Map.has_key?(context, "priority")

    emit(pid, [
      note,
      Map.put(context, "user_message_uuid", context["uuid"]),
      result("done", 2, [uuid, note["uuid"], context["uuid"]])
    ])

    assert_received {:claude, ^ref, {:user, ^note}}
    assert_received {:claude, ^ref, {:user, %{"shouldQuery" => false}}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "done"}}}
    refute_received {:duplex_turn, _, _}
    assert {:ok, _} = DuplexSession.send_async(pid, "another")
  end

  test "idle init, echo and unmarked zero-turn ack never claim the following ref", %{pid: pid} do
    assert :ok = DuplexSession.inject(pid, "remember")
    assert %{"shouldQuery" => false} = note = input()
    {:ok, ref} = DuplexSession.send_async(pid, "recall")
    prompt = input()
    emit(pid, [init_frame("2.1.346"), note, result("", 0)])
    assert_received {:claude, nil, {:system_init, _}}
    assert_received {:claude, nil, {:user, ^note}}
    assert_received {:claude, nil, {:injection_result, %Result{num_turns: 0}}}
    refute_received {:duplex_turn, _, _}
    emit(pid, [note, init_frame("2.1.346"), prompt, result("remembered", 1)])
    assert_received {:claude, nil, {:user, ^note}}
    assert_received {:claude, ^ref, {:system_init, _}}
    assert_received {:claude, ^ref, {:user, ^prompt}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "remembered"}}}
  end

  test "queued echoes cannot leak into the active turn or carry joined inputs across turns", %{
    pid: pid
  } do
    {active, _} = running(pid)
    :ok = DuplexSession.inject(pid, "note")
    joined = input()
    {:ok, next} = DuplexSession.send_async(pid, "later", priority: :later)
    queued = input()
    emit(pid, [queued, joined, result("first", 1), joined, queued, result("second", 1)])
    assert_received {:claude, nil, {:user, ^queued}}
    assert_received {:claude, ^active, {:user, ^joined}}
    assert_received {:claude, nil, {:user, ^joined}}
    assert_received {:claude, ^next, {:user, ^queued}}
    refute_received {:claude, _, {:user, _}}
  end

  test "two idle acknowledgements leave an immediately following turn intact", %{pid: pid} do
    :ok = DuplexSession.inject(pid, "one")
    %{"uuid" => first} = input()
    :ok = DuplexSession.inject(pid, "two")
    second = input()
    {:ok, ref} = DuplexSession.send_async(pid, "recall")
    prompt = input()
    emit(pid, [result("", 0, [first]), second, prompt, result("", 0), result("done", 1)])
    assert_received {:claude, nil, {:injection_result, _}}
    assert_received {:claude, nil, {:user, ^second}}
    assert_received {:claude, ^ref, {:user, ^prompt}}
    assert_received {:claude, nil, {:injection_result, _}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "done"}}}
  end

  test "plain subscribers see a distinct acknowledgement only for outstanding injections", %{
    pid: pid
  } do
    :ok = DuplexSession.unsubscribe(pid)
    :ok = DuplexSession.subscribe(pid)
    :ok = DuplexSession.inject(pid, "note")
    %{"uuid" => id} = input()
    emit(pid, result("", 0, [id]))
    assert_received {:claude, {:injection_result, %Result{result: ""}}}
    refute_received {:claude, _}
    {:ok, ref} = DuplexSession.send_async(pid, "normal")
    emit(pid, result("", 0))
    assert_received {:duplex_turn, ^ref, {:ok, _}}
  end

  test "old versions reject new fields before writing unless forced", %{pid: pid} do
    emit(pid, init_frame("2.1.99"))
    error = {:error, {:unsupported_cli_version, "2.1.99", "2.1.346"}}
    assert ^error = DuplexSession.inject(pid, "note")
    assert ^error = DuplexSession.send(pid, "go", priority: :later)
    assert ^error = DuplexSession.send_async(pid, "go", priority: :now)
    refute_received {:stdin, _}
    assert :ok = DuplexSession.inject(pid, "note", force: true)
    assert %{"shouldQuery" => false} = input()
    emit(pid, result("", 0))
    assert {:ok, _} = DuplexSession.send_async(pid, "plain")
    refute Map.has_key?(input(), "priority")
    assert {:ok, _} = DuplexSession.send_async(pid, "go", priority: :later, force: true)
    assert %{"priority" => "later"} = input()
  end

  test "a queued timeout cannot interrupt its predecessor", %{pid: pid} do
    {ref, _} = running(pid)
    {:ok, waiting} = DuplexSession.send_async(pid, "queued", priority: :later, timeout: 0)
    assert %{"priority" => "later"} = input()
    assert_receive {:duplex_turn, ^waiting, {:error, %Error{kind: :timeout}}}
    refute_received {:stdin, _}
    emit(pid, result("done", 1))
    assert_received {:duplex_turn, ^ref, {:ok, _}}
    assert %{"request" => %{"subtype" => "interrupt"}} = input()
    emit(pid, result("", 1))
    assert_received {:claude, nil, {:result, _}}
    refute_received {:duplex_turn, ^waiting, _}
  end

  test "transport exit settles both outstanding calls", %{pid: pid} do
    {first, _} = running(pid)
    {:ok, second} = DuplexSession.send_async(pid, "queued", priority: :later)
    send(pid, {self(), {:exit_status, 1}})
    assert_receive {:duplex_turn, ^first, {:error, %Error{}}}
    assert_receive {:duplex_turn, ^second, {:error, %Error{}}}
  end
end
