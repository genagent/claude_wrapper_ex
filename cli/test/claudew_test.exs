defmodule ClaudewTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @fake Path.expand("support/fake_claude.sh", __DIR__)

  setup do
    tmp = Path.join(System.tmp_dir!(), "claudew-#{System.unique_integer([:positive])}")
    proj = Path.join(tmp, "proj")
    root = Path.join(tmp, "history")
    File.mkdir_p!(proj)
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp, proj: proj, root: root}
  end

  defp run(argv), do: Cheer.Test.run(Claudew.CLI, argv, prog: "claudew")

  defp write_session(root, proj, id, lines, mtime) do
    dir = Path.join(root, ClaudeWrapper.History.project_slug(proj))
    File.mkdir_p!(dir)
    path = Path.join(dir, id <> ".jsonl")
    {{y, m, d}, _} = mtime
    stamp = Date.to_iso8601(Date.new!(y, m, d)) <> "T00:00:00Z"
    lines = Enum.map(lines, &Map.put_new(&1, "timestamp", stamp))
    File.write!(path, Enum.map_join(lines, "", &(Jason.encode!(&1) <> "\n")))
    File.touch!(path, mtime)
    path
  end

  defp user(text), do: %{"type" => "user", "message" => %{"role" => "user", "content" => text}}

  defp assistant(text, stop \\ "end_turn") do
    %{
      "type" => "assistant",
      "message" => %{"stop_reason" => stop, "content" => [%{"type" => "text", "text" => text}]}
    }
  end

  defp seed(%{root: root, proj: proj}) do
    write_session(
      root,
      proj,
      "aaaa1111-old",
      [user("first?"), assistant("old answer")],
      {{2026, 12, 1}, {0, 0, 0}}
    )

    write_session(
      root,
      proj,
      "aaab2222-new",
      [user("second?"), assistant("new answer")],
      {{2026, 12, 2}, {0, 0, 0}}
    )
  end

  describe "routing and exit codes" do
    test "help lists the commands" do
      r = run(["--help"])
      assert r.output =~ "ask"
      assert r.output =~ "sessions"
    end

    test "usage errors map to exit code 2" do
      r = run(["ask", "--effort", "nope", "x"])
      assert r.return == {:error, :usage}
      assert Claudew.exit_code(r.return) == 2
    end

    test "command failures map to exit code 1" do
      assert Claudew.exit_code({:error, :anything}) == 1
      assert Claudew.exit_code(:ok) == 0
    end
  end

  describe "ask" do
    setup %{tmp: tmp} do
      log = Path.join(tmp, "argv.log")
      System.put_env("FAKE_CLAUDE_LOG", log)
      on_exit(fn -> System.delete_env("FAKE_CLAUDE_LOG") end)
      %{log: log}
    end

    test "streams text deltas and prints a footer", %{log: log} do
      err = capture_io(:stderr, fn -> send(self(), run(["--claude-bin", @fake, "ask", "hi"])) end)
      assert_received %Cheer.Test{return: :ok, output: "Hello, world\n"}
      assert err =~ "session sess-1"
      assert File.read!(log) =~ "--include-partial-messages"
    end

    test "maps options onto the query", %{log: log} do
      capture_io(:stderr, fn ->
        run([
          "--claude-bin",
          @fake,
          "ask",
          "--no-stream",
          "-m",
          "sonnet",
          "--effort",
          "high",
          "hi"
        ])
      end)

      argv = File.read!(log)
      assert argv =~ "--model\nsonnet"
      assert argv =~ "--effort\nhigh"
      assert argv =~ "--output-format\njson"
    end

    test "--json prints the result" do
      r = run(["--claude-bin", @fake, "ask", "--json", "hi"])
      assert r.return == :ok
      assert %{"result" => "Hello, world", "session_id" => "sess-1"} = Jason.decode!(r.output)
    end

    test "--resume resolves a prefix to a full id", %{log: log} = ctx do
      seed(ctx)

      capture_io(:stderr, fn ->
        run(["--claude-bin", @fake, "--history-root", ctx.root, "ask", "-q", "-r", "aaab", "hi"])
      end)

      assert File.read!(log) =~ "--resume\naaab2222-new"
    end
  end

  describe "sessions" do
    setup ctx do
      seed(ctx)
      :ok
    end

    test "list is newest first", %{root: root, proj: proj} do
      r = run(["--history-root", root, "sessions", "list", "-C", proj])
      assert [first, second] = String.split(r.output, "\n", trim: true)
      assert first =~ "aaab2222"
      assert second =~ "aaaa1111"
    end

    test "last defaults to the latest session here", %{root: root, proj: proj} do
      assert run(["--history-root", root, "last", "-C", proj]).output == "new answer\n"
      assert run(["--history-root", root, "last", "aaaa"]).output == "old answer\n"
    end

    test "an ambiguous prefix fails", %{root: root} do
      err =
        capture_io(:stderr, fn -> send(self(), run(["--history-root", root, "last", "aaa"])) end)

      assert_received %Cheer.Test{return: {:error, {:ambiguous, "aaa", _}}}
      assert err =~ "matches"
    end

    test "show renders the transcript", %{root: root} do
      r = run(["--history-root", root, "sessions", "show", "aaaa1111-old"])
      assert r.output =~ "first?"
      assert r.output =~ "old answer"
    end

    test "path prints the file", %{root: root} do
      r = run(["--history-root", root, "s", "path", "aaab"])
      assert String.ends_with?(String.trim(r.output), "aaab2222-new.jsonl")
    end

    test "follow prints appended records and stops at a turn end", %{root: root} do
      path = String.trim(run(["--history-root", root, "s", "path", "aaab"]).output)

      task =
        Task.async(fn ->
          run([
            "--history-root",
            root,
            "s",
            "follow",
            "aaab",
            "--until-turn-end",
            "--interval",
            "20"
          ])
        end)

      Process.sleep(200)
      File.write!(path, Jason.encode!(user("more")) <> "\n", [:append])
      File.write!(path, ~s({"type":"assistant","message":{"stop_reason":"end_), [:append])
      Process.sleep(100)
      File.write!(path, ~s(turn","content":"done"}}\n), [:append])

      r = Task.await(task, 5_000)
      assert r.return == :ok
      assert r.output =~ "more"
      assert r.output =~ "done"
      refute r.output =~ "new answer"
    end
  end

  describe "Follow" do
    test "maps typed entries back to transcript maps" do
      assert %{"type" => "user", "uuid" => "u", "gitBranch" => "main", "message" => %{}} =
               Claudew.Follow.to_map(
                 {:user, %{uuid: "u", git_branch: "main", message: %{}, cwd: nil}}
               )

      assert Claudew.Follow.to_map({:other, "ai-title", %{"type" => "ai-title"}}) ==
               %{"type" => "ai-title"}

      assert Claudew.Follow.turn_end?({:assistant, %{message: %{"stop_reason" => "end_turn"}}})
      refute Claudew.Follow.turn_end?({:assistant, %{message: %{"stop_reason" => "tool_use"}}})
    end
  end
end
