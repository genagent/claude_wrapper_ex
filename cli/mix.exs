defmodule Claudew.MixProject do
  use Mix.Project

  # Spike: an escript front end for claude_wrapper, built with cheer.
  # Lives in its own Mix project so the library keeps its two runtime deps.

  def project do
    [
      app: :claudew,
      version: "0.1.0-dev",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      escript: escript(),
      elixirc_paths: elixirc_paths(Mix.env())
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp escript do
    [main_module: Claudew, name: "claudew"]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:claude_wrapper, path: ".."},
      {:cheer, "~> 0.3"}
    ]
  end
end
