defmodule Claudew.CLI.Last do
  @moduledoc "`claudew last` -- the last answer of a session."
  use Cheer.Command

  alias ClaudeWrapper.History
  alias Claudew.{Common, Sessions}

  command "last" do
    about "Print the last assistant answer of a session (default: latest here)"
    argument :session, type: :string, help: "Session id, id prefix, or 'latest'"
    option :cwd, type: :string, short: :C, help: "Directory whose sessions 'latest' means"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    with {:ok, history} <- Common.history(args),
         {:ok, %{id: id}} <- Sessions.resolve(history, args[:session], Common.cwd(args)),
         {:ok, log} <- History.read_session(history, id),
         {:ok, text} <- History.last_answer(log) do
      IO.puts(text)
    else
      {:error, reason} -> Common.fail(reason)
    end
  end
end
