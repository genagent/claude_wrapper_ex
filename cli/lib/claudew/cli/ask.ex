defmodule Claudew.CLI.Ask do
  @moduledoc "`claudew ask` -- one prompt, streamed answer."
  use Cheer.Command

  alias ClaudeWrapper.{Result, StreamEvent}
  alias Claudew.{Common, Sessions}

  command "ask" do
    about "Send a prompt to claude and print the answer"
    aliases ["a"]

    trailing_var_arg :prompt, help: "Prompt text; '-' or nothing reads stdin"

    option :model, type: :string, short: :m, help: "Model name or alias"
    option :resume, type: :string, short: :r, help: "Resume a session: id, id prefix, or 'latest'"

    option :continue,
      type: :boolean,
      short: :c,
      help: "Continue the latest session for this directory"

    option :cwd, type: :string, short: :C, help: "Working directory for claude"

    option :permission_mode,
      type: :string,
      choices: ~w(default accept_edits bypass_permissions dont_ask plan auto),
      help: "Permission mode"

    option :allow,
      type: :string,
      multi: true,
      help: "Allowed tool, e.g. 'Bash(git:*)' (repeatable)"

    option :max_turns, type: :integer, help: "Maximum agentic turns"
    option :budget, type: :float, help: "Maximum spend in USD"
    option :system, type: :string, help: "System prompt override"
    option :effort, type: :string, choices: ~w(low medium high xhigh max), help: "Effort level"
    option :stream, type: :boolean, default: true, help: "Stream text as it arrives"
    option :json, type: :boolean, help: "Print the full result as JSON (no streaming)"
    option :quiet, type: :boolean, short: :q, help: "Omit the session/cost footer on stderr"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    with {:ok, prompt} <- prompt(args),
         {:ok, opts} <- query_opts(args) do
      opts = Common.config_opts(args) ++ opts

      cond do
        args[:json] -> json(prompt, opts)
        args[:stream] -> stream(prompt, opts, args)
        true -> plain(prompt, opts, args)
      end
    else
      {:error, reason} -> Common.fail(reason)
    end
  end

  # --- prompt ---

  defp prompt(args) do
    case args[:prompt] || [] do
      [] -> stdin_prompt()
      ["-"] -> stdin_prompt()
      words -> {:ok, Enum.join(words, " ")}
    end
  end

  defp stdin_prompt do
    case IO.read(:stdio, :eof) do
      data when is_binary(data) and data != "" -> {:ok, String.trim(data)}
      _ -> {:error, "no prompt given (pass text or pipe it on stdin)"}
    end
  end

  # --- options ---

  defp query_opts(args) do
    with {:ok, session} <- session_opts(args) do
      opts =
        [
          model: args[:model],
          permission_mode: atom(args[:permission_mode]),
          allowed_tools: args[:allow],
          max_turns: args[:max_turns],
          max_budget_usd: args[:budget],
          system_prompt: args[:system],
          effort: atom(args[:effort])
        ]
        |> Enum.reject(fn {_k, v} -> v in [nil, []] end)

      {:ok, session ++ opts}
    end
  end

  defp session_opts(%{resume: ref} = args) when is_binary(ref) do
    with {:ok, history} <- Common.history(args),
         {:ok, %{id: id}} <- Sessions.resolve(history, ref, Common.cwd(args)) do
      {:ok, [resume: id]}
    end
  end

  defp session_opts(%{continue: true}), do: {:ok, [continue_session: true]}
  defp session_opts(_), do: {:ok, []}

  # Values come from a fixed `choices:` list, so the atoms already exist.
  defp atom(nil), do: nil
  defp atom(value), do: String.to_existing_atom(value)

  # --- modes ---

  defp json(prompt, opts) do
    case ClaudeWrapper.query(prompt, opts) do
      {:ok, %Result{} = r} ->
        Common.print_json(result_map(r))
        if r.is_error, do: {:error, :result_error}, else: :ok

      {:error, reason} ->
        Common.fail(reason)
    end
  end

  defp plain(prompt, opts, args) do
    case ClaudeWrapper.query(prompt, opts) do
      {:ok, %Result{} = r} ->
        IO.puts(r.result)
        footer(r.session_id, r.cost_usd, r.duration_ms, args)
        if r.is_error, do: {:error, :result_error}, else: :ok

      {:error, reason} ->
        Common.fail(reason)
    end
  end

  defp stream(prompt, opts, args) do
    state =
      prompt
      |> ClaudeWrapper.stream([include_partial_messages: true] ++ opts)
      |> Enum.reduce(%{streamed?: false, result: nil, error: nil}, &on_event/2)

    if state.streamed?, do: IO.write("\n")
    finish_stream(state, args)
  end

  defp on_event(%StreamEvent{type: "result"} = e, state), do: %{state | result: e}
  defp on_event(%StreamEvent{type: "error"} = e, state), do: %{state | error: e}

  defp on_event(%StreamEvent{} = e, state) do
    case StreamEvent.partial_message(e) do
      {:block_delta, _index, {:text, text}} ->
        IO.write(text)
        %{state | streamed?: true}

      _ ->
        state
    end
  end

  defp finish_stream(%{result: %StreamEvent{data: data}} = state, args) do
    unless state.streamed?, do: IO.puts(data["result"] || "")
    footer(data["session_id"], data["total_cost_usd"], data["duration_ms"], args)
    if data["is_error"], do: {:error, :result_error}, else: :ok
  end

  defp finish_stream(%{error: %StreamEvent{data: data}}, _args) do
    Common.fail("stream ended: #{data["error"]} #{data["message"] || data["kind"] || ""}")
  end

  defp finish_stream(_state, _args), do: Common.fail("stream ended without a result")

  defp footer(_sid, _cost, _ms, %{quiet: true}), do: :ok

  defp footer(sid, cost, ms, _args) do
    parts =
      [
        sid && "session #{sid}",
        cost && "$#{:erlang.float_to_binary(cost * 1.0, decimals: 4)}",
        ms && "#{ms}ms"
      ]
      |> Enum.reject(&is_nil/1)

    if parts != [], do: IO.puts(:stderr, IO.ANSI.format([:faint, Enum.join(parts, " · ")]))
    :ok
  end

  defp result_map(%Result{} = r) do
    r
    |> Map.from_struct()
    |> Map.update(:usage, nil, fn
      %_{} = usage -> Map.from_struct(usage)
      other -> other
    end)
  end
end
