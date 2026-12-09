defmodule ClaudeWrapper.History.Follow do
  @moduledoc false
  # Reading a transcript from a saved position. Public entry points are
  # `ClaudeWrapper.History.read_from/2`, `read_chunk/3` and `follow/2`.

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.Position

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
  end

  # Start one byte early: that byte is the newline before a record, or else
  # the position is inside a record and the rest of it is skipped.
  defp continue(io, from, max_bytes) do
    {:ok, _} = :file.position(io, max(from.offset - 1, 0))

    case skip_to_record(io, from.offset) do
      {:ok, offset} ->
        limit = if max_bytes, do: from.offset + max_bytes, else: :infinity
        {records, offset} = read_records(io, offset, limit, [])
        {:appended, records, Position.at(io, offset)}

      :incomplete ->
        {:appended, [], from}
    end
  end

  defp skip_to_record(_io, 0), do: {:ok, 0}

  defp skip_to_record(io, offset) do
    case :file.read_line(io) do
      {:ok, line} ->
        if String.ends_with?(line, "\n"),
          do: {:ok, offset - 1 + byte_size(line)},
          else: :incomplete

      _ ->
        :incomplete
    end
  end

  defp read_records(io, offset, limit, acc) do
    with {:ok, line} <- :file.read_line(io),
         true <- String.ends_with?(line, "\n"),
         true <- acc == [] or within?(offset + byte_size(line), limit) do
      next = offset + byte_size(line)

      case History.parse_line(line) do
        {:ok, entry} -> read_records(io, next, limit, [%{offset: offset, entry: entry} | acc])
        :error -> read_records(io, next, limit, acc)
      end
    else
      _ -> {Enum.reverse(acc), offset}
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
