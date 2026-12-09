defmodule ClaudeWrapper.History.Line do
  @moduledoc """
  One line of a transcript and its place in it, as given by
  `ClaudeWrapper.History.lines/2`.

    * `:offset` -- the byte offset where the line starts
    * `:bytes` -- the line as written, with its line end. A line cut by
      `:max_line_bytes` has no line end. Bytes that are not valid UTF-8
      are kept as they are.

  The offset of the next line is `offset + byte_size(bytes)`; pass it as
  `:from` to read on from there later.
  """

  alias ClaudeWrapper.History

  @enforce_keys [:offset, :bytes]
  defstruct [:offset, :bytes]

  @type t :: %__MODULE__{offset: non_neg_integer(), bytes: binary()}

  @doc """
  Parse the line with `ClaudeWrapper.History.parse_line/1`.

  A byte that is not valid UTF-8 is replaced instead of losing the
  record. Returns `:error` for a blank line or one that is not a JSON
  object.

      iex> line = %ClaudeWrapper.History.Line{offset: 0, bytes: ~s({"type":"ai-title"}\\n)}
      iex> ClaudeWrapper.History.Line.entry(line)
      {:ok, {:other, "ai-title", %{"type" => "ai-title"}}}
  """
  @spec entry(t()) :: {:ok, History.entry()} | :error
  def entry(%__MODULE__{bytes: bytes}), do: History.parse_line(bytes)
end
