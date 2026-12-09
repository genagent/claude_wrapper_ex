defmodule ClaudeWrapper.ForcolaSignalTest do
  @moduledoc """
  Every Forcola path sends SIGINT to claude's process group first, then
  SIGTERM after a 2 s grace (#307): one-shot, observed and evidenced
  timeouts, stream timeouts and early halts, and `DuplexSession.close/1` on
  `Adapter.Forcola`.

  The fake CLI is the Perl script from `ClaudeWrapper.PortSignalTest`: it
  logs INT and TERM to a file and would otherwise run for 30 s. With
  `IGNORE_INT` set it logs INT with a timestamp and keeps running, standing
  in for a CLI that does not stop on SIGINT; TERM is logged with a timestamp
  too, so the grace between them can be measured.

  Timeouts are 1.5 s: the fake must have installed its handlers
  before the first signal, or the signal takes its default action and
  nothing is logged (#375).
  """
  use ExUnit.Case, async: true

  @moduletag :forcola
  @moduletag :tmp_dir

  alias ClaudeWrapper.{Config, DuplexSession, Error, Query, Runner}
  alias ClaudeWrapper.DuplexSession.Adapter

  # Long enough for the fake to start on a loaded CI runner (#375).
  @timeout 1_500

  defp fake(dir) do
    path = Path.join(dir, "fake_claude")

    File.write!(path, """
    #!/usr/bin/perl
    use Time::HiRes qw(time sleep);
    $| = 1;
    my $log = $ENV{SIGNAL_LOG};
    sub note { open(my $fh, '>>', $log); print $fh "$_[0]\\n"; close($fh); }
    sub stamp { sprintf("%.3f", time) }
    if ($ENV{IGNORE_INT}) { $SIG{INT} = sub { note("INT-ignored " . stamp()) }; }
    else { $SIG{INT} = sub { note("INT"); exit 0 }; }
    $SIG{TERM} = sub { note("TERM " . stamp()); exit 0 };
    $SIG{PIPE} = 'IGNORE';
    note("start $$");
    print qq({"type":"system","subtype":"init","session_id":"s"}\\n);
    my $end = time + 30;
    sleep(0.1) while time < $end;
    note("timeout");
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp config(dir, opts \\ []) do
    log = Path.join(dir, "signals.log")
    {env, opts} = Keyword.pop(opts, :env, [])

    config =
      Config.new(
        [binary: fake(dir), env: [{"SIGNAL_LOG", log} | env], runner: Runner.Forcola] ++ opts
      )

    {config, log}
  end

  defp await_log(log, pattern, deadline_ms \\ 8_000) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    do_await_log(log, pattern, deadline)
  end

  defp do_await_log(log, pattern, deadline) do
    contents =
      case File.read(log) do
        {:ok, contents} -> contents
        {:error, _} -> ""
      end

    cond do
      contents =~ pattern ->
        contents

      System.monotonic_time(:millisecond) > deadline ->
        flunk("#{inspect(pattern)} not logged; log: #{inspect(contents)}")

      true ->
        Process.sleep(25)
        do_await_log(log, pattern, deadline)
    end
  end

  test "a one-shot timeout sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: @timeout)

    assert {:error, %Error{kind: :timeout}} = Query.execute(Query.new("p"), config)
    assert await_log(log, "INT") =~ "start"
    refute File.read!(log) =~ "TERM"
  end

  test "an observed one-shot timeout sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: @timeout)

    assert {:error, %Error{kind: :timeout}} =
             Query.execute(Query.new("p"), config, session_observer: {self(), make_ref()})

    await_log(log, "INT")
  end

  test "an evidenced one-shot timeout sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: @timeout)
    ref = make_ref()

    assert {:error, %Error{kind: :timeout}} =
             Query.execute(Query.new("p"), config, execution_observer: {self(), ref})

    assert_receive {^ref, %ClaudeWrapper.ExecutionEvidence{}}, 10_000
    await_log(log, "INT")
  end

  test "a stream timeout sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: @timeout)

    events = Query.new("p") |> Query.stream(config) |> Enum.to_list()
    assert List.last(events).data["error"] == "stream_truncated"
    await_log(log, "INT")
  end

  test "halting a stream early sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: 10_000)

    assert [%{type: "system"}] = Query.new("p") |> Query.stream(config) |> Enum.take(1)
    await_log(log, "INT")
  end

  test "DuplexSession.close/1 on Adapter.Forcola sends INT", %{tmp_dir: dir} do
    {config, log} = config(dir)

    {:ok, pid} =
      DuplexSession.start_link(config: config, adapter: Adapter.Forcola, args_override: [])

    await_log(log, "start")
    :ok = DuplexSession.close(pid)
    await_log(log, "INT")
  end

  test "a CLI that ignores INT is stopped by TERM after the grace", %{tmp_dir: dir} do
    {config, log} = config(dir, timeout: @timeout, env: [{"IGNORE_INT", "1"}])

    assert {:error, %Error{kind: :timeout}} = Query.execute(Query.new("p"), config)

    assert grace_ms(await_log(log, "TERM")) >= 1_900
  end

  test "a caller's interrupt pair replaces the default", %{tmp_dir: dir} do
    {config, log} =
      config(dir,
        timeout: @timeout,
        env: [{"IGNORE_INT", "1"}],
        runner_options: [interrupt_signal: :int, interrupt_grace_ms: 100]
      )

    assert {:error, %Error{kind: :timeout}} =
             Query.execute(Query.new("p"), config, execution_observer: {self(), make_ref()})

    assert grace_ms(await_log(log, "TERM")) < 1_000
  end

  # Milliseconds between the INT and the TERM an IGNORE_INT fake logged.
  defp grace_ms(log) do
    [_, int] = Regex.run(~r/INT-ignored (\S+)/, log)
    [_, term] = Regex.run(~r/TERM (\S+)/, log)
    round((String.to_float(term) - String.to_float(int)) * 1_000)
  end
end
