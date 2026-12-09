defmodule ClaudeWrapper.History.Entry do
  @moduledoc """
  Typed access to what a transcript record means.

  Plain functions over the `t:ClaudeWrapper.History.entry/0` tuples that
  `ClaudeWrapper.History.read_session/2`, `read_from/2`, `follow/2` and
  `parse_line/1` give. Each one reads a single record and reports what
  Claude Code wrote; none of them relates records to each other. A field
  that is absent or has an unexpected type reads as `nil` (or `[]`).

      {:ok, entry} = ClaudeWrapper.History.parse_line(line)

      case ClaudeWrapper.History.Entry.turn_end(entry) do
        {:stopped, _reason, _message_id} -> ClaudeWrapper.History.Entry.text(entry)
        _ -> nil
      end

  These records are Claude Code's data, not this library's: a CLI update
  can add, drop or retype any field. The accessors are tested against a
  sample transcript from each tested CLI version. Same semantics as the
  Rust crate's `HistoryEntry` accessors.
  """

  alias ClaudeWrapper.History

  @typedoc """
  Where a prompt came from. See `prompt_origin/1`.

    * `:human` -- a person, through the CLI or a host application
    * `:sdk` -- a program, through `claude -p` or an SDK
    * `:task_notification` -- a background task reporting its result
    * `:peer` -- another agent or Claude Code session
    * `:coordinator` -- the agent that started this subagent
    * `:scheduled` -- a scheduled wakeup
    * `:system` -- Claude Code or its host, with no more specific origin
    * `{:other, name}` -- an origin this library does not know, as written
  """
  @type prompt_origin ::
          :human
          | :sdk
          | :task_notification
          | :peer
          | :coordinator
          | :scheduled
          | :system
          | {:other, String.t()}

  @typedoc """
  One tool call made by the model. `:id` is what
  `t:tool_result/0`'s `:tool_use_id` refers to; `:input` is the
  arguments, whose shape depends on the tool.
  """
  @type tool_call :: %{id: String.t(), name: String.t(), input: term()}

  @typedoc """
  The result of one tool call. `:content` is what the model was given: a
  string, a list of content blocks, or `nil` when the tool returned
  nothing. `tool_result_text/1` reads either. `:is_error` is whether the
  call failed or was refused.
  """
  @type tool_result :: %{tool_use_id: String.t(), content: term(), is_error: boolean()}

  @typedoc """
  One block of a message. See `content/1`.

  `{:tool_call, ...}` and `{:tool_result, ...}` are like `t:tool_call/0`
  and `t:tool_result/0`, but are also given when the id, name or input is
  missing (as `nil`). `{:other, block}` is any other block, such as
  thinking or an image, as written.
  """
  @type content_block ::
          {:text, String.t()}
          | {:tool_call, %{id: String.t() | nil, name: String.t() | nil, input: term()}}
          | {:tool_result, %{tool_use_id: String.t() | nil, content: term(), is_error: boolean()}}
          | {:other, term()}

  @typedoc """
  A sign that a turn ended. See `turn_end/1`.

    * `{:stopped, reason, message_id}` -- the model stopped without
      calling a tool. `reason` is the API stop reason (`"end_turn"`,
      `"max_tokens"`, `"refusal"`, ...); `message_id` is `nil` when not
      recorded. Claude Code writes one record per content block of a
      message and repeats the stop reason on each, so one ending can be
      reported several times with the same `message_id`, and the reply's
      text can follow the first report.
    * `{:failed, error}` -- the request failed and Claude Code gave up on
      it. `error` is Claude Code's name for the failure (`"rate_limit"`,
      ...), or `nil`.
    * `:tool_result` -- a tool result ended the turn without another
      model response.
    * `{:timed, duration_ms}` -- the interactive CLI recorded how long the
      turn took. Written after one of the other signs, and not by other
      entrypoints. `duration_ms` is `nil` when not recorded.
  """
  @type turn_end ::
          {:stopped, String.t(), String.t() | nil}
          | {:failed, String.t() | nil}
          | :tool_result
          | {:timed, non_neg_integer() | nil}

  @typedoc """
  A turn that was cut short. See `interruption/1`.

  `:during_tool_use` is whether a tool call was running or awaiting
  permission, rather than the model responding. `:by_shutdown` is whether
  Claude Code was shutting down, rather than the user interrupting.
  """
  @type interruption :: %{during_tool_use: boolean(), by_shutdown: boolean()}

  @interrupted "[Request interrupted by user]"
  @interrupted_for_tool_use "[Request interrupted by user for tool use]"

  @doc """
  Raw access to a field by its name as Claude Code wrote it (camelCase,
  e.g. `"permissionMode"`).

  For `:user` and `:assistant` entries this reads `:rest`, so the fields
  promoted to typed fields (`uuid`, `timestamp`, `cwd`, `gitBranch`,
  `message`) are not reachable here. For `:other` entries it reads the
  whole raw record. The structured form some tools record next to a
  result is available as `field(entry, "toolUseResult")`.

      iex> {:ok, entry} = ClaudeWrapper.History.parse_line(~s({"type":"user","version":"2.1.0"}))
      iex> ClaudeWrapper.History.Entry.field(entry, "version")
      "2.1.0"
  """
  @spec field(History.entry(), String.t()) :: term()
  def field({_role, %{rest: rest}}, key) when is_map(rest), do: Map.get(rest, key)
  def field({_role, %{}}, _key), do: nil
  def field({:other, _type, raw}, key) when is_map(raw), do: Map.get(raw, key)

  @doc """
  How the prompt reached the session (`"typed"`, `"queued"`, `"sdk"`,
  `"system"`, `"suggestion_accepted"`), when recorded. Only user entries
  carrying a prompt have this. Complements `prompt_origin/1`.
  """
  @spec prompt_source(History.entry()) :: String.t() | nil
  def prompt_source(entry), do: string(field(entry, "promptSource"))

  @doc """
  The working directory recorded on the entry, when present. Unlike the
  `:cwd` field of a `:user` entry, this covers every entry type that
  records one.
  """
  @spec cwd(History.entry()) :: String.t() | nil
  def cwd({:user, fields}), do: string(fields[:cwd])
  def cwd(entry), do: string(field(entry, "cwd"))

  @doc "The time recorded on the entry, when present. Covers every entry type."
  @spec timestamp(History.entry()) :: String.t() | nil
  def timestamp({:other, _type, raw}), do: string(raw["timestamp"])
  def timestamp({_role, fields}), do: string(fields[:timestamp])

  @doc """
  What the message holds, in order. `[]` for an entry without a message.

  String content is one `{:text, text}` block. A prompt delivered while a
  turn was running is an `"attachment"` entry with no message of its own
  (see `prompt_origin/1`); its prompt is given the same way.

      iex> {:ok, entry} = ClaudeWrapper.History.parse_line(~s({"type":"user","message":{"content":"hi"}}))
      iex> ClaudeWrapper.History.Entry.content(entry)
      [{:text, "hi"}]
  """
  @spec content(History.entry()) :: [content_block()]
  def content({:other, _type, _raw} = entry) do
    case queued_command(entry) do
      nil -> []
      queued -> content_blocks(queued["prompt"])
    end
  end

  def content({_role, fields}) do
    case fields[:message] do
      %{} = message -> content_blocks(message["content"])
      _ -> []
    end
  end

  defp content_blocks(text) when is_binary(text), do: [{:text, text}]
  defp content_blocks(blocks) when is_list(blocks), do: Enum.map(blocks, &content_block/1)
  defp content_blocks(_), do: []

  defp content_block(%{"type" => "text", "text" => text}) when is_binary(text), do: {:text, text}

  defp content_block(%{"type" => "tool_use"} = block) do
    {:tool_call,
     %{id: string(block["id"]), name: string(block["name"]), input: Map.get(block, "input")}}
  end

  defp content_block(%{"type" => "tool_result"} = block) do
    {:tool_result,
     %{
       tool_use_id: string(block["tool_use_id"]),
       content: Map.get(block, "content"),
       is_error: block["is_error"] == true
     }}
  end

  defp content_block(block), do: {:other, block}

  @doc """
  The text of `content/1`, with text blocks joined by newlines. `nil` when
  there is none.
  """
  @spec text(History.entry()) :: String.t() | nil
  def text(entry) do
    case for({:text, text} <- content(entry), do: text) do
      [] -> nil
      texts -> Enum.join(texts, "\n")
    end
  end

  @doc """
  Id of the model's message, when recorded. Claude Code writes one entry
  for each content block, and they share this id.
  """
  @spec message_id(History.entry()) :: String.t() | nil
  def message_id(entry), do: entry |> message() |> message_field("id")

  @doc """
  The API stop reason of the model's message, when recorded. Unlike
  `turn_end/1` this covers messages that do not end a turn and failed
  requests.
  """
  @spec stop_reason(History.entry()) :: String.t() | nil
  def stop_reason(entry), do: entry |> message() |> message_field("stop_reason")

  defp message({:other, _type, _raw}), do: nil
  defp message({_role, fields}), do: fields[:message]

  defp message_field(%{} = message, key), do: string(message[key])
  defp message_field(_message, _key), do: nil

  @doc """
  How Claude Code handles text that was queued while a turn was running,
  such as `"prompt"` or `"task-notification"`. `nil` for any other entry.
  """
  @spec queued_mode(History.entry()) :: String.t() | nil
  def queued_mode(entry) do
    case queued_command(entry) do
      nil -> nil
      queued -> string(queued["commandMode"])
    end
  end

  defp queued_command({:other, "attachment", %{"attachment" => %{} = attachment}}) do
    if attachment["type"] == "queued_command", do: attachment
  end

  defp queued_command(_entry), do: nil

  @doc """
  Whether the entry is the summary that replaced the conversation when it
  was compacted.
  """
  @spec compact_summary?(History.entry()) :: boolean()
  def compact_summary?(entry), do: field(entry, "isCompactSummary") == true

  @doc """
  Where the prompt on this entry came from. `nil` when the entry is not a
  prompt, or is one whose origin Claude Code did not record, such as a
  slash command or the first prompt of a subagent.

  Reads `origin.kind` and the newer `turnOrigin`, which overlap but join
  words with `-` and `_` respectively; a record with neither falls back to
  `promptSource`. A prompt delivered while a turn was running is an
  `"attachment"` entry (a queued command) rather than a `:user` entry.

      iex> {:ok, entry} = ClaudeWrapper.History.parse_line(
      ...>   ~s({"type":"user","promptSource":"typed","origin":{"kind":"human"},"message":{"content":"hi"}})
      ...> )
      iex> ClaudeWrapper.History.Entry.prompt_origin(entry)
      :human
  """
  @spec prompt_origin(History.entry()) :: prompt_origin() | nil
  def prompt_origin({:user, _fields} = entry) do
    # `turnOrigin` is also written on records that are not prompts;
    # `promptSource` is not.
    with nil <- origin_kind(field(entry, "origin")),
         source when is_binary(source) <- prompt_source(entry) do
      case string(field(entry, "turnOrigin")) do
        nil -> source_origin(source)
        origin -> parse_origin(origin)
      end
    else
      nil -> nil
      kind -> parse_origin(kind)
    end
  end

  def prompt_origin({:other, _type, _raw} = entry) do
    case queued_command(entry) do
      nil ->
        nil

      queued ->
        queued_origin(queued)
    end
  end

  def prompt_origin({:assistant, _fields}), do: nil

  defp queued_origin(queued) do
    case origin_kind(queued["origin"]) do
      # Older versions record no origin for task notifications.
      nil -> if queued["commandMode"] == "task-notification", do: :task_notification
      kind -> parse_origin(kind)
    end
  end

  defp origin_kind(%{"kind" => kind}) when is_binary(kind), do: kind
  defp origin_kind(_origin), do: nil

  defp source_origin(source) when source in ~w(typed queued suggestion_accepted), do: :human
  defp source_origin(source), do: parse_origin(source)

  defp parse_origin("human"), do: :human
  defp parse_origin("sdk"), do: :sdk

  defp parse_origin(kind) when kind in ~w(task-notification task_notification),
    do: :task_notification

  defp parse_origin("peer"), do: :peer
  defp parse_origin("coordinator"), do: :coordinator
  defp parse_origin("scheduled"), do: :scheduled

  defp parse_origin(kind)
       when kind in ~w(system host_synthetic auto-continuation auto_continuation),
       do: :system

  defp parse_origin(kind), do: {:other, kind}

  @doc """
  The tool calls on this entry, in order. `[]` for anything but an
  `:assistant` entry. A `tool_use` block without a string id, a string
  name, or an input is left out; `content/1` gives it.
  """
  @spec tool_calls(History.entry()) :: [tool_call()]
  def tool_calls({:assistant, fields}) do
    for %{"type" => "tool_use", "id" => id, "name" => name, "input" => input} <-
          message_blocks(fields[:message]),
        is_binary(id) and is_binary(name),
        do: %{id: id, name: name, input: input}
  end

  def tool_calls(_entry), do: []

  defp message_blocks(%{"content" => blocks}) when is_list(blocks), do: blocks
  defp message_blocks(_message), do: []

  @doc """
  The tool results on this entry, in order. `[]` for anything but a
  `:user` entry, the type Claude Code records results under. A
  `tool_result` block without a string `tool_use_id` is left out;
  `content/1` gives it.
  """
  @spec tool_results(History.entry()) :: [tool_result()]
  def tool_results({:user, fields}) do
    for %{"type" => "tool_result", "tool_use_id" => id} = block <-
          message_blocks(fields[:message]),
        is_binary(id) do
      %{tool_use_id: id, content: Map.get(block, "content"), is_error: block["is_error"] == true}
    end
  end

  def tool_results(_entry), do: []

  @doc """
  The text of a tool result: string content as is, a list of blocks as
  the `"text"` of each joined by newlines. `""` when the result holds only
  other content, such as images, or nothing.
  """
  @spec tool_result_text(tool_result() | %{content: term()}) :: String.t()
  def tool_result_text(%{content: text}) when is_binary(text), do: text

  def tool_result_text(%{content: blocks}) when is_list(blocks) do
    Enum.join(for(%{"text" => text} when is_binary(text) <- blocks, do: text), "\n")
  end

  def tool_result_text(%{content: _}), do: ""

  @doc """
  How this entry marks the end of a turn, if it does. See `t:turn_end/0`.

  This reports single records. One turn can produce several signs of its
  end, and a stop hook can make the model continue after one, so deciding
  where a turn ends is left to the caller. An interrupted turn may have no
  sign but `interruption/1`.
  """
  @spec turn_end(History.entry()) :: turn_end() | nil
  def turn_end({:assistant, fields} = entry) do
    if field(entry, "isApiErrorMessage") == true do
      {:failed, string(field(entry, "error"))}
    else
      stopped(fields[:message])
    end
  end

  def turn_end({:user, _fields} = entry) do
    if field(entry, "toolEndsTurn") == true, do: :tool_result
  end

  def turn_end({:other, "system", %{"subtype" => "turn_duration"} = raw}) do
    case raw["durationMs"] do
      ms when is_integer(ms) and ms >= 0 -> {:timed, ms}
      _ -> {:timed, nil}
    end
  end

  def turn_end({:other, _type, _raw}), do: nil

  # The model continues after `tool_use` or `pause_turn`.
  defp stopped(%{"stop_reason" => reason} = message)
       when is_binary(reason) and reason not in ["tool_use", "pause_turn"],
       do: {:stopped, reason, string(message["id"])}

  defp stopped(_message), do: nil

  @doc """
  The interruption this entry records, if it does. See `t:interruption/0`.

  Claude Code records an interruption as a `:user` entry whose message
  is a single block with fixed text; a prompt with the same text has a
  `promptSource` and is not an interruption.
  """
  @spec interruption(History.entry()) :: interruption() | nil
  def interruption({:user, fields} = entry) do
    with nil <- prompt_source(entry),
         %{"content" => [%{"text" => text}]} <- fields[:message],
         during when is_boolean(during) <- during_tool_use(text) do
      %{during_tool_use: during, by_shutdown: field(entry, "interruptedByShutdown") == true}
    else
      _ -> nil
    end
  end

  def interruption(_entry), do: nil

  defp during_tool_use(@interrupted), do: false
  defp during_tool_use(@interrupted_for_tool_use), do: true
  defp during_tool_use(_text), do: nil

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: nil
end
