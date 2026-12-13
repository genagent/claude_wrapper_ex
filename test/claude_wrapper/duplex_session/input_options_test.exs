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

  setup context do
    {:ok, pid} =
      DuplexSession.start_link(
        config: Config.new(binary: "unused"),
        adapter: Wire,
        cancel_on_caller_exit: context[:cancel_on_caller_exit] || false,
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

  defp result(text, turns, [first | _] = ids) do
    %{
      type: "result",
      subtype: "success",
      result: text,
      num_turns: turns,
      is_error: false,
      user_message_uuid: first,
      user_message_uuids: ids
    }
  end

  defp interrupted(id, turns) do
    %{
      type: "result",
      subtype: "error_during_execution",
      num_turns: turns,
      is_error: true,
      user_message_uuid: id,
      user_message_uuids: [id]
    }
  end

  defp lifecycle(id), do: %{"type" => "command_lifecycle", "command_uuid" => id}

  defp injection_id do
    assert %{"shouldQuery" => false, "uuid" => id} = msg = input()
    refute Map.has_key?(msg, "priority")
    id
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

  test "synchronous priority waits for its own result", %{pid: pid} do
    {first, id} = running(pid)

    task =
      Task.async(fn -> DuplexSession.send(pid, "second", priority: :later, timeout: 2000) end)

    assert %{"priority" => "later", "uuid" => next} = input()
    emit(pid, [result("first", 4, [id]), result("second", 1, [next])])
    assert_received {:duplex_turn, ^first, {:ok, %Result{result: "first"}}}
    assert {:ok, %Result{result: "second"}} = Task.await(task)
  end

  test "idle priorities all start real turns even before the version is known", %{pid: pid} do
    for priority <- [:next, :later, :now] do
      {:ok, ref} = DuplexSession.send_async(pid, "go", priority: priority)
      msg = input()
      assert msg["priority"] == Atom.to_string(priority)
      emit(pid, result("done", 1, [msg["uuid"]]))
      assert_received {:duplex_turn, ^ref, {:ok, _}}
    end
  end

  test "now without a running tool preserves error_during_execution", %{pid: pid} do
    {:ok, first} = DuplexSession.send_async(pid, "write text")
    id = input()["uuid"]
    emit(pid, init_frame("2.1.346"))
    {:ok, second} = DuplexSession.send_async(pid, "instead", priority: :now)
    assert %{"priority" => "now", "uuid" => next} = input()
    emit(pid, [interrupted(id, 1), init_frame("2.1.346"), result("done", 1, [next])])
    assert_received {:claude, ^first, {:result, %Result{is_error: true} = old}}
    assert old.raw["subtype"] == "error_during_execution"
    refute Map.has_key?(old.raw, "result")
    assert_received {:duplex_turn, ^first, {:ok, ^old}}
    assert_received {:duplex_turn, ^second, {:ok, %Result{result: "done"}}}
  end

  test "busy inject and next always disable queries and can join a tool turn", %{pid: pid} do
    {ref, uuid} = running(pid)
    assert :ok = DuplexSession.inject(pid, "note")
    note = injection_id()
    assert :ok = DuplexSession.send_async(pid, "async", priority: :next)
    async_id = injection_id()
    assert :ok = DuplexSession.send(pid, "sync", priority: :next)
    sync_id = injection_id()
    assert :ok = DuplexSession.inject(pid, "context", should_query: false)
    context = injection_id()

    emit(pid, [
      lifecycle(note),
      %{type: "user", message: %{content: [%{type: "tool_result"}]}},
      result("done", 2, [uuid, note, async_id, sync_id, context])
    ])

    assert_received {:claude, nil, {:raw, %{"command_uuid" => ^note}}}
    assert_received {:claude, ^ref, {:user, _}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "done"}}}
    refute_received {:duplex_turn, _, _}
    {:ok, next} = DuplexSession.send_async(pid, "another")
    emit(pid, init_frame("2.1.346"))
    assert_received {:claude, ^next, {:system_init, _}}
  end

  test "a busy injection can be acknowledged separately before a queued turn", %{pid: pid} do
    {:ok, first} = DuplexSession.send_async(pid, "write text")
    id = input()["uuid"]
    emit(pid, init_frame("2.1.346"))
    {:ok, second} = DuplexSession.send_async(pid, "later", priority: :later)
    next = input()["uuid"]
    :ok = DuplexSession.inject(pid, "remember")
    note = injection_id()

    emit(pid, [
      lifecycle(next),
      lifecycle(note),
      result("first", 1, [id]),
      lifecycle(id),
      init_frame("2.1.346"),
      result("", 0, [note]),
      lifecycle(note),
      init_frame("2.1.346"),
      %{type: "stream_event"},
      result("second", 1, [next])
    ])

    assert_received {:claude, ^second, {:raw, %{"command_uuid" => ^next}}}
    assert_received {:claude, nil, {:raw, %{"command_uuid" => ^note}}}
    assert_received {:duplex_turn, ^first, {:ok, %Result{result: "first"}}}
    assert_received {:claude, ^first, {:raw, %{"command_uuid" => ^id}}}
    assert_received {:claude, nil, {:system_init, _}}
    assert_received {:claude, nil, {:injection_result, %Result{num_turns: 0}}}
    assert_received {:claude, nil, {:raw, %{"command_uuid" => ^note}}}
    assert_received {:claude, ^second, {:system_init, _}}
    assert_received {:claude, ^second, {:stream_event, _}}
    assert_received {:duplex_turn, ^second, {:ok, %Result{result: "second"}}}
    refute_received {:claude, _, {:unsolicited_result, _}}
  end

  test "only missing input IDs carry over when a plain send follows immediately", %{pid: pid} do
    {first, id} = running(pid)
    :ok = DuplexSession.inject(pid, "during tool")
    joined = injection_id()
    :ok = DuplexSession.inject(pid, "during text")
    separate = injection_id()
    emit(pid, result("done", 2, [id, joined]))
    assert_received {:duplex_turn, ^first, {:ok, _}}
    {:ok, second} = DuplexSession.send_async(pid, "recall")
    next = input()["uuid"]

    emit(pid, [
      init_frame("2.1.346"),
      result("", 0, [separate]),
      init_frame("2.1.346"),
      result("answer", 1, [next])
    ])

    assert_received {:claude, nil, {:system_init, _}}
    assert_received {:claude, nil, {:injection_result, _}}
    assert_received {:claude, ^second, {:system_init, _}}
    assert_received {:duplex_turn, ^second, {:ok, %Result{result: "answer"}}}
  end

  test "an idle injection's lifecycle and status never claim the following ref", %{pid: pid} do
    :ok = DuplexSession.inject(pid, "remember")
    note = injection_id()
    {:ok, ref} = DuplexSession.send_async(pid, "recall")
    prompt = input()["uuid"]

    emit(pid, [
      lifecycle(note),
      lifecycle("unknown"),
      lifecycle(prompt),
      init_frame("2.1.346"),
      %{type: "system", subtype: "status"},
      result("", 0, [note])
    ])

    assert_received {:claude, nil, {:raw, %{"command_uuid" => ^note}}}
    assert_received {:claude, nil, {:raw, %{"command_uuid" => "unknown"}}}
    assert_received {:claude, ^ref, {:raw, %{"command_uuid" => ^prompt}}}
    assert_received {:claude, nil, {:system_init, _}}
    assert_received {:claude, nil, {:system, "status", _}}
    assert_received {:claude, nil, {:injection_result, %Result{num_turns: 0}}}
    refute_received {:duplex_turn, _, _}
    emit(pid, [init_frame("2.1.346"), result("remembered", 1, [prompt])])
    assert_received {:claude, ^ref, {:system_init, _}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "remembered"}}}
  end

  test "any listed idle input is retired even if the CLI ignored shouldQuery", %{pid: pid} do
    :ok = DuplexSession.inject(pid, "one")
    first = injection_id()
    :ok = DuplexSession.inject(pid, "two")
    second = injection_id()
    {:ok, ref} = DuplexSession.send_async(pid, "recall")
    prompt = input()["uuid"]

    emit(pid, [
      result("unexpected", 1, [second]),
      result("", 0, [first]),
      init_frame("2.1.346"),
      result("done", 1, [prompt])
    ])

    assert_received {:claude, nil, {:unsolicited_result, %Result{result: "unexpected"}}}
    assert_received {:claude, nil, {:injection_result, _}}
    assert_received {:claude, ^ref, {:system_init, _}}
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "done"}}}
  end

  test "two idle acknowledgements leave an immediately following turn intact", %{pid: pid} do
    :ok = DuplexSession.inject(pid, "one")
    first = injection_id()
    :ok = DuplexSession.inject(pid, "two")
    second = injection_id()
    {:ok, ref} = DuplexSession.send_async(pid, "recall")
    prompt = input()["uuid"]
    emit(pid, [result("", 0, [first]), result("", 0, [second]), result("done", 1, [prompt])])
    assert_received {:claude, nil, {:injection_result, _}}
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
    emit(pid, result("", 0, [input()["uuid"]]))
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
    emit(pid, result("", 0, [injection_id()]))
    assert {:ok, _} = DuplexSession.send_async(pid, "plain")
    refute Map.has_key?(input(), "priority")
    assert {:ok, _} = DuplexSession.send_async(pid, "go", priority: :later, force: true)
    assert %{"priority" => "later"} = input()
  end

  test "a queued timeout cannot interrupt its predecessor", %{pid: pid} do
    {ref, id} = running(pid)
    {:ok, waiting} = DuplexSession.send_async(pid, "queued", priority: :later, timeout: 0)
    assert %{"priority" => "later", "uuid" => next} = input()
    assert_receive {:duplex_turn, ^waiting, {:error, %Error{kind: :timeout}}}
    refute_received {:stdin, _}
    emit(pid, result("done", 1, [id]))
    assert_received {:duplex_turn, ^ref, {:ok, _}}
    assert %{"request" => %{"subtype" => "interrupt"}} = input()
    emit(pid, interrupted(next, 2))
    assert_received {:claude, nil, {:result, _}}
    refute_received {:duplex_turn, ^waiting, _}
  end

  test "cancel interrupts only the promoted turn and delivers its outcome", %{pid: pid} do
    {ref, id} = running(pid)
    {:ok, waiting} = DuplexSession.send_async(pid, "queued", priority: :later)
    next = input()["uuid"]
    assert :ok = DuplexSession.cancel(pid, waiting)
    refute_received {:stdin, _}
    emit(pid, result("done", 1, [id]))
    assert_received {:duplex_turn, ^ref, {:ok, %Result{result: "done"}}}
    assert %{"request" => %{"subtype" => "interrupt"}} = input()
    emit(pid, interrupted(next, 2))
    assert_received {:claude, ^waiting, {:result, %Result{is_error: true} = outcome}}
    assert_received {:duplex_turn, ^waiting, {:ok, ^outcome}}
  end

  test "cancelling a queued turn waits for a separate next acknowledgement", %{pid: pid} do
    {:ok, first} = DuplexSession.send_async(pid, "write")
    id = input()["uuid"]
    :ok = DuplexSession.send_async(pid, "context", priority: :next)
    note = injection_id()
    {:ok, waiting} = DuplexSession.send_async(pid, "queued", priority: :later)
    next = input()["uuid"]
    :ok = DuplexSession.cancel(pid, waiting)
    emit(pid, result("done", 1, [id]))
    assert_received {:duplex_turn, ^first, {:ok, _}}
    refute_received {:stdin, _}
    emit(pid, result("", 0, [note]))
    assert_received {:claude, nil, {:injection_result, _}}
    assert %{"request" => %{"subtype" => "interrupt"}} = input()
    emit(pid, interrupted(next, 2))
    assert_received {:duplex_turn, ^waiting, {:ok, _}}
  end

  test "interrupt leaves a later input in place", %{pid: pid} do
    {first, id} = running(pid)
    {:ok, second} = DuplexSession.send_async(pid, "queued", priority: :later)
    next = input()["uuid"]
    task = Task.async(fn -> DuplexSession.interrupt(pid) end)
    assert %{"request_id" => request, "request" => %{"subtype" => "interrupt"}} = input()

    emit(pid, %{
      type: "control_response",
      response: %{request_id: request, subtype: "success", response: %{still_queued: [next]}}
    })

    assert :ok = Task.await(task)
    emit(pid, [interrupted(id, 2), init_frame("2.1.346"), result("done", 1, [next])])
    assert_received {:duplex_turn, ^first, {:ok, %Result{is_error: true}}}
    assert_received {:claude, ^second, {:system_init, _}}
    assert_received {:duplex_turn, ^second, {:ok, %Result{result: "done"}}}
    refute_received {:stdin, _}
  end

  @tag cancel_on_caller_exit: true
  test "a queued caller exiting interrupts its turn only after promotion", %{pid: pid} do
    {first, id} = running(pid)
    task = Task.async(fn -> DuplexSession.send_async(pid, "later", priority: :later) end)
    assert {:ok, _} = Task.await(task)
    next = input()["uuid"]
    await_abandoned(pid, 200)
    refute_received {:stdin, _}
    emit(pid, result("done", 1, [id]))
    assert_received {:duplex_turn, ^first, {:ok, _}}
    assert %{"request" => %{"subtype" => "interrupt"}} = input()
    emit(pid, interrupted(next, 2))
    assert_received {:claude, nil, {:result, _}}
  end

  defp await_abandoned(_, 0), do: flunk("queued caller exit was not observed")

  defp await_abandoned(pid, attempts) do
    unless :sys.get_state(pid).queued_turn.pending_turn == {:abandoned, nil} do
      Process.sleep(5)
      await_abandoned(pid, attempts - 1)
    end
  end

  test "transport exit settles both outstanding calls", %{pid: pid} do
    {first, _} = running(pid)
    {:ok, second} = DuplexSession.send_async(pid, "queued", priority: :later)
    send(pid, {self(), {:exit_status, 1}})
    assert_receive {:duplex_turn, ^first, {:error, %Error{}}}
    assert_receive {:duplex_turn, ^second, {:error, %Error{}}}
  end
end
