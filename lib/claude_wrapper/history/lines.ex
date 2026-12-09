defmodule ClaudeWrapper.History.Lines do
  @moduledoc false
  # Reading a transcript one line at a time. The public entry point is
  # `ClaudeWrapper.History.lines/2`. Same semantics as the Rust crate's
  # `TranscriptLines`.

  alias ClaudeWrapper.Error
  alias ClaudeWrapper.History.Line

  @chunk 65_536

  @spec stream(Path.t(), keyword()) :: Enumerable.t()
  def stream(path, opts) do
    max = max_line(Keyword.get(opts, :max_line_bytes, :infinity))
    from = Keyword.get(opts, :from, 0)
    Stream.resource(fn -> start(path, from, max) end, &next/1, &:file.close(&1.io))
  end

  @doc false
  # Start exactly at a byte offset, even inside a line. The caller owns
  # the file and decides whether to discard the first fragment.
  @spec stream_at(:file.io_device(), non_neg_integer()) :: Enumerable.t()
  def stream_at(io, start) do
    Stream.resource(fn -> reader(io, start, :infinity, false) end, &next/1, fn _ -> :ok end)
  end

  defp max_line(:infinity), do: :infinity
  # Like the Rust crate, a limit of 0 reads as 1.
  defp max_line(bytes) when is_integer(bytes) and bytes >= 0, do: max(bytes, 1)

  defp start(path, from, max) do
    case :file.open(path, [:read, :raw, :binary]) do
      {:ok, io} ->
        try do
          start_at(io, from, max)
        rescue
          error ->
            :file.close(io)
            reraise error, __STACKTRACE__
        end

      {:error, reason} ->
        raise Error.io(reason)
    end
  end

  defp start_at(io, from, max) do
    {:ok, size} = :file.position(io, :eof)
    offset = offset(from, size)
    if offset > size, do: raise(Error.io(:eof))

    # The byte before `offset` ends a line, unless the offset is inside
    # one: then the rest of that line is passed over.
    reader(io, max(offset - 1, 0), max, offset > 0)
  end

  defp reader(io, start, max, skip?) do
    {:ok, _} = :file.position(io, start)
    %{io: io, buf: "", pos: start, max: max, skip?: skip?}
  end

  defp offset(offset, _size) when is_integer(offset) and offset >= 0, do: offset

  defp offset({:before_end, bytes}, size) when is_integer(bytes) and bytes >= 0,
    do: max(size - bytes, 0)

  defp next(%{skip?: true} = state) do
    case :binary.match(state.buf, "\n") do
      {at, 1} -> next(%{advance(state, at + 1) | skip?: false})
      :nomatch -> refill(advance(state, byte_size(state.buf)), &next/1)
    end
  end

  defp next(state), do: read_line(state, state.pos, [], 0)

  # Read the line starting at `start`; `acc` holds the `size` bytes of it
  # read so far. At most `max` bytes are held: a longer line is cut there
  # and the rest of it passed over.
  defp read_line(state, start, acc, size) do
    room = room(state.max, size)

    window =
      if room == :infinity or room >= byte_size(state.buf),
        do: state.buf,
        else: binary_part(state.buf, 0, room)

    case :binary.match(window, "\n") do
      {at, 1} ->
        emit(state, start, [acc, binary_part(window, 0, at + 1)], at + 1, false)

      :nomatch when byte_size(window) == room ->
        emit(state, start, [acc, window], room, true)

      :nomatch ->
        state
        |> advance(byte_size(window))
        |> refill(&read_line(&1, start, [acc, window], size + byte_size(window)))
    end
  end

  defp room(:infinity, _size), do: :infinity
  defp room(max, size), do: max - size

  defp emit(state, start, bytes, used, cut?) do
    line = %Line{offset: start, bytes: IO.iodata_to_binary(bytes)}
    {[line], %{advance(state, used) | skip?: cut?}}
  end

  defp advance(state, bytes) do
    rest = binary_part(state.buf, bytes, byte_size(state.buf) - bytes)
    %{state | buf: rest, pos: state.pos + bytes}
  end

  # An incomplete last line is not given: the stream ends before it.
  defp refill(state, continue) do
    case :file.read(state.io, @chunk) do
      {:ok, data} -> continue.(%{state | buf: state.buf <> data})
      :eof -> {:halt, state}
      {:error, reason} -> raise Error.io(reason)
    end
  end
end
