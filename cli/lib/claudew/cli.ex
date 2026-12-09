defmodule Claudew.CLI do
  @moduledoc "Root command."
  use Cheer.Command

  command "claudew" do
    about "A friendlier command line for driving Claude Code via claude_wrapper"
    version "0.1.0-dev"
    infer_subcommands true

    option :claude_bin,
      type: :string,
      env: "CLAUDE_CLI",
      global: true,
      help: "Path to the claude binary (default: PATH lookup)"

    option :history_root,
      type: :string,
      env: "CLAUDEW_HISTORY_ROOT",
      global: true,
      help: "Session history root (default: ~/.claude/projects)"

    subcommand Claudew.CLI.Ask
    subcommand Claudew.CLI.Last
    subcommand Claudew.CLI.Sessions
    subcommand Claudew.CLI.Version
    subcommand Claudew.CLI.Completion
  end
end
