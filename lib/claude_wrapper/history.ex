defmodule ClaudeWrapper.History.ProjectSummary do
  @moduledoc """
  Summary of one project directory under the history root.

  See `ClaudeWrapper.History` for how these are produced.
  """

  @enforce_keys [:slug, :decoded_path, :decode_verified?, :session_count, :last_modified]
  defstruct [:slug, :decoded_path, :decode_verified?, :session_count, :last_modified]

  @type t :: %__MODULE__{
          slug: String.t(),
          decoded_path: String.t(),
          decode_verified?: boolean(),
          session_count: non_neg_integer(),
          last_modified: DateTime.t() | nil
        }
end

defmodule ClaudeWrapper.History.SessionSummary do
  @moduledoc """
  Summary of one session `.jsonl` file.

  See `ClaudeWrapper.History` for how these are produced.

  Two fields deserve a note:

    * `total_tokens` counts throughput -- fresh input, output, and cache
      *creation* -- and **excludes** cache-read tokens. Cache reads re-count
      context already tallied when it was first cached, so including them
      inflates a long session 10-100x and makes the figure track
      conversation length rather than work done. The raw per-turn usage is
      still available via `ClaudeWrapper.History.read_session/2`.
    * `total_cost_usd` is almost always `nil`: Claude Code does not persist
      per-message cost in its transcripts, only token usage.
  """

  @enforce_keys [:session_id, :project_slug, :message_count, :size_bytes]
  defstruct [
    :session_id,
    :project_slug,
    :message_count,
    :first_timestamp,
    :last_timestamp,
    :title,
    :first_user_preview,
    :total_cost_usd,
    :total_tokens,
    :size_bytes
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          project_slug: String.t(),
          message_count: non_neg_integer(),
          first_timestamp: String.t() | nil,
          last_timestamp: String.t() | nil,
          title: String.t() | nil,
          first_user_preview: String.t() | nil,
          total_cost_usd: float() | nil,
          total_tokens: non_neg_integer() | nil,
          size_bytes: non_neg_integer()
        }
end

defmodule ClaudeWrapper.History.SessionLog do
  @moduledoc """
  A fully parsed session: an ordered list of `t:ClaudeWrapper.History.entry/0`.
  """

  @enforce_keys [:session_id, :project_slug, :entries]
  defstruct [:session_id, :project_slug, :entries]

  @type t :: %__MODULE__{
          session_id: String.t(),
          project_slug: String.t(),
          entries: [ClaudeWrapper.History.entry()]
        }
end

defmodule ClaudeWrapper.History do
  @moduledoc """
  Read-side access to Claude Code's on-disk session history.

  Claude Code stores per-project session logs as line-delimited JSON
  under `~/.claude/projects/<slug>/<session_id>.jsonl`, one JSON object
  per line. This module gives a typed Elixir API over those logs
  without prescribing a representation for the conversation -- callers
  render however they want.

  Exploring the history root:

    * `list_projects/2` -- enumerate project directories with summary
      metadata (session count, latest activity).
    * `list_session_files/1` -- discover transcript paths without reading
      their contents.
    * `list_sessions/2` -- enumerate session files (all projects, or one
      via the `:slug` option) with summary metadata.
    * `read_session/2` -- parse a session into typed
      `t:entry/0` values.

  ## Looking up one session

    * `latest_session/3` -- the newest session recorded for a working
      directory.
    * `resolve_session/2` -- a full session id or a unique id prefix, as a
      user would type it; an ambiguous prefix returns an
      `%ClaudeWrapper.Error{kind: :ambiguous}` listing the matching ids.
    * `find_session/2` -- an exact session id only.

  ## Liberal parsing

  Each line is parsed independently; malformed lines are skipped rather
  than failing the whole session. Unknown entry types come through as
  `{:other, type_tag, raw}` so callers can inspect them. Only `user` and
  `assistant` get typed variants; `queue-operation`, `attachment`,
  `ai-title`, `last-prompt`, and future types land in `:other`.

  ## Following a running session

  `read_from/2` reads the records appended since a saved
  `ClaudeWrapper.History.Position` and reports a transcript that was
  truncated or replaced in between. `read_chunk/3` also limits the size of
  a read and gives each record's byte offset; `Position.before_end/2`
  starts near the end of a long transcript. `follow/2` wraps them in a
  lazy stream that polls for new records. `find_session/2` gives a
  session's path. `lines/2` reads one line at a time, as written, without
  checking the position. Same semantics as the Rust crate's
  `read_transcript_from` / `read_transcript_chunk` / `TranscriptPosition` /
  `TranscriptLines`.

      {:ok, {path, _slug}} = ClaudeWrapper.History.find_session(root, id)

      path
      |> ClaudeWrapper.History.follow(from: :start, idle_timeout: 30_000)
      |> Enum.each(&IO.inspect/1)

  ## What a record means

  `ClaudeWrapper.History.Entry` has typed accessors for the parts of a
  record that would otherwise need knowledge of the format: `cwd/1`,
  `content/1`, `prompt_origin/1`, `tool_calls/1`, `tool_results/1`,
  `turn_end/1`, `interruption/1` and more. They are tested against a
  sample transcript from each tested CLI version.

  ## Slug encoding

  Project directory names are filesystem-safe encodings of an absolute
  path: every character that is not a letter or digit becomes `-` (so
  `/Users/josh/Code/foo_bar` becomes `-Users-josh-Code-foo-bar`).
  `project_slug/1` is the forward derivation (canonicalize + encode);
  `ProjectSummary.decoded_path` is a best-effort inverse that anchors on
  the real filesystem to disambiguate literal hyphens in directory names.

  The encoding is lossy -- a `-` in a slug may have been a `/`, `.`, `_`,
  space, or a literal hyphen -- so the inverse cannot always be exact.
  When `decode_slug_anchored` cannot confirm a decoded path against the
  filesystem it sets `ProjectSummary.decode_verified?` to `false`. The
  forward direction has no such ambiguity and always matches the CLI.

  ## Example

      {:ok, root} = ClaudeWrapper.History.home()
      {:ok, projects} = ClaudeWrapper.History.list_projects(root)

      for p <- projects do
        {:ok, sessions} = ClaudeWrapper.History.list_sessions(root, slug: p.slug)
        IO.puts("\#{p.slug}: \#{length(sessions)} sessions")
      end
  """

  alias ClaudeWrapper.Error

  alias ClaudeWrapper.History.{
    Entry,
    Follow,
    Line,
    Lines,
    Position,
    ProjectSummary,
    SessionLog,
    SessionSummary
  }

  @enforce_keys [:root]
  defstruct [:root]

  @type t :: %__MODULE__{root: String.t()}

  @typedoc "Sort order for the listing functions."
  @type sort :: :name_asc | :recency_desc

  @typedoc """
  Options for the listing functions.

    * `:limit` -- max items after sorting + offset (`nil` = no cap)
    * `:offset` -- skip the first N items (default `0`)
    * `:include_empty` -- keep projects/sessions with no activity
      (default `true`)
    * `:sort` -- `:name_asc` (default) or `:recency_desc`
    * `:slug` -- (sessions only) restrict to one project
  """
  @type list_opt ::
          {:limit, non_neg_integer() | nil}
          | {:offset, non_neg_integer()}
          | {:include_empty, boolean()}
          | {:sort, sort()}
          | {:slug, String.t() | nil}

  @typedoc """
  A `user` entry's fields.

  `:rest` holds every other field of the record, keyed as Claude Code
  wrote it (camelCase, e.g. `"promptSource"`). Read it with
  `ClaudeWrapper.History.Entry.field/2` and the other accessors there.
  """
  @type user_entry :: %{
          uuid: String.t() | nil,
          timestamp: String.t() | nil,
          cwd: String.t() | nil,
          git_branch: String.t() | nil,
          message: term(),
          rest: map()
        }

  @typedoc """
  An `assistant` entry's fields.

  `:rest` holds every other field of the record, as for
  `t:user_entry/0`.
  """
  @type assistant_entry :: %{
          uuid: String.t() | nil,
          timestamp: String.t() | nil,
          message: term(),
          rest: map()
        }

  @typedoc """
  One parsed line from a session `.jsonl`.

  `:user` and `:assistant` carry typed fields; every other entry type
  is `{:other, type_tag, raw}` with the raw decoded JSON map.
  `ClaudeWrapper.History.Entry` reads what a record means (content, tool
  calls and results, where a prompt came from, the end of a turn) from
  any of them.
  """
  @type entry ::
          {:user, user_entry()}
          | {:assistant, assistant_entry()}
          | {:other, String.t(), map()}

  @max_link_hops 64
  @preview_chars 160

  @doc """
  Resolve the default history root, `~/.claude/projects`.

  Returns `{:error, %ClaudeWrapper.Error{kind: :no_home}}` when the user
  home cannot be determined.
  """
  @spec home() :: {:ok, t()} | {:error, Error.t()}
  def home do
    case System.user_home() do
      nil -> {:error, Error.new(:no_home)}
      home -> {:ok, %__MODULE__{root: Path.join([home, ".claude", "projects"])}}
    end
  end

  @doc """
  Use a specific path as the projects root. Useful for tests (point at a
  temp dir) and non-default installs.
  """
  @spec at(String.t()) :: t()
  def at(path) when is_binary(path), do: %__MODULE__{root: path}

  @doc "The configured root directory."
  @spec root(t()) :: String.t()
  def root(%__MODULE__{root: root}), do: root

  @doc """
  List project directories with optional filter / sort / pagination.

  Returns `{:ok, []}` when the root directory does not exist. See
  `t:list_opt/0` for options.
  """
  @spec list_projects(t(), [list_opt()]) :: {:ok, [ProjectSummary.t()]} | {:error, Error.t()}
  def list_projects(%__MODULE__{} = h, opts \\ []) do
    case File.ls(h.root) do
      {:ok, names} ->
        projects =
          names
          |> Enum.map(fn name -> {name, Path.join(h.root, name)} end)
          |> Enum.filter(fn {_n, path} -> File.dir?(path) end)
          |> Enum.map(fn {name, path} -> summarize_project(path, name) end)
          |> maybe_drop_empty(Keyword.get(opts, :include_empty, true), & &1.session_count)
          |> sort_projects(Keyword.get(opts, :sort, :name_asc))
          |> paginate(opts)

        {:ok, projects}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, Error.io(reason)}
    end
  end

  @doc """
  List sessions, optionally restricted to one project via the `:slug`
  option, with filter / sort / pagination.

  When no `:slug` is given, every project directory is unioned.
  """
  @spec list_sessions(t(), [list_opt()]) :: {:ok, [SessionSummary.t()]} | {:error, Error.t()}
  def list_sessions(%__MODULE__{} = h, opts \\ []) do
    with {:ok, dirs} <- session_dirs(h, Keyword.get(opts, :slug)) do
      sessions =
        dirs
        |> Enum.flat_map(&sessions_in_dir/1)
        |> maybe_drop_empty(Keyword.get(opts, :include_empty, true), & &1.message_count)
        |> sort_sessions(Keyword.get(opts, :sort, :name_asc))
        |> paginate(opts)

      {:ok, sessions}
    end
  end

  @doc """
  List sessions for a working directory, deriving its project slug via
  `project_slug/1`. Convenience over `list_sessions(h, slug: ...)`.
  """
  @spec sessions_for_path(t(), String.t(), [list_opt()]) ::
          {:ok, [SessionSummary.t()]} | {:error, Error.t()}
  def sessions_for_path(%__MODULE__{} = h, cwd, opts \\ []) when is_binary(cwd) do
    list_sessions(h, Keyword.put(opts, :slug, project_slug(cwd)))
  end

  @doc """
  Read one session's full entry log, searching every project directory
  for `<session_id>.jsonl`. Malformed lines are skipped.

  Returns `{:error, %ClaudeWrapper.Error{kind: :not_found}}` when no
  session file matches.
  """
  @spec read_session(t(), String.t()) :: {:ok, SessionLog.t()} | {:error, Error.t()}
  def read_session(%__MODULE__{} = h, session_id) when is_binary(session_id) do
    case find_session(h, session_id) do
      {:ok, {path, slug}} -> {:ok, parse_session(path, session_id, slug)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Every assistant text answer in a session, in order.

  Each `:assistant` entry's `message["content"]` is reduced to its text
  blocks (string content is taken verbatim; a content list keeps only
  `"text"` blocks, joined). Entries with no text (tool-use-only turns,
  say) contribute nothing.

      {:ok, log} = ClaudeWrapper.History.read_session(root, id)
      ClaudeWrapper.History.assistant_texts(log)
      #=> ["First answer.", "Second answer."]
  """
  @spec assistant_texts(SessionLog.t()) :: [String.t()]
  def assistant_texts(%SessionLog{entries: entries}) do
    entries
    |> Enum.flat_map(fn
      {:assistant, _} = entry -> [answer_text(entry)]
      _ -> []
    end)
    |> Enum.reject(&(&1 == ""))
  end

  # The non-empty text blocks of an entry, joined. Unlike `Entry.text/1`,
  # an empty text block adds no blank line.
  defp answer_text(entry) do
    for({:text, text} when text != "" <- Entry.content(entry), do: text)
    |> Enum.join("\n")
  end

  @doc """
  The last assistant text answer in a session.

  Returns `{:ok, text}`, or `{:error, :no_answer}` when the session has
  no assistant entry carrying text. Pairs with a `show`/`last` style
  command reconstructing a stored session's answer from disk.

      {:ok, log} = ClaudeWrapper.History.read_session(root, id)
      ClaudeWrapper.History.last_answer(log)
      #=> {:ok, "The answer."}
  """
  @spec last_answer(SessionLog.t()) :: {:ok, String.t()} | {:error, :no_answer}
  def last_answer(%SessionLog{} = log) do
    case List.last(assistant_texts(log)) do
      nil -> {:error, :no_answer}
      text -> {:ok, text}
    end
  end

  @doc """
  Locate the on-disk path and project slug for a session id, searching
  every project directory.

  Returns `{:ok, {path, slug}}` or `{:error, %ClaudeWrapper.Error{kind:
  :not_found}}`.
  """
  @spec find_session(t(), String.t()) ::
          {:ok, {String.t(), String.t()}} | {:error, Error.t()}
  def find_session(%__MODULE__{} = h, session_id) when is_binary(session_id) do
    with {:ok, projects} <- list_projects(h) do
      Enum.find_value(
        projects,
        {:error, Error.new(:not_found, reason: session_id)},
        &session_in_project(h, &1, session_id)
      )
    end
  end

  defp session_in_project(%__MODULE__{} = h, project, session_id) do
    candidate = Path.join([h.root, project.slug, session_id <> ".jsonl"])
    if File.regular?(candidate), do: {:ok, {candidate, project.slug}}
  end

  @doc """
  The newest session recorded for a working directory.

  The project directory is derived with `project_slug/1`, and sessions are
  ordered by their last recorded timestamp, the same ordering as
  `sessions_for_path(history, dir, sort: :recency_desc)`. Sessions with no
  recorded timestamp sort last.

  Options:

    * `:include_empty` -- consider sessions with no `user` or `assistant`
      messages (default `false`, unlike the listing functions: a session
      file holding only bookkeeping lines is rarely the one to resume)

  Returns `{:ok, %SessionSummary{}}`, or `{:error, %ClaudeWrapper.Error{kind:
  :not_found}}` (`:reason` is `dir`) when the directory has no matching
  session.

      {:ok, root} = ClaudeWrapper.History.home()
      {:ok, latest} = ClaudeWrapper.History.latest_session(root, File.cwd!())
      latest.session_id
  """
  @spec latest_session(t(), String.t(), [{:include_empty, boolean()}]) ::
          {:ok, SessionSummary.t()} | {:error, Error.t()}
  def latest_session(%__MODULE__{} = h, dir, opts \\ []) when is_binary(dir) do
    list_opts = [
      include_empty: Keyword.get(opts, :include_empty, false),
      sort: :recency_desc,
      limit: 1
    ]

    case sessions_for_path(h, dir, list_opts) do
      {:ok, [latest]} -> {:ok, latest}
      {:ok, []} -> {:error, Error.new(:not_found, reason: dir)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Resolve a session reference -- a full session id or a unique id prefix --
  to its on-disk path and project slug, searching every project directory.

  An exact id match wins over prefix matches, so a full id that is also a
  prefix of a longer id still resolves to itself. Returns the same shape as
  `find_session/2`; the resolved full id is `Path.basename(path, ".jsonl")`.

    * `{:ok, {path, slug}}` -- exactly one session matches
    * `{:error, %ClaudeWrapper.Error{kind: :ambiguous}}` -- the prefix matches
      more than one session id; `:reason` is the sorted list of matching ids
    * `{:error, %ClaudeWrapper.Error{kind: :not_found}}` -- nothing matches,
      or `ref` is empty (`:reason` is `ref`)

  When the same id exists under more than one project, the first project by
  slug wins, as with `find_session/2`.

      {:ok, root} = ClaudeWrapper.History.home()

      case ClaudeWrapper.History.resolve_session(root, "3f2a") do
        {:ok, {path, _slug}} -> Path.basename(path, ".jsonl")
        {:error, %ClaudeWrapper.Error{kind: :ambiguous, reason: ids}} -> ids
        {:error, %ClaudeWrapper.Error{kind: :not_found}} -> nil
      end
  """
  @spec resolve_session(t(), String.t()) ::
          {:ok, {String.t(), String.t()}} | {:error, Error.t()}
  def resolve_session(%__MODULE__{}, ""), do: {:error, Error.new(:not_found, reason: "")}

  def resolve_session(%__MODULE__{} = h, ref) when is_binary(ref) do
    with {:ok, candidates} <- list_session_files(h) do
      candidates
      |> Enum.filter(fn {id, _path, _slug} -> String.starts_with?(id, ref) end)
      |> pick_match(ref)
    end
  end

  # An exact id wins; otherwise the prefix matches must name one id.
  defp pick_match(matches, ref) do
    case Enum.find(matches, fn {id, _path, _slug} -> id == ref end) do
      {_id, path, slug} -> {:ok, {path, slug}}
      nil -> unique_match(matches, ref)
    end
  end

  defp unique_match([], ref), do: {:error, Error.new(:not_found, reason: ref)}

  defp unique_match([{_id, path, slug} | _] = matches, _ref) do
    case matches |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort() do
      [_one] -> {:ok, {path, slug}}
      ids -> {:error, Error.new(:ambiguous, reason: ids)}
    end
  end

  @doc """
  List `{session_id, path, project_slug}` tuples in project slug then
  filename order. The same id in two projects produces two entries.

  Only regular `.jsonl` files directly inside project directories are
  listed. The scan checks file metadata without reading transcripts, so
  empty and malformed files are included and nested subagent logs are
  skipped. As in `resolve_session/2`, the scan follows symbolic links to
  projects and files. A listed path may therefore point outside the
  history root. Use `list_sessions/2` when you need summaries.

  A missing root returns `{:ok, []}`. Other errors listing the root return
  `{:error, %ClaudeWrapper.Error{kind: :io}}`. The scan skips projects it
  cannot list and entries it cannot stat.

  For example, select one project before reading from saved positions
  keyed by path:

      {:ok, files} = ClaudeWrapper.History.list_session_files(history)

      for {id, path, ^project_slug} <- files do
        position = Map.get(positions, path, %ClaudeWrapper.History.Position{})
        {id, ClaudeWrapper.History.read_chunk(path, position, max_bytes: 65_536)}
      end
  """
  @spec list_session_files(t()) ::
          {:ok, [{String.t(), Path.t(), String.t()}]} | {:error, Error.t()}
  def list_session_files(%__MODULE__{root: root}) do
    case File.ls(root) do
      {:ok, names} ->
        files =
          names
          |> Enum.sort()
          |> Enum.flat_map(fn slug -> session_files_in(Path.join(root, slug), slug) end)

        {:ok, files}

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error, Error.io(reason)}
    end
  end

  defp session_files_in(dir, slug) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.sort()
        |> Enum.map(fn name -> {Path.basename(name, ".jsonl"), Path.join(dir, name), slug} end)
        |> Enum.filter(fn {_id, path, _slug} -> File.regular?(path) end)

      {:error, _} ->
        []
    end
  end

  @doc """
  Parse one transcript line into a `t:entry/0`.

  Returns `:error` for a blank line or one that is not a JSON object. A
  byte that is not valid UTF-8 is replaced instead of losing the record.

      iex> ClaudeWrapper.History.parse_line(~s({"type":"ai-title","aiTitle":"Hi"}))
      {:ok, {:other, "ai-title", %{"type" => "ai-title", "aiTitle" => "Hi"}}}
  """
  @spec parse_line(String.t()) :: {:ok, entry()} | :error
  def parse_line(line) when is_binary(line) do
    case line |> String.replace_invalid() |> decode_line() do
      {:ok, map} -> {:ok, parse_entry(map)}
      :error -> :error
    end
  end

  @typedoc "A record and the byte offset where it starts."
  @type chunk_entry :: %{offset: non_neg_integer(), entry: entry()}

  @doc """
  Read the records appended to a transcript since `position`.

  Call it repeatedly, passing back the returned position, to follow a
  running session. Each call reads only new bytes, and a last line that
  Claude Code has not finished writing is left for the next call. A
  complete line that is not JSON is skipped.

  Returns `{:ok, {:appended, entries, next_position}}` (entries may be
  empty), `{:ok, :truncated}` when the file is now shorter than
  `position`, or `{:ok, :replaced}` when the bytes before `position` are
  not the ones read earlier. After either, start again from
  `%Position{}`. Returns `{:error, %ClaudeWrapper.Error{kind: :io}}` when
  the file cannot be read.

      {:ok, {:appended, entries, position}} =
        ClaudeWrapper.History.read_from(path, %ClaudeWrapper.History.Position{})
  """
  @spec read_from(Path.t(), Position.t()) ::
          {:ok, {:appended, [entry()], Position.t()} | :truncated | :replaced}
          | {:error, Error.t()}
  def read_from(path, %Position{} = position \\ %Position{}) do
    case Follow.read_chunk(path, position, []) do
      {:ok, {:appended, records, next}} -> {:ok, {:appended, Enum.map(records, & &1.entry), next}}
      other -> other
    end
  end

  @doc """
  Like `read_from/2`, but gives each record with its byte offset and can
  stop after about `:max_bytes`.

  A record that would go past `:max_bytes` is left for the next read,
  except that the first one is always returned. Repeat until no records
  come back to reach the end. Pass a record's offset to
  `Position.at_offset/2` to read from it again later.

  ## Options

    * `:max_bytes` - read at most about this many bytes (default: no limit)
  """
  @spec read_chunk(Path.t(), Position.t(), keyword()) ::
          {:ok, {:appended, [chunk_entry()], Position.t()} | :truncated | :replaced}
          | {:error, Error.t()}
  def read_chunk(path, %Position{} = position, opts \\ []),
    do: Follow.read_chunk(path, position, opts)

  @doc """
  A lazy stream of the records Claude Code appends to a transcript.

  Polls with `read_from/2`. The stream does not end on its own unless
  `:idle_timeout` or `:until` is given. It raises
  `ClaudeWrapper.Error` if the file cannot be read. To resume across
  restarts, call `read_from/2` in your own loop and save the position.

  ## Options

    * `:from` - `:end` (default), `:start`, `{:before_end, bytes}`, or a
      `ClaudeWrapper.History.Position`
    * `:interval` - poll interval in ms (default `500`)
    * `:idle_timeout` - end after this many ms without a new record
      (default `:infinity`)
    * `:until` - `fn entry -> boolean end`; end after the first entry for
      which it returns true (that entry is included)
    * `:on_reset` - when the file is truncated or replaced: `:restart`
      (default; read it again from the start), `:emit` (also emit
      `{:reset, :truncated | :replaced}`), or `:halt`

      ClaudeWrapper.History.follow(path,
        until: &match?({:assistant, %{message: %{"stop_reason" => "end_turn"}}}, &1)
      )
  """
  @spec follow(Path.t(), keyword()) :: Enumerable.t()
  def follow(path, opts \\ []), do: Follow.follow(path, opts)

  @doc """
  A lazy stream of a transcript's lines, one `ClaudeWrapper.History.Line`
  at a time, holding only that line in memory.

  Unlike `read_chunk/3` this gives every line as written -- also a blank
  one or one that is not JSON -- with its byte offset and line end, and
  does not check that the file is the one an offset came from. Parse a
  line with `ClaudeWrapper.History.Line.entry/1`. The stream ends at the
  end of the file; an incomplete last line is not given. To read on
  later, start again from the last line's `offset + byte_size(bytes)`.

  Raises `ClaudeWrapper.Error` (`kind: :io`) when enumerated if the file
  cannot be read, or if `:from` is past its end (`reason: :eof`).

  ## Options

    * `:from` - a byte offset (default `0`), or `{:before_end, bytes}` to
      start that many bytes before the end of the file (or at the start
      of a shorter one). From a place inside a line, reading starts at the
      next one.
    * `:max_line_bytes` - cut lines after this many bytes, counting the
      line end (default: no limit; `0` reads as `1`). A cut line is given
      without its line end, and the rest of it is passed over and never
      held in memory.

      path
      |> ClaudeWrapper.History.lines(from: {:before_end, 64 * 1024})
      |> Stream.map(&ClaudeWrapper.History.Line.entry/1)
      |> Enum.flat_map(fn
        {:ok, entry} -> [ClaudeWrapper.History.Entry.turn_end(entry)]
        :error -> []
      end)
  """
  @spec lines(Path.t(), keyword()) :: Enumerable.t(Line.t())
  def lines(path, opts \\ []), do: Lines.stream(path, opts)

  @doc """
  Derive Claude Code's project-directory slug for a filesystem path,
  matching the CLI: the path is canonicalized (best-effort symlink
  resolution) and then every character that is not a letter or digit
  (`/`, `.`, `_`, space, ...) is encoded as `-`.

  This is the reliable way to locate the project directory for a working
  directory -- see `sessions_for_path/3`. Falls back to the expanded path
  when it cannot be canonicalized.

      iex> ClaudeWrapper.History.project_slug("/Users/josh/Code/foo_bar")
      "-Users-josh-Code-foo-bar"
  """
  @spec project_slug(String.t()) :: String.t()
  def project_slug(path) when is_binary(path) do
    path |> canonical_path() |> encode_path_slug()
  end

  # -- project / session summaries -----------------------------------

  defp summarize_project(dir, slug) do
    {count, last_modified} =
      case File.ls(dir) do
        {:ok, names} ->
          names
          |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
          |> Enum.reduce({0, nil}, fn name, {n, latest} ->
            {n + 1, max_mtime(Path.join(dir, name), latest)}
          end)

        {:error, _} ->
          {0, nil}
      end

    {decoded_path, verified?} = decode_slug_anchored(slug)

    %ProjectSummary{
      slug: slug,
      decoded_path: decoded_path,
      decode_verified?: verified?,
      session_count: count,
      last_modified: last_modified
    }
  end

  defp sessions_in_dir(dir) do
    slug = Path.basename(dir)

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.map(fn name ->
          summarize_session(Path.join(dir, name), Path.basename(name, ".jsonl"), slug)
        end)
        |> Enum.reject(&is_nil/1)

      {:error, _} ->
        []
    end
  end

  defp summarize_session(path, session_id, slug) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        acc =
          path
          |> stream_lines()
          |> Enum.reduce(empty_summary_acc(), &fold_summary_line/2)

        %SessionSummary{
          session_id: session_id,
          project_slug: slug,
          message_count: acc.message_count,
          first_timestamp: acc.first_timestamp,
          last_timestamp: acc.last_timestamp,
          title: acc.title,
          first_user_preview: acc.first_user_preview,
          total_cost_usd: acc.total_cost_usd,
          total_tokens: acc.total_tokens,
          size_bytes: size
        }

      {:error, _} ->
        nil
    end
  end

  defp empty_summary_acc do
    %{
      message_count: 0,
      first_timestamp: nil,
      last_timestamp: nil,
      title: nil,
      first_user_preview: nil,
      total_cost_usd: nil,
      total_tokens: nil
    }
  end

  defp fold_summary_line(line, acc) do
    case decode_line(line) do
      {:ok, map} -> acc |> apply_summary_type(map) |> track_timestamps(map)
      :error -> acc
    end
  end

  defp apply_summary_type(acc, %{"type" => "user"} = map) do
    acc = %{acc | message_count: acc.message_count + 1}

    if acc.first_user_preview == nil do
      %{acc | first_user_preview: user_text_preview(map)}
    else
      acc
    end
  end

  defp apply_summary_type(acc, %{"type" => "assistant"} = map) do
    usage = get_in(map, ["message", "usage"]) || %{}

    %{
      acc
      | message_count: acc.message_count + 1,
        total_cost_usd: add_cost(acc.total_cost_usd, usage),
        total_tokens: add_tokens(acc.total_tokens, usage)
    }
  end

  defp apply_summary_type(acc, %{"type" => "ai-title"} = map) do
    case map["aiTitle"] || map["title"] do
      t when is_binary(t) and t != "" -> %{acc | title: t}
      _ -> acc
    end
  end

  defp apply_summary_type(acc, _map), do: acc

  defp track_timestamps(acc, map) do
    case map["timestamp"] do
      ts when is_binary(ts) ->
        %{acc | first_timestamp: acc.first_timestamp || ts, last_timestamp: ts}

      _ ->
        acc
    end
  end

  # Interactive Claude Code transcripts persist token usage but not cost,
  # so `total_cost_usd` is nil for virtually every real session. Kept for
  # the rare transcript that does carry a `total_cost_usd`.
  defp add_cost(current, usage) do
    case usage["total_cost_usd"] do
      c when is_number(c) -> (current || 0.0) + c
      _ -> current
    end
  end

  # Sum only throughput tokens: fresh input, output, and cache *creation*
  # (first-time processing of context). cache_read_input_tokens is
  # deliberately excluded -- it re-counts context already tallied on the
  # turn it was cached, so including it inflates a long session 10-100x
  # (re-reads dominate) and makes the total track conversation length
  # rather than work done.
  defp add_tokens(current, usage) do
    sum =
      ["input_tokens", "output_tokens", "cache_creation_input_tokens"]
      |> Enum.reduce(0, fn k, t ->
        case usage[k] do
          n when is_integer(n) -> t + n
          _ -> t
        end
      end)

    if sum > 0, do: (current || 0) + sum, else: current
  end

  defp user_text_preview(%{"message" => %{"content" => content}}) do
    raw =
      cond do
        is_binary(content) ->
          content

        is_list(content) ->
          content |> Enum.map(&text_block/1) |> Enum.reject(&(&1 == "")) |> Enum.join(" ")

        true ->
          ""
      end

    one_line =
      raw
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")

    cond do
      one_line == "" ->
        nil

      String.length(one_line) > @preview_chars ->
        String.slice(one_line, 0, @preview_chars) <> "..."

      true ->
        one_line
    end
  end

  defp user_text_preview(_), do: nil

  defp text_block(%{"type" => "text", "text" => t}) when is_binary(t), do: t
  defp text_block(_), do: ""

  # -- full session parse --------------------------------------------

  defp parse_session(path, session_id, slug) do
    entries =
      path
      |> stream_lines()
      |> Enum.map(&decode_line/1)
      |> Enum.flat_map(fn
        {:ok, map} -> [parse_entry(map)]
        :error -> []
      end)

    %SessionLog{session_id: session_id, project_slug: slug, entries: entries}
  end

  defp parse_entry(%{"type" => "user"} = map) do
    {:user,
     %{
       uuid: map["uuid"],
       timestamp: map["timestamp"],
       cwd: map["cwd"],
       git_branch: map["gitBranch"],
       message: Map.get(map, "message"),
       rest: Map.drop(map, ~w(type uuid timestamp cwd gitBranch message))
     }}
  end

  defp parse_entry(%{"type" => "assistant"} = map) do
    {:assistant,
     %{
       uuid: map["uuid"],
       timestamp: map["timestamp"],
       message: Map.get(map, "message"),
       rest: Map.drop(map, ~w(type uuid timestamp message))
     }}
  end

  defp parse_entry(map) do
    {:other, to_string(Map.get(map, "type", "")), map}
  end

  # -- slug encode / decode ------------------------------------------

  # Claude Code sanitizes the absolute path into a directory name by
  # replacing every character that is not a letter or digit with `-` --
  # not just `/` and `.` but `_`, spaces, and any other separator too.
  # Match that exactly, or the derived slug won't find sessions for paths
  # that contain underscores (e.g. `claude_wrapper_ex` -> the real dir is
  # `...-claude-wrapper-ex`, not `...-claude_wrapper_ex`).
  defp encode_path_slug(path), do: String.replace(path, ~r/[^A-Za-z0-9]/, "-")

  # Decode a slug back to a path, anchoring on the real filesystem to
  # disambiguate literal hyphens in directory names. Returns
  # `{decoded_path, verified?}`.
  defp decode_slug_anchored(slug) do
    body = String.replace_prefix(slug, "-", "")

    case String.split(body, "-") do
      [first | rest] -> walk_segments(rest, "/", first, true)
      [] -> {"/", true}
    end
  end

  defp walk_segments([], built, current, verified?) do
    {Path.join(built, current), verified?}
  end

  defp walk_segments([next | rest], built, current, verified?) do
    hyphen = current <> "-" <> next

    if File.exists?(Path.join(built, hyphen)) do
      walk_segments(rest, built, hyphen, verified?)
    else
      verified? = verified? and File.exists?(Path.join(built, current))
      walk_segments(rest, Path.join(built, current), next, verified?)
    end
  end

  # Best-effort canonicalization: absolutize, then resolve symlinks
  # component by component (handles e.g. /var -> /private/var on macOS).
  defp canonical_path(path), do: path |> Path.expand() |> follow_links(0)

  defp follow_links(path, hops) when hops > @max_link_hops, do: path

  defp follow_links(path, hops) do
    path
    |> Path.split()
    |> Enum.reduce("/", fn seg, acc -> resolve_segment(seg, acc, hops) end)
  end

  defp resolve_segment("/", acc, _hops), do: acc

  defp resolve_segment(seg, acc, hops) do
    candidate = Path.join(acc, seg)

    case File.read_link(candidate) do
      {:ok, target} -> follow_links(Path.expand(resolve_target(target, acc)), hops + 1)
      _ -> candidate
    end
  end

  defp resolve_target(target, acc) do
    if Path.type(target) == :absolute, do: target, else: Path.join(acc, target)
  end

  # -- shared list helpers -------------------------------------------

  defp session_dirs(%__MODULE__{} = h, nil) do
    with {:ok, projects} <- list_projects(h, include_empty: true) do
      {:ok, Enum.map(projects, &Path.join(h.root, &1.slug))}
    end
  end

  defp session_dirs(%__MODULE__{} = h, slug) when is_binary(slug),
    do: {:ok, [Path.join(h.root, slug)]}

  defp maybe_drop_empty(items, true, _count_fun), do: items
  defp maybe_drop_empty(items, false, count_fun), do: Enum.reject(items, &(count_fun.(&1) == 0))

  defp sort_projects(items, :name_asc), do: Enum.sort_by(items, & &1.slug)

  defp sort_projects(items, :recency_desc) do
    Enum.sort(items, fn a, b -> recency_desc(a.last_modified, b.last_modified, a.slug, b.slug) end)
  end

  defp sort_sessions(items, :name_asc), do: Enum.sort_by(items, & &1.session_id)

  defp sort_sessions(items, :recency_desc) do
    Enum.sort(items, fn a, b ->
      recency_desc(a.last_timestamp, b.last_timestamp, a.session_id, b.session_id)
    end)
  end

  # `a` precedes `b` when it is more recent. nil sorts to the tail.
  defp recency_desc(nil, nil, a_tie, b_tie), do: a_tie <= b_tie
  defp recency_desc(nil, _b, _a_tie, _b_tie), do: false
  defp recency_desc(_a, nil, _a_tie, _b_tie), do: true

  defp recency_desc(a, b, a_tie, b_tie) do
    case compare_recency(a, b) do
      :gt -> true
      :lt -> false
      :eq -> a_tie <= b_tie
    end
  end

  defp compare_recency(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b)

  defp compare_recency(a, b) when is_binary(a) and is_binary(b) do
    cond do
      a > b -> :gt
      a < b -> :lt
      true -> :eq
    end
  end

  defp paginate(items, opts) do
    items = Enum.drop(items, Keyword.get(opts, :offset, 0))

    case Keyword.get(opts, :limit) do
      nil -> items
      limit when is_integer(limit) -> Enum.take(items, limit)
    end
  end

  # -- io helpers ----------------------------------------------------

  defp stream_lines(path), do: File.stream!(path)

  defp decode_line(line) do
    case String.trim(line) do
      "" -> :error
      trimmed -> Jason.decode(trimmed) |> normalize_decode()
    end
  end

  defp normalize_decode({:ok, map}) when is_map(map), do: {:ok, map}
  defp normalize_decode(_), do: :error

  defp max_mtime(path, latest) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} when is_integer(mtime) ->
        dt = DateTime.from_unix!(mtime)
        if latest == nil or DateTime.compare(dt, latest) == :gt, do: dt, else: latest

      _ ->
        latest
    end
  end
end
