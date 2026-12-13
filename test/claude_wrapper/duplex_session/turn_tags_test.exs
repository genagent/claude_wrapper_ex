defmodule ClaudeWrapper.DuplexSession.TurnTagsTest do
  use ExUnit.Case, async: true

  alias ClaudeWrapper.{DuplexSession, Result, Test}

  setup do
    {:ok, session, stub} = Test.start_session()
    :ok = DuplexSession.subscribe(session, tag_turns: true)
    %{session: session, stub: stub}
  end

  test "only the same mode is idempotent and a conflict keeps the original mode", ctx do
    session = ctx.session
    assert :ok = DuplexSession.subscribe(session, tag_turns: true)
    assert {:error, {:already_subscribed, :tagged}} = DuplexSession.subscribe(session)
    Test.emit(ctx.stub, %{"type" => "assistant"})
    assert_receive {:claude, nil, {:assistant, _}}

    :ok = DuplexSession.unsubscribe(session)
    assert :ok = DuplexSession.subscribe(session)
    assert :ok = DuplexSession.subscribe(session, tag_turns: false)

    assert {:error, {:already_subscribed, :plain}} =
             DuplexSession.subscribe(session, tag_turns: true)

    Test.emit(ctx.stub, %{"type" => "assistant"})
    assert_receive {:claude, {:assistant, _}}
  end

  test "consecutive turns tag every event and preserve absent and empty results", ctx do
    Test.emit(ctx.stub, %{"type" => "assistant"})
    assert_receive {:claude, nil, {:assistant, _}}

    missing = %{"type" => "result", "errors" => ["No conversation found"]}
    empty = %{"type" => "result", "result" => ""}

    refs =
      for raw <- [missing, empty] do
        {:ok, ref} = DuplexSession.send_async(ctx.session, "hello")

        Test.emit(ctx.stub, [
          %{"type" => "system", "subtype" => "init", "session_id" => "s"},
          %{"type" => "system", "subtype" => "status"},
          %{"type" => "rate_limit_event", "rate_limit_info" => %{"status" => "allowed_warning"}},
          %{"type" => "unknown"},
          %{"type" => "control_cancel_request", "request_id" => "cancel"},
          Test.text_delta("hello"),
          %{"type" => "assistant"},
          %{"type" => "user"},
          raw
        ])

        assert_receive {:claude, ^ref, {:system_init, "s"}}
        assert_receive {:claude, ^ref, {:system, "status", _}}
        assert_receive {:claude, ^ref, {:rate_limit, %{status: "allowed_warning"}}}
        assert_receive {:claude, ^ref, {:raw, %{"type" => "unknown"}}}
        assert_receive {:claude, ^ref, {:control_cancel, "cancel"}}
        assert_receive {:claude, ^ref, {:stream_event, _}}
        assert_receive {:claude, ^ref, {:assistant, _}}
        assert_receive {:claude, ^ref, {:user, _}}
        assert_receive {:claude, ^ref, {:result, %Result{result: "", raw: ^raw} = result}}
        assert_receive {:duplex_turn, ^ref, {:ok, ^result}}
        ref
      end

    assert [first, second] = refs
    assert first != second
    refute_received {:claude, _}
  end

  test "sync sends have fresh refs and a simultaneous plain subscriber sees the same events",
       ctx do
    plain =
      Task.async(fn ->
        :ok = DuplexSession.subscribe(ctx.session)
        Test.stub(ctx.stub, [Test.text_delta("one"), Test.result()])
        {:ok, result} = DuplexSession.send(ctx.session, "one")
        assert_received {:claude, {:stream_event, delta}}
        assert_received {:claude, {:result, ^result}}
        refute_received {:claude, _, _}
        {delta, result}
      end)

    {delta, result} = Task.await(plain)
    assert_received {:claude, first, {:stream_event, ^delta}}
    assert_received {:claude, ^first, {:result, ^result}}
    Test.stub(ctx.stub, [Test.result()])
    {:ok, _} = DuplexSession.send(ctx.session, "two")
    assert_received {:claude, second, {:result, _}}
    assert is_reference(first) and is_reference(second) and first != second
  end

  test "interrupt keeps the old ref through its result and rejects late UUIDs on the next turn",
       ctx do
    {:ok, old} = DuplexSession.send_async(ctx.session, "old")
    uuid = :sys.get_state(ctx.session).turn_uuid
    :ok = DuplexSession.cancel(ctx.session, old)
    assert {:error, %{kind: :turn_in_flight}} = DuplexSession.send_async(ctx.session, "early")
    Test.emit(ctx.stub, [Test.text_delta("tail"), Test.result()])
    assert_receive {:claude, ^old, {:stream_event, _}}
    assert_receive {:claude, ^old, {:result, _}}
    assert_receive {:duplex_turn, ^old, _}

    {:ok, new} = DuplexSession.send_async(ctx.session, "new")
    late = %{"type" => "assistant", "user_message_uuid" => uuid}
    unmarked = %{"type" => "assistant"}

    Test.emit(ctx.stub, [
      late,
      %{"type" => "result", "user_message_uuids" => [uuid]},
      unmarked,
      Test.result(result: "new")
    ])

    assert_receive {:claude, nil, {:assistant, ^late}}
    assert_receive {:claude, nil, {:unsolicited_result, _}}
    assert_receive {:claude, ^new, {:assistant, ^unmarked}}
    assert_receive {:claude, ^new, {:result, %Result{result: "new"}}}
    assert_receive {:duplex_turn, ^new, {:ok, %Result{result: "new"}}}
    refute_received {:claude, ^new, _}
  end

  test "abandoned turns lose their tag immediately", ctx do
    {:ok, ref} = DuplexSession.send_async(ctx.session, "timeout", 0)
    assert_receive {:duplex_turn, ^ref, {:error, %{kind: :timeout}}}
    Test.emit(ctx.stub, [Test.text_delta("late"), Test.result()])
    assert_receive {:claude, nil, {:stream_event, _}}
    assert_receive {:claude, nil, {:result, _}}
  end

  test "a slow consumer can select exactly its frames after collecting the reply", ctx do
    {:ok, old} = DuplexSession.send_async(ctx.session, "old")
    Test.emit(ctx.stub, [%{"type" => "assistant"}, Test.result()])
    assert_receive {:duplex_turn, ^old, _}

    frames = for i <- 1..100, do: %{"type" => "assistant", "index" => i}
    Test.stub(ctx.stub, frames ++ [Test.result()])
    # Split send_async's GenServer.call so even the outcome arrives before
    # we read the reply. Leave both turns' events queued in the mailbox.
    request =
      :gen_server.send_request(ctx.session, {:send_async, "new", self(), [timeout: :infinity]})

    assert_receive {:duplex_turn, outcome_ref, {:ok, result}}, 1000
    assert {:reply, {:ok, ref}} = :gen_server.wait_response(request, 1000)
    assert ref == outcome_ref

    for frame <- frames do
      assert_received {:claude, ^ref, {:assistant, ^frame}}
    end

    assert_received {:claude, ^ref, {:result, ^result}}
    refute_received {:claude, ^ref, _}
    assert_received {:claude, ^old, {:assistant, _}}
    assert_received {:claude, ^old, {:result, _}}
  end
end
