defmodule ClaudeWrapper.Result do
  @moduledoc """
  Result from a completed query execution.

  Maps to the Rust `QueryResult` -- the parsed JSON output from
  `--output-format json`.

  `raw` holds the original decoded map passed to `from_json/1`. Use
  `Map.fetch(result.raw, "result")` to distinguish a missing key from an
  empty string. Both yield `""` in the normalized `result` field.

  ## Cost

  `cost_usd` is the CLI's running total for the session, not the cost of
  this turn alone: in a duplex session, and on a turn that resumes an
  existing session id, each result already includes the cost of earlier
  turns (a resumed session continues from the total its transcript
  saved). Read the latest result for a session's total rather than adding
  results up. `turn_cost/2`, `turn_costs/1` and `total_cost/1` derive
  per-turn and overall costs from a sequence of results.

  Token `usage/1` is per turn, so token counts can be added across turns.
  """

  @type t :: %__MODULE__{
          result: String.t(),
          session_id: String.t() | nil,
          cost_usd: float() | nil,
          duration_ms: non_neg_integer() | nil,
          num_turns: non_neg_integer() | nil,
          is_error: boolean(),
          raw: map(),
          extra: map()
        }

  @typedoc """
  Normalized token usage from `usage/1`. `total` is throughput
  (`input + output + cache_creation`) and excludes cache reads.
  """
  @type usage :: %{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_creation: non_neg_integer(),
          cache_read: non_neg_integer(),
          total: non_neg_integer()
        }

  defstruct [
    :result,
    :session_id,
    :cost_usd,
    :duration_ms,
    :num_turns,
    is_error: false,
    raw: %{},
    extra: %{}
  ]

  @doc """
  Parse a result from the JSON output of a query command.
  """
  @spec from_json(map()) :: t()
  def from_json(data) when is_map(data) do
    %__MODULE__{
      raw: data,
      result: data["result"] || "",
      session_id: data["session_id"],
      cost_usd: data["total_cost_usd"] || data["cost_usd"],
      duration_ms: data["duration_ms"],
      num_turns: data["num_turns"],
      is_error: data["is_error"] || false,
      extra:
        Map.drop(data, [
          "result",
          "session_id",
          "cost_usd",
          "total_cost_usd",
          "duration_ms",
          "num_turns",
          "is_error"
        ])
    }
  end

  @doc """
  Token usage for the turn, read from `extra["usage"]`.

  This is the last turn's usage only. A print-mode run that waits for
  background tasks writes a further result for each turn it runs after
  them, and the returned result is the last; `run_usage/1` covers the
  whole run.

  Returns `nil` when the result carries no usage (e.g. some error
  results). `total` is `input + output + cache_creation` -- it **excludes**
  cache reads, which re-count context already tallied when it was first
  cached (consistent with `ClaudeWrapper.History.SessionSummary`'s
  `total_tokens`).

      iex> ClaudeWrapper.Result.usage(%ClaudeWrapper.Result{result: "", extra: %{}})
      nil
  """
  @spec usage(t()) :: usage() | nil
  def usage(%__MODULE__{extra: extra}) do
    case extra["usage"] do
      %{} = u -> build_usage(u)
      _ -> nil
    end
  end

  @doc """
  Token usage of every model call since the CLI process started, summed
  over the per-model counts in `extra["modelUsage"]`.

  For a one-shot run this covers the whole run, including the turns the
  CLI ran after background tasks finished (where `usage/1` has only the
  last). In a duplex session it covers the session so far. Same shape and
  `total` rule as `usage/1`; `nil` when the result carries no
  `modelUsage`.

      iex> ClaudeWrapper.Result.run_usage(%ClaudeWrapper.Result{
      ...>   result: "",
      ...>   extra: %{"modelUsage" => %{
      ...>     "a" => %{"inputTokens" => 20, "outputTokens" => 10},
      ...>     "b" => %{"inputTokens" => 10, "outputTokens" => 5, "cacheReadInputTokens" => 7}
      ...>   }}
      ...> })
      %{input: 30, output: 15, cache_creation: 0, cache_read: 7, total: 45}
  """
  @spec run_usage(t()) :: usage() | nil
  def run_usage(%__MODULE__{extra: extra}) do
    case extra["modelUsage"] do
      %{} = by_model when map_size(by_model) > 0 ->
        by_model
        |> Map.values()
        |> Enum.filter(&is_map/1)
        |> Enum.reduce(%{}, &add_model_usage/2)
        |> build_usage()

      _ ->
        nil
    end
  end

  @doc """
  The result's position among the results the CLI wrote in this run,
  read from `extra["result_index"]` (`0` for the first), or `nil` when
  absent.

  A print-mode run that waits for background tasks writes one result per
  turn. With `--output-format json` (`ClaudeWrapper.Query.execute/2`) the
  CLI prints only the last, so a `result_index` above `0` there means
  earlier results were not printed; use `ClaudeWrapper.Query.execute/3`
  (see `prior_results/1`) or `ClaudeWrapper.Query.stream/2` to get each
  turn's reply.
  """
  @spec result_index(t()) :: non_neg_integer() | nil
  def result_index(%__MODULE__{extra: extra}) do
    case extra["result_index"] do
      index when is_integer(index) and index >= 0 -> index
      _ -> nil
    end
  end

  @doc """
  The results the CLI wrote earlier in the same run, oldest first, read
  from `extra["prior_results"]`.

  A print-mode run that waits for background tasks writes one result per
  turn: the reply to the prompt, then one for each turn run after a task
  finished. `ClaudeWrapper.Query.execute/3` (stream-json) returns the last
  as the result and keeps the earlier ones here, so the prompt's own
  reply is the first prior result. `ClaudeWrapper.Query.execute/2` (json)
  only sees the last result, so this is `[]` there; check
  `result_index/1`.
  """
  @spec prior_results(t()) :: [t()]
  def prior_results(%__MODULE__{extra: extra}) do
    case extra["prior_results"] do
      results when is_list(results) -> for %{} = data <- results, do: from_json(data)
      _ -> []
    end
  end

  @doc """
  The turn's stop reason (e.g. `"end_turn"`, `"max_tokens"`), read from
  `extra["stop_reason"]`. Returns `nil` when absent.
  """
  @spec stop_reason(t()) :: String.t() | nil
  def stop_reason(%__MODULE__{extra: extra}) do
    case extra["stop_reason"] do
      reason when is_binary(reason) -> reason
      _ -> nil
    end
  end

  @doc """
  The schema-validated structured output, read from
  `extra["structured_output"]`.

  Present (a JSON object or array) when the turn ran with a JSON schema
  (claude's `--json-schema`); `nil` otherwise.
  """
  @spec structured_output(t()) :: map() | list() | nil
  def structured_output(%__MODULE__{extra: extra}) do
    case extra["structured_output"] do
      %{} = output -> output
      output when is_list(output) -> output
      _ -> nil
    end
  end

  @doc """
  The cost of `result`'s turn alone, given the `previous` result of the
  same conversation (the last one that carried a cost), or `nil` for the
  first.

  When both results belong to the same session and the running total did
  not go down, this is the difference between the two totals. Otherwise
  (no previous result, a different session id, or a total that went
  down) it is `result.cost_usd` itself. Returns `nil` when `result`
  carries no cost.

      iex> alias ClaudeWrapper.Result
      iex> first = %Result{result: "", session_id: "s", cost_usd: 0.25}
      iex> second = %Result{result: "", session_id: "s", cost_usd: 0.75}
      iex> Result.turn_cost(second, first)
      0.5
      iex> Result.turn_cost(first, nil)
      0.25
  """
  @spec turn_cost(t(), t() | nil) :: float() | nil
  def turn_cost(%__MODULE__{cost_usd: nil}, _previous), do: nil

  def turn_cost(%__MODULE__{cost_usd: cost} = result, previous) do
    if continues?(result, previous), do: cost - previous.cost_usd, else: cost
  end

  @doc """
  The per-turn cost of each result in `results` (in order), as
  `turn_cost/2` computes it against the last earlier result that carried
  a cost. Results with no cost map to `nil`.

      iex> alias ClaudeWrapper.Result
      iex> results = for total <- [0.25, 0.5, 1.0], do: %Result{result: "", session_id: "s", cost_usd: total}
      iex> Result.turn_costs(results)
      [0.25, 0.25, 0.5]
  """
  @spec turn_costs([t()]) :: [float() | nil]
  def turn_costs(results) when is_list(results) do
    {costs, _last} =
      Enum.map_reduce(results, nil, fn result, previous ->
        {turn_cost(result, previous), if(result.cost_usd, do: result, else: previous)}
      end)

    costs
  end

  @doc """
  The total cost of the turns in `results`, in USD.

  For results from one session this is the latest running total. When the
  session id changes, or the total goes down, the previous session's last
  total is kept and the new one is added. Results with no cost are
  skipped; an empty list is `0.0`.

      iex> alias ClaudeWrapper.Result
      iex> results = for total <- [0.25, 0.5, 1.0], do: %Result{result: "", session_id: "s", cost_usd: total}
      iex> Result.total_cost(results)
      1.0
  """
  @spec total_cost([t()]) :: float()
  def total_cost(results) when is_list(results) do
    {sum, last} =
      Enum.reduce(results, {0.0, nil}, fn
        %__MODULE__{cost_usd: nil}, acc ->
          acc

        result, {sum, previous} ->
          if continues?(result, previous) or previous == nil,
            do: {sum, result},
            else: {sum + previous.cost_usd, result}
      end)

    sum + ((last && last.cost_usd) || 0.0) + 0.0
  end

  defp continues?(%__MODULE__{session_id: sid, cost_usd: cost}, %__MODULE__{
         session_id: sid,
         cost_usd: previous
       })
       when is_number(cost) and is_number(previous) and cost >= previous,
       do: true

  defp continues?(_result, _previous), do: false

  # Sum a usage map into the normalized shape. Missing / non-integer fields
  # count as 0; `total` excludes cache reads (see usage/1).
  defp build_usage(u) do
    input = int(u["input_tokens"])
    output = int(u["output_tokens"])
    cache_creation = int(u["cache_creation_input_tokens"])
    cache_read = int(u["cache_read_input_tokens"])

    %{
      input: input,
      output: output,
      cache_creation: cache_creation,
      cache_read: cache_read,
      total: input + output + cache_creation
    }
  end

  # modelUsage counts are camelCase; add them onto the usage keys.
  defp add_model_usage(m, acc) do
    Map.merge(
      acc,
      %{
        "input_tokens" => int(m["inputTokens"]),
        "output_tokens" => int(m["outputTokens"]),
        "cache_creation_input_tokens" => int(m["cacheCreationInputTokens"]),
        "cache_read_input_tokens" => int(m["cacheReadInputTokens"])
      },
      fn _key, a, b -> a + b end
    )
  end

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0
end
