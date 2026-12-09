defmodule Claudew.Render do
  @moduledoc """
  Render transcript entries for a terminal.

  Works on decoded JSON maps (one transcript line each) so the same code
  serves `sessions show` (whole file) and `sessions follow` (new lines).
  """

  @doc "Lines to print for one decoded transcript record. Empty to skip it."
  @spec record(map(), keyword()) :: [String.t()]
  def record(record, opts \\ [])

  def record(%{"type" => type, "message" => %{"content" => content}}, opts)
      when type in ["user", "assistant"] do
    content
    |> blocks()
    |> Enum.flat_map(&block(type, &1, opts))
  end

  def record(%{"type" => "ai-title", "aiTitle" => title}, _opts), do: ["# #{title}"]
  def record(_other, _opts), do: []

  defp blocks(text) when is_binary(text), do: [%{"type" => "text", "text" => text}]
  defp blocks(list) when is_list(list), do: list
  defp blocks(_), do: []

  defp block(role, %{"type" => "text", "text" => text}, _opts) do
    [label(role) <> " " <> String.trim(text)]
  end

  defp block(_role, %{"type" => "tool_use", "name" => name} = b, opts) do
    if opts[:tools], do: ["  -> #{name} #{summarize(b["input"])}"], else: []
  end

  defp block(_role, %{"type" => "tool_result"} = b, opts) do
    if opts[:tools] do
      status = if b["is_error"], do: "error", else: "ok"
      ["  <- #{status} #{summarize(b["content"])}"]
    else
      []
    end
  end

  defp block(_role, _block, _opts), do: []

  defp label("user"), do: IO.ANSI.format([:cyan, "you>"]) |> IO.iodata_to_binary()
  defp label("assistant"), do: IO.ANSI.format([:green, "claude>"]) |> IO.iodata_to_binary()

  defp summarize(nil), do: ""

  defp summarize(term) do
    text = if is_binary(term), do: term, else: Jason.encode!(term)
    text = String.replace(text, ~r/\s+/, " ")
    if String.length(text) > 100, do: String.slice(text, 0, 100) <> "...", else: text
  end
end
