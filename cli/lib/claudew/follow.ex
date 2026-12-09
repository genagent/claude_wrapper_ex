defmodule Claudew.Follow do
  @moduledoc """
  Follow a session transcript with `ClaudeWrapper.History.follow/2`.

  The library does the tailing (saved position, partial lines, truncated
  or replaced files). This module only maps CLI options onto it and turns
  typed entries back into transcript-shaped maps for rendering.
  """

  alias ClaudeWrapper.History

  @stop_reasons ~w(end_turn max_tokens refusal stop_sequence)

  @type opts :: [
          from_start: boolean(),
          interval_ms: pos_integer(),
          until_turn_end: boolean(),
          max_idle_ms: pos_integer() | nil,
          on_record: (map() -> any())
        ]

  @doc "Follow `path`. Returns `:ok` when a stop condition is met."
  @spec run(String.t(), opts()) :: :ok | {:error, term()}
  def run(path, opts) do
    on_record = opts[:on_record] || fn _ -> :ok end

    path
    |> History.follow(
      from: if(opts[:from_start], do: :start, else: :end),
      interval: opts[:interval_ms] || 500,
      idle_timeout: opts[:max_idle_ms] || :infinity,
      on_reset: :emit,
      until: if(opts[:until_turn_end], do: &turn_end?/1)
    )
    |> Enum.each(fn
      {:reset, why} -> IO.puts(:stderr, "-- transcript #{why}; reading from the start")
      entry -> entry |> to_map() |> on_record.()
    end)
  rescue
    e in ClaudeWrapper.Error -> {:error, e}
  end

  @doc "Whether an entry ends a turn (assistant stop without a tool call)."
  @spec turn_end?(History.entry() | map()) :: boolean()
  def turn_end?({:assistant, %{message: %{"stop_reason" => reason}}}), do: reason in @stop_reasons

  def turn_end?(%{"type" => "assistant", "message" => %{"stop_reason" => reason}}),
    do: reason in @stop_reasons

  def turn_end?(_), do: false

  @doc "Turn a typed history entry back into a transcript-shaped map."
  @spec to_map(History.entry()) :: map()
  def to_map({:other, _type, raw}), do: raw

  def to_map({role, fields}) do
    fields
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new(fn {k, v} -> {camel(k), v} end)
    |> Map.put("type", Atom.to_string(role))
  end

  defp camel(:git_branch), do: "gitBranch"
  defp camel(key), do: Atom.to_string(key)
end
