defmodule Claudew.CLI.Sessions do
  @moduledoc "`claudew sessions` -- inspect Claude Code's on-disk sessions."
  use Cheer.Command

  command "sessions" do
    about "List, show, and follow Claude Code sessions"
    aliases ["s"]
    infer_subcommands true

    subcommand Claudew.CLI.Sessions.List
    subcommand Claudew.CLI.Sessions.Show
    subcommand Claudew.CLI.Sessions.Follow
    subcommand Claudew.CLI.Sessions.Path
  end
end

defmodule Claudew.CLI.Sessions.List do
  @moduledoc false
  use Cheer.Command

  alias ClaudeWrapper.History
  alias Claudew.Common

  command "list" do
    about "List sessions for this directory (or all projects), newest first"
    aliases ["ls"]
    option :all, type: :boolean, short: :a, help: "Every project, not just this directory"
    option :cwd, type: :string, short: :C, help: "Directory to list sessions for"
    option :limit, type: :integer, short: :n, default: 20, help: "Maximum sessions"
    option :json, type: :boolean, help: "Print JSON"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    opts = [sort: :recency_desc, limit: args[:limit], include_empty: false]

    result =
      with {:ok, history} <- Common.history(args) do
        if args[:all],
          do: History.list_sessions(history, opts),
          else: History.sessions_for_path(history, Common.cwd(args), opts)
      end

    case result do
      {:ok, sessions} -> print(sessions, args)
      {:error, reason} -> Common.fail(reason)
    end
  end

  defp print(sessions, %{json: true}),
    do: Common.print_json(Enum.map(sessions, &Map.from_struct/1))

  defp print(sessions, _args) do
    Enum.each(sessions, fn s ->
      title = s.title || s.first_user_preview || ""

      IO.puts(
        Enum.join(
          [
            String.slice(s.session_id, 0, 8),
            String.slice(s.last_timestamp || "", 0, 16),
            String.pad_leading(Integer.to_string(s.message_count), 4),
            String.slice(String.replace(title, ~r/\s+/, " "), 0, 70)
          ],
          "  "
        )
      )
    end)
  end
end

defmodule Claudew.CLI.Sessions.Show do
  @moduledoc false
  use Cheer.Command

  alias Claudew.{Common, Render, Sessions}

  command "show" do
    about "Print a session transcript"
    aliases ["cat"]
    argument :session, type: :string, help: "Session id, id prefix, or 'latest' (default)"
    option :cwd, type: :string, short: :C, help: "Directory whose sessions 'latest' means"
    option :tools, type: :boolean, short: :t, help: "Include tool calls and results"
    option :raw, type: :boolean, help: "Print the JSONL lines as stored"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    with {:ok, history} <- Common.history(args),
         {:ok, %{path: path}} <- Sessions.resolve(history, args[:session], Common.cwd(args)) do
      print(path, args)
    else
      {:error, reason} -> Common.fail(reason)
    end
  end

  defp print(path, %{raw: true}), do: path |> File.stream!(:line) |> Enum.each(&IO.write/1)

  defp print(path, args) do
    path
    |> File.stream!(:line)
    |> Stream.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{} = record} -> Render.record(record, tools: args[:tools])
        _ -> []
      end
    end)
    |> Enum.each(&IO.puts/1)
  end
end

defmodule Claudew.CLI.Sessions.Follow do
  @moduledoc false
  use Cheer.Command

  alias Claudew.{Common, Follow, Render, Sessions}

  command "follow" do
    about "Print a session's new records as Claude Code writes them"
    aliases ["tail"]
    argument :session, type: :string, help: "Session id, id prefix, or 'latest' (default)"
    option :cwd, type: :string, short: :C, help: "Directory whose sessions 'latest' means"
    option :from_start, type: :boolean, help: "Start at the beginning instead of the end"
    option :tools, type: :boolean, short: :t, help: "Include tool calls and results"
    option :json, type: :boolean, help: "Print each new record as one JSON line"
    option :until_turn_end, type: :boolean, help: "Exit when the model ends a turn"
    option :idle_timeout, type: :integer, help: "Exit after this many seconds without new records"
    option :interval, type: :integer, default: 500, help: "Poll interval in ms"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    with {:ok, history} <- Common.history(args),
         {:ok, %{path: path}} <- Sessions.resolve(history, args[:session], Common.cwd(args)),
         :ok <- Follow.run(path, follow_opts(args)) do
      :ok
    else
      {:error, reason} -> Common.fail(reason)
    end
  end

  defp follow_opts(args) do
    [
      from_start: args[:from_start] == true,
      interval_ms: args[:interval],
      until_turn_end: args[:until_turn_end] == true,
      max_idle_ms: args[:idle_timeout] && args[:idle_timeout] * 1000,
      on_record: printer(args)
    ]
  end

  defp printer(%{json: true}), do: fn record -> IO.puts(Jason.encode!(record)) end

  defp printer(args) do
    fn record -> record |> Render.record(tools: args[:tools]) |> Enum.each(&IO.puts/1) end
  end
end

defmodule Claudew.CLI.Sessions.Path do
  @moduledoc false
  use Cheer.Command

  alias Claudew.{Common, Sessions}

  command "path" do
    about "Print the transcript file path of a session"
    argument :session, type: :string, help: "Session id, id prefix, or 'latest' (default)"
    option :cwd, type: :string, short: :C, help: "Directory whose sessions 'latest' means"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    with {:ok, history} <- Common.history(args),
         {:ok, %{path: path}} <- Sessions.resolve(history, args[:session], Common.cwd(args)) do
      IO.puts(path)
    else
      {:error, reason} -> Common.fail(reason)
    end
  end
end
