defmodule Claudew.CLI.Version do
  @moduledoc false
  use Cheer.Command

  alias Claudew.Common

  command "version" do
    about "Print the claude CLI version claudew talks to"
  end

  @impl Cheer.Command
  def run(args, _raw) do
    case ClaudeWrapper.version(Common.config_opts(args)) do
      {:ok, %{} = v} -> IO.puts(v[:version] || v["version"] || inspect(v))
      {:error, reason} -> Common.fail(reason)
    end
  end
end
