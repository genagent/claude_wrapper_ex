defmodule Claudew.Common do
  @moduledoc false
  # Helpers shared by the commands: config options, history root, errors.

  alias ClaudeWrapper.History

  @doc "Config options for ClaudeWrapper calls from global CLI args."
  @spec config_opts(map()) :: keyword()
  def config_opts(args) do
    []
    |> put_present(:binary, args[:claude_bin])
    |> put_present(:working_dir, args[:cwd] && Path.expand(args[:cwd]))
  end

  @doc "The history root from `--history-root`, else `~/.claude/projects`."
  @spec history(map()) :: {:ok, History.t()} | {:error, term()}
  def history(args) do
    case args[:history_root] do
      nil -> History.home()
      root -> {:ok, History.at(Path.expand(root))}
    end
  end

  @doc "Working directory used to scope sessions."
  @spec cwd(map()) :: String.t()
  def cwd(args), do: Path.expand(args[:cwd] || File.cwd!())

  @doc "Print an error to stderr and return `{:error, reason}`."
  @spec fail(term()) :: {:error, term()}
  def fail(reason) do
    IO.puts(:stderr, "error: " <> describe(reason))
    {:error, reason}
  end

  @doc "Human description of an error term."
  @spec describe(term()) :: String.t()
  def describe(%ClaudeWrapper.Error{} = e), do: Exception.message(e)
  def describe({:ambiguous, ref, ids}), do: "'#{ref}' matches #{Enum.join(ids, ", ")}"
  def describe({:no_session, where}), do: "no sessions found for #{where}"
  def describe(:no_answer), do: "session has no assistant answer"
  def describe(:no_home), do: "cannot determine the home directory"
  def describe(binary) when is_binary(binary), do: binary
  def describe(other), do: inspect(other)

  @doc "Encode and print JSON."
  @spec print_json(term()) :: :ok
  def print_json(term), do: IO.puts(Jason.encode_to_iodata!(term, pretty: true))

  defp put_present(opts, _key, nil), do: opts
  defp put_present(opts, key, value), do: Keyword.put(opts, key, value)
end
