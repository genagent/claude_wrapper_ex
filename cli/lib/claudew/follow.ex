defmodule Claudew.Follow do
  @moduledoc """
  Tail a session transcript by byte offset.

  Stand-in for the planned `ClaudeWrapper.History` follow API (Rust
  parity: `read_transcript_from` / `TranscriptPosition`). It only keeps an
  offset; it notices truncation but not a same-length replacement.
  """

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
    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      offset = if opts[:from_start], do: 0, else: size
      loop(path, offset, 0, opts)
    end
  end

  defp loop(path, offset, idle_ms, opts) do
    case read_new(path, offset) do
      {:ok, records, next} ->
        stop? = emit(records, opts)
        idle_ms = if records == [], do: idle_ms, else: 0
        continue(path, next, idle_ms, stop?, opts)

      {:truncated, _size} ->
        IO.puts(:stderr, "-- transcript truncated; reading from the start")
        loop(path, 0, 0, opts)

      {:error, _} = err ->
        err
    end
  end

  defp continue(_path, _offset, _idle, true, _opts), do: :ok

  defp continue(path, offset, idle_ms, false, opts) do
    interval = opts[:interval_ms] || 500
    max_idle = opts[:max_idle_ms]

    if max_idle && idle_ms >= max_idle do
      :ok
    else
      Process.sleep(interval)
      loop(path, offset, idle_ms + interval, opts)
    end
  end

  defp emit(records, opts) do
    on_record = opts[:on_record] || fn _ -> :ok end

    Enum.reduce(records, false, fn record, stop? ->
      on_record.(record)
      stop? or (opts[:until_turn_end] == true and turn_end?(record))
    end)
  end

  @doc "Whether a record ends a turn (assistant stop without a tool call)."
  @spec turn_end?(map()) :: boolean()
  def turn_end?(%{"type" => "assistant", "message" => %{"stop_reason" => reason}}),
    do: reason in @stop_reasons

  def turn_end?(_), do: false

  @doc """
  Read complete lines appended after `offset`. A trailing partial line is
  left for the next call. Malformed lines are skipped.
  """
  @spec read_new(String.t(), non_neg_integer()) ::
          {:ok, [map()], non_neg_integer()}
          | {:truncated, non_neg_integer()}
          | {:error, term()}
  def read_new(path, offset) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      cond do
        size < offset -> {:truncated, size}
        size == offset -> {:ok, [], offset}
        true -> read_range(path, offset, size - offset)
      end
    end
  end

  defp read_range(path, offset, len) do
    with {:ok, io} <- File.open(path, [:read, :binary, :raw]) do
      try do
        {:ok, data} = :file.pread(io, offset, len)
        complete = complete_part(data)
        {:ok, decode(complete), offset + byte_size(complete)}
      after
        File.close(io)
      end
    end
  end

  defp complete_part(data) do
    case :binary.matches(data, "\n") do
      [] -> ""
      matches -> binary_part(data, 0, elem(List.last(matches), 0) + 1)
    end
  end

  defp decode(data) do
    data
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{} = map} -> [map]
        _ -> []
      end
    end)
  end
end
