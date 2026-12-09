defmodule ClaudeWrapper.History.Follow do
  @moduledoc false
  # Reading a transcript from a saved position. Public entry points are
  # `ClaudeWrapper.History.read_from/2`, `read_chunk/3` and `follow/2`.

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.{Line, Lines, Position}

  @type chunk ::
          {:appended, [%{offset: non_neg_integer(), entry: History.entry()}], Position.t()}
          | :truncated
          | :replaced

  @spec read_chunk(Path.t(), Position.t(), keyword()) ::
          {:ok, chunk()} | {:error, ClaudeWrapper.Error.t()}
  def read_chunk(path, %Position{} = from, opts) do
    max_bytes = Keyword.get(opts, :max_bytes)

    Position.with_file(path, fn io ->
      {:ok, size} = :file.position(io, :eof)

      cond do
        size < from.offset -> {:ok, :truncated}
        Position.checksum_before(io, from.offset) != from.checksum -> {:ok, :replaced}
        true -> {:ok, continue(io, from, max_bytes)}
      end
    end)
  rescue
    error in ClaudeWrapper.Error -> {:error, error}
  end

  # Use the raw line reader: :file.read_line/1 collapses CRLF to LF.
  # Starting one byte early lets us discard a partial first record while
  # still advancing the cursor past its newline, even at EOF.
  defp continue(io, from, max_bytes) do
    limit = if max_bytes, do: from.offset + max_bytes, else: :infinity

    {records, offset} =
      io
      |> Lines.stream_at(max(from.offset - 1, 0))
      |> Enum.reduce_while({[], from.offset}, &step(&1, &2, limit))

    {:appended, Enum.reverse(records), Position.at(io, offset)}
  end

  defp step(line, {acc, offset} = state, limit) do
    next = line.offset + byte_size(line.bytes)

    cond do
      line.offset < offset -> {:cont, {acc, next}}
      acc != [] and not within?(next, limit) -> {:halt, state}
      true -> {:cont, {push(line, acc), next}}
    end
  end

  defp push(line, acc) do
    case Line.entry(line) do
      {:ok, entry} -> [%{offset: line.offset, entry: entry} | acc]
      :error -> acc
    end
  end

  defp within?(_end, :infinity), do: true
  defp within?(end_offset, limit), do: end_offset <= limit

  # --- follow ---

  @spec follow(Path.t(), keyword()) :: Enumerable.t()
  def follow(path, opts) do
    Stream.resource(
      fn -> start(path, opts) end,
      &next/1,
      fn _ -> :ok end
    )
  end

  defp start(path, opts) do
    position =
      case Keyword.get(opts, :from, :end) do
        %Position{} = position -> {:ok, position}
        :start -> {:ok, %Position{}}
        :end -> Position.before_end(path, 0)
        {:before_end, bytes} -> Position.before_end(path, bytes)
      end

    case position do
      {:ok, position} ->
        %{
          path: path,
          position: position,
          idle_ms: 0,
          done?: false,
          interval: Keyword.get(opts, :interval, 500),
          idle_timeout: Keyword.get(opts, :idle_timeout, :infinity),
          on_reset: Keyword.get(opts, :on_reset, :restart),
          until: Keyword.get(opts, :until)
        }

      {:error, error} ->
        raise error
    end
  end

  defp next(%{done?: true} = state), do: {:halt, state}

  defp next(state) do
    case read_chunk(state.path, state.position, []) do
      {:ok, {:appended, [], position}} ->
        wait(%{state | position: position})

      {:ok, {:appended, records, position}} ->
        {entries, done?} = until(Enum.map(records, & &1.entry), state.until)
        {entries, %{state | position: position, idle_ms: 0, done?: done?}}

      {:ok, reset} when reset in [:truncated, :replaced] ->
        reset(state, reset)

      {:error, error} ->
        raise error
    end
  end

  defp wait(%{idle_timeout: timeout, idle_ms: idle} = state)
       when is_integer(timeout) and idle >= timeout,
       do: {:halt, state}

  defp wait(state) do
    Process.sleep(state.interval)
    {[], %{state | idle_ms: state.idle_ms + state.interval}}
  end

  defp reset(%{on_reset: :halt} = state, _why), do: {:halt, state}

  defp reset(%{on_reset: :emit} = state, why),
    do: {[{:reset, why}], %{state | position: %Position{}}}

  defp reset(state, _why), do: {[], %{state | position: %Position{}}}

  defp until(entries, nil), do: {entries, false}

  defp until(entries, fun) do
    case Enum.find_index(entries, fun) do
      nil -> {entries, false}
      index -> {Enum.take(entries, index + 1), true}
    end
  end
end
