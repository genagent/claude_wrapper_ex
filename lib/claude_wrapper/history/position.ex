defmodule ClaudeWrapper.History.Position do
  @moduledoc """
  A place in a session transcript to continue reading from.

  Besides the byte offset it holds a checksum of the bytes just before
  that offset (FNV-1a over up to 4 KiB), which is how
  `ClaudeWrapper.History.read_from/2` notices a transcript that was
  replaced. `%Position{}` is the start of the file.

  It encodes to JSON, so a tool can save it and continue after a restart;
  `from_map/1` restores it. Treat the fields as opaque. Same scheme as the
  Rust crate's `TranscriptPosition`.
  """

  import Bitwise

  alias ClaudeWrapper.Error

  @derive Jason.Encoder
  defstruct offset: 0, checksum: 0

  @type t :: %__MODULE__{offset: non_neg_integer(), checksum: non_neg_integer()}

  @checked_bytes 4096
  @fnv_offset 0x811C9DC5
  @fnv_prime 0x01000193

  @doc """
  The position at a byte offset, such as a record offset from
  `ClaudeWrapper.History.read_chunk/3`. From an offset inside a record,
  reading starts at the next one.

  This takes the file as it is now, so only a later change is noticed. An
  offset past the end is not an error here; the next read reports it as
  `:truncated`.
  """
  @spec at_offset(Path.t(), non_neg_integer()) :: {:ok, t()} | {:error, Error.t()}
  def at_offset(path, offset) when is_integer(offset) and offset >= 0 do
    with_file(path, fn io -> {:ok, at(io, offset)} end)
  end

  @doc """
  The position `bytes` before the end of the file, or the start of a
  shorter one. From a place inside a record, reading starts at the next
  one, so a last record longer than `bytes` is not read.
  """
  @spec before_end(Path.t(), non_neg_integer()) :: {:ok, t()} | {:error, Error.t()}
  def before_end(path, bytes) when is_integer(bytes) and bytes >= 0 do
    with_file(path, fn io ->
      {:ok, size} = :file.position(io, :eof)
      {:ok, at(io, max(size - bytes, 0))}
    end)
  end

  @doc "The byte offset reading continues from."
  @spec offset(t()) :: non_neg_integer()
  def offset(%__MODULE__{offset: offset}), do: offset

  @doc "Restore a position from its decoded JSON form."
  @spec from_map(map()) :: {:ok, t()} | :error
  def from_map(%{"offset" => o, "checksum" => c})
      when is_integer(o) and o >= 0 and is_integer(c) and c >= 0,
      do: {:ok, %__MODULE__{offset: o, checksum: c}}

  def from_map(%{offset: o, checksum: c}), do: from_map(%{"offset" => o, "checksum" => c})
  def from_map(_), do: :error

  @doc false
  # The position at `offset` in an open file.
  @spec at(:file.io_device(), non_neg_integer()) :: t()
  def at(io, offset), do: %__MODULE__{offset: offset, checksum: checksum_before(io, offset)}

  @doc false
  @spec checksum_before(:file.io_device(), non_neg_integer()) :: non_neg_integer()
  def checksum_before(_io, 0), do: 0

  def checksum_before(io, offset) do
    len = min(offset, @checked_bytes)

    bytes =
      case :file.pread(io, offset - len, len) do
        {:ok, data} -> data
        :eof -> ""
      end

    fnv1a(bytes, @fnv_offset)
  end

  defp fnv1a(<<byte, rest::binary>>, hash),
    do: fnv1a(rest, bxor(hash, byte) * @fnv_prime &&& 0xFFFFFFFF)

  defp fnv1a(<<>>, hash), do: hash

  @doc false
  @spec with_file(Path.t(), (:file.io_device() -> result)) :: result | {:error, Error.t()}
        when result: term()
  def with_file(path, fun) do
    case :file.open(path, [:read, :raw, :binary, {:read_ahead, 65_536}]) do
      {:ok, io} ->
        try do
          fun.(io)
        after
          :file.close(io)
        end

      {:error, reason} ->
        {:error, Error.io(reason)}
    end
  end
end
