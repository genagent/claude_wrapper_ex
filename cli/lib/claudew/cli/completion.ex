defmodule Claudew.CLI.Completion do
  @moduledoc false
  use Cheer.Command

  command "completion" do
    about "Print a shell completion script"
    argument :shell, type: :string, required: true, choices: ~w(bash zsh fish powershell)
  end

  @impl Cheer.Command
  def run(%{shell: shell}, _raw) do
    IO.puts(
      Cheer.Completion.generate(Claudew.CLI, String.to_existing_atom(shell), prog: "claudew")
    )
  end
end
