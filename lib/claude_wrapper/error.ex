defmodule ClaudeWrapper.Error do
  @moduledoc """
  Canonical error type for ClaudeWrapper.

  Every operational failure in this library is returned as
  `{:error, %ClaudeWrapper.Error{}}` and can also be raised (it is a
  proper exception). Branch on the `:kind` atom for the failure
  category; the `:reason` field plus the dedicated `:exit_code` /
  `:stdout` / `:stderr` fields carry the details.

      case ClaudeWrapper.query("hi") do
        {:ok, result} -> result
        {:error, %ClaudeWrapper.Error{kind: :max_turns_exceeded}} -> :hit_limit
        {:error, %ClaudeWrapper.Error{kind: :command_failed, exit_code: code}} -> code
      end

  The variant set mirrors the Rust `claude-wrapper` `Error` enum.

  ## Kinds

    * `:invalid_session_observer` -- observed execution needs
      `session_observer: {local_pid, reference}`
    * `:invalid_rate_limit_observer` -- observed execution needs
      `rate_limit_observer: {local_pid, reference}`
    * `:observation_unsupported` -- the configured runner does not implement
      observed one-shot execution (`:reason` is the runner module)
    * `:invalid_execution_observer` -- evidenced execution needs
      `execution_observer: {local_pid, reference}`
    * `:invalid_runner_options` -- runner options were rejected before
      spawning: an invalid or unknown option (`:reason` is `{key, value}` or
      `{:unknown, key}`), or a path that cannot honor runner options
      (`:reason` is `{:unsupported_mode, mode}`, where `mode` is
      `:command`, `:raw` or `:duplex`)
    * `:evidence_unsupported` -- the runner, or the dependency behind it,
      cannot provide evidenced execution; rejected before spawning
      (`:reason` is `%{runner:, reason:}`)
    * `:output_limit` -- an output bound cancelled an evidenced run
      (`:reason` is `%{limit: :max_output_bytes | :observer_overflow,
      max_output_bytes:}`); partial output is in the execution evidence
    * `:invalid_run_options` -- `ClaudeWrapper.Run.start/3` got an invalid
      run option (`:reason` is `{key, value}` or `{:duplicate, key}`)
    * `:cancelled` -- an evidenced run was cancelled through
      `ClaudeWrapper.Run.cancel/2`, by its owner exiting, or by a non-normal
      exit signal to the run process; the execution evidence records
      `reason: :cancelled`
    * Evidenced runner callback raises, throws and catchable exits are `:io`
      with `:reason` `{:runner_failed, kind, reason}`. Collector observer
      failures use `{:observer_failed, kind, reason}`; helper death uses
      `{:helper_down, reason}`. In `ClaudeWrapper.Run`, a run process that
      could not be started after preflight uses `{:run_start_failed, reason}`,
      and an execution process that exited without reporting, while not
      cancelling, uses `{:run_down, reason}`. A failure converting the
      runner's outcome into a reply uses `{:reply_failed, kind, reason}`.
      Terminal evidence retains available partial facts without claiming
      unknown native cleanup.
    * `:unsupported_command` -- an operation the native CLI cannot perform
    * `:binary_not_found` -- the `claude` binary could not be launched
    * `:command_failed` -- the CLI exited non-zero (`:exit_code`,
      `:stdout`, `:stderr`)
    * `:io` -- an OS/IO error launching or talking to the CLI
      (`:reason`)
    * `:timeout` -- the call exceeded its timeout (`:reason` is the
      timeout in ms)
    * `:json` -- the CLI output could not be decoded as JSON
      (`:reason`, optional `:stdout`)
    * `:max_turns_exceeded` -- the CLI stopped at its `--max-turns`
      limit. `:reason` is a `%{cap:, cost_usd:, num_turns:,
      session_id:}` map (any field may be `nil`); `:cap` is the
      configured turn limit and `:session_id` can resume the run
    * `:max_budget_exceeded` -- the CLI stopped at its
      `--max-budget-usd` spend cap (subtype `error_max_budget_usd`).
      Distinct from `:budget_exceeded`, which is the client-side
      `ClaudeWrapper.Budget` tracker. `:reason` is a `%{cap:,
      cost_usd:, num_turns:, session_id:}` map (any field may be
      `nil`); `:cap` is the reported cap, not the actual spend, since
      claude checks the budget post-hoc and a run can overspend before
      tripping
    * `:api_error` -- the turn ended on an API error the CLI reported in
      its result (`terminal_reason: "api_error"`). `:reason` is a
      `%{status:, category:, api_error:, message:, num_turns:,
      session_id:, cost_usd:}` map. `:category` is `:rate_limit` (429),
      `:overloaded` (529), `:server_error` (other 5xx), `:connection` (no
      HTTP status, e.g. a refused connection) or `:client_error` (other
      4xx). A 401 is returned as `:auth` with reason `:invalid_credentials`
    * `:argument_list_too_long` -- the CLI's argv would exceed the
      platform limit, so nothing was spawned. `:reason` is `%{scope:,
      bytes:, limit:}`; `:scope` is `:argument` (one string over Linux's
      128 KiB per-string limit) or `:total` (argv plus environment over
      `ARG_MAX`)
    * `:version_mismatch` -- the CLI is older than a required minimum
      (`:reason` is `%{found:, minimum:}`)
    * `:invalid_version` -- a version string could not be parsed
      (`:reason` is the original string)
    * `:budget_exceeded` -- a client-side budget ceiling was hit
      (`:reason` is `%{total_usd:, max_usd:}`)
    * `:dangerous_not_allowed` -- a bypass query was attempted without
      the opt-in env var (`:reason` is the env var name)
    * `:duplex_closed` -- the duplex session port was already closed
    * `:turn_in_flight` -- a turn is already running on the session
    * `:duplex_control_failed` -- the CLI answered a duplex control
      request with an error (`:reason` is its message)
    * `:terminated` -- the session terminated while a turn was pending
    * `:cannot_defer_again` -- a deferred permission or control request
      was answered with `:defer` again
    * `:no_session` -- a REPL helper was used with no active session
    * `:not_found` -- a requested resource does not exist (`:reason`
      identifies it)
    * `:ambiguous` -- a reference matched more than one resource, e.g. a
      session id prefix in `ClaudeWrapper.History.resolve_session/2`
      (`:reason` is the sorted list of matching ids). Elixir-only for now;
      the Rust crate has no equivalent variant yet
    * `:already_exists` -- a create-new target already exists
      (`:reason`)
    * `:invalid_stem` -- an invalid file stem / identifier (`:reason`)
    * `:no_home` -- the user home directory could not be determined
    * `:invalid_settings_json` -- a settings file is not valid JSON
      (`:reason` is `%{path:, error:}`)
    * `:settings_read_error` -- a settings file could not be read
      (`:reason` is `%{path:, error:}`)
    * `:not_a_git_repo` -- a path is not inside a git repo (`:reason`
      is the path)
    * `:git_failed` -- a `git` invocation failed (`:reason`)
    * `:git_unavailable` -- the `git` binary is not available
      (`:reason`)
    * `:invalid_tool_pattern` -- a tool pattern failed validation
      (`:reason` is the specific problem)
    * `:auth` -- an authentication failure, classified into `:reason`
      (see `t:ClaudeWrapper.Auth.auth_error_kind/0`)
    * `:invalid_render` -- a `ClaudeWrapper.Structured` module's `render/1`
      returned a value that was neither a `%ClaudeWrapper.Prompt{}` nor a
      string (`:reason` is the offending return value)
    * `:no_structured_output` -- a `ClaudeWrapper.Structured` run produced a
      result with no structured output, i.e. no `--json-schema` took effect
      (`:reason` is the `%ClaudeWrapper.Result{}`)
    * `:structured_result_error` -- a structured result was a native error
      (`is_error: true`) (`:reason` is the `%ClaudeWrapper.Result{}`)
    * `:invalid_structured_output` -- a result's structured output was
      neither a JSON object nor an array (`:reason` is the
      `%ClaudeWrapper.Result{}`)
    * `:invalid_parse_result` -- a structured parser returned neither
      `{:ok, _}` nor `{:error, _}` (`:reason` is the returned value)
  """

  @type kind ::
          :invalid_session_observer
          | :invalid_rate_limit_observer
          | :observation_unsupported
          | :invalid_execution_observer
          | :invalid_runner_options
          | :evidence_unsupported
          | :output_limit
          | :cancelled
          | :invalid_run_options
          | :binary_not_found
          | :unsupported_command
          | :command_failed
          | :io
          | :timeout
          | :json
          | :max_turns_exceeded
          | :max_budget_exceeded
          | :api_error
          | :argument_list_too_long
          | :version_mismatch
          | :invalid_version
          | :budget_exceeded
          | :dangerous_not_allowed
          | :duplex_closed
          | :turn_in_flight
          | :duplex_control_failed
          | :terminated
          | :cannot_defer_again
          | :no_session
          | :not_found
          | :ambiguous
          | :already_exists
          | :invalid_stem
          | :no_home
          | :invalid_settings_json
          | :settings_read_error
          | :not_a_git_repo
          | :git_failed
          | :git_unavailable
          | :invalid_tool_pattern
          | :auth
          | :invalid_render
          | :no_structured_output
          | :structured_result_error
          | :invalid_structured_output
          | :invalid_parse_result

  @type t :: %__MODULE__{
          kind: kind(),
          message: String.t() | nil,
          reason: term(),
          exit_code: integer() | nil,
          stdout: String.t() | nil,
          stderr: String.t() | nil
        }

  defexception [:kind, :message, :reason, :exit_code, :stdout, :stderr]

  @impl true
  def exception(opts) when is_list(opts) do
    %__MODULE__{
      kind: Keyword.fetch!(opts, :kind),
      message: opts[:message],
      reason: opts[:reason],
      exit_code: opts[:exit_code],
      stdout: opts[:stdout],
      stderr: opts[:stderr]
    }
  end

  @impl true
  def message(%__MODULE__{message: msg}) when is_binary(msg), do: msg
  def message(%__MODULE__{} = error), do: default_message(error)

  @doc """
  Build an error of `kind`, with optional `:message`, `:reason`,
  `:exit_code`, `:stdout`, `:stderr`.
  """
  @spec new(kind(), keyword()) :: t()
  def new(kind, opts \\ []) when is_atom(kind), do: exception([{:kind, kind} | opts])

  @doc "A `:command_failed` error from a non-zero CLI exit."
  @spec command_failed(integer(), String.t(), String.t() | nil) :: t()
  def command_failed(exit_code, stdout, stderr \\ nil) do
    %__MODULE__{kind: :command_failed, exit_code: exit_code, stdout: stdout, stderr: stderr}
  end

  @doc "A `:timeout` error (`ms` is the elapsed timeout)."
  @spec timeout(non_neg_integer()) :: t()
  def timeout(ms), do: %__MODULE__{kind: :timeout, reason: ms}

  @doc "A `:json` decode error, optionally carrying the raw `stdout`."
  @spec json(term(), String.t() | nil) :: t()
  def json(reason, stdout \\ nil), do: %__MODULE__{kind: :json, reason: reason, stdout: stdout}

  @doc "An `:io` error wrapping an underlying reason."
  @spec io(term()) :: t()
  def io(reason), do: %__MODULE__{kind: :io, reason: reason}

  # --- default messages ---------------------------------------------

  defp default_message(%{kind: :unsupported_command, reason: :setup_token_from_stdin}),
    do:
      "the CLI cannot configure a supplied token through stdin; choose an explicit supported authentication flow"

  defp default_message(%{kind: :invalid_session_observer}),
    do: "session_observer must be a {local_pid, reference} pair"

  defp default_message(%{kind: :invalid_rate_limit_observer}),
    do: "rate_limit_observer must be a {local_pid, reference} pair"

  defp default_message(%{kind: :observation_unsupported, reason: runner}),
    do: "runner #{inspect(runner)} does not support observed execution"

  defp default_message(%{kind: :invalid_execution_observer}),
    do: "execution_observer must be a {local_pid, reference} pair"

  defp default_message(%{kind: :invalid_runner_options, reason: reason}),
    do: "invalid runner options: #{inspect(reason)}"

  defp default_message(%{kind: :evidence_unsupported, reason: reason}),
    do: "evidenced execution is unsupported: #{inspect(reason)}"

  defp default_message(%{kind: :output_limit, reason: reason}),
    do: "claude output exceeded a bound: #{inspect(reason)}"

  defp default_message(%{kind: :cancelled}), do: "the run was cancelled"

  defp default_message(%{kind: :invalid_run_options, reason: reason}),
    do: "invalid run option: #{inspect(reason)}"

  defp default_message(%{kind: :binary_not_found, reason: bin}),
    do: "claude binary not found: #{inspect(bin)}"

  defp default_message(%{kind: :command_failed, exit_code: code}),
    do: "claude exited with status #{code}"

  defp default_message(%{kind: :io, reason: reason}),
    do: "i/o error running claude: #{inspect(reason)}"

  defp default_message(%{kind: :timeout, reason: ms}),
    do: "claude timed out after #{ms}ms"

  defp default_message(%{kind: :json}),
    do: "could not decode claude JSON output"

  defp default_message(%{kind: :max_turns_exceeded, reason: %{cap: cap}}) when not is_nil(cap),
    do: "claude hit the --max-turns cap of #{cap}"

  defp default_message(%{kind: :max_turns_exceeded}),
    do: "claude reached its maximum number of turns"

  defp default_message(%{kind: :max_budget_exceeded, reason: %{cap: cap}}) when not is_nil(cap),
    do:
      "claude hit the --max-budget-usd cap of $#{:erlang.float_to_binary(cap * 1.0, decimals: 2)}"

  defp default_message(%{kind: :max_budget_exceeded}),
    do: "claude reached its maximum budget"

  defp default_message(%{kind: :api_error, reason: %{category: category, status: status}})
       when is_integer(status),
       do: "claude's turn ended on an API error (#{status}, #{category})"

  defp default_message(%{kind: :api_error, reason: %{category: category}}),
    do: "claude's turn ended on an API error (#{category})"

  defp default_message(%{
         kind: :argument_list_too_long,
         reason: %{scope: scope, bytes: b, limit: l}
       }),
       do: "claude's argument list is too long (#{scope}: #{b} bytes, limit #{l})"

  defp default_message(%{kind: :version_mismatch, reason: %{found: found, minimum: min}}),
    do: "claude #{found} is older than the required minimum #{min}"

  defp default_message(%{kind: :invalid_version, reason: original}),
    do: "invalid version string: #{inspect(original)}"

  defp default_message(%{kind: :budget_exceeded, reason: %{total_usd: total, max_usd: max}}),
    do: "budget exceeded: $#{total} spent of $#{max} ceiling"

  defp default_message(%{kind: :dangerous_not_allowed, reason: env}),
    do: "dangerous operations require #{env}=1"

  defp default_message(%{kind: :duplex_closed}), do: "the duplex session is closed"
  defp default_message(%{kind: :turn_in_flight}), do: "a turn is already in flight"

  defp default_message(%{kind: :duplex_control_failed, reason: reason}),
    do: "duplex control message failed: #{inspect(reason)}"

  defp default_message(%{kind: :terminated}), do: "the session terminated with a turn pending"

  defp default_message(%{kind: :cannot_defer_again}),
    do: "a deferred permission cannot defer again"

  defp default_message(%{kind: :no_session}), do: "no active session"

  defp default_message(%{kind: :not_found, reason: reason}) when not is_nil(reason),
    do: "not found: #{inspect(reason)}"

  defp default_message(%{kind: :not_found}), do: "not found"

  defp default_message(%{kind: :ambiguous, reason: [_ | _] = ids}),
    do: "ambiguous: #{length(ids)} matches: #{Enum.join(ids, ", ")}"

  defp default_message(%{kind: :ambiguous}), do: "ambiguous reference"
  defp default_message(%{kind: :already_exists, reason: r}), do: "already exists: #{inspect(r)}"
  defp default_message(%{kind: :invalid_stem, reason: r}), do: "invalid identifier: #{inspect(r)}"
  defp default_message(%{kind: :no_home}), do: "could not determine the user home directory"

  defp default_message(%{kind: :invalid_settings_json, reason: %{path: path}}),
    do: "settings file is not valid JSON: #{path}"

  defp default_message(%{kind: :settings_read_error, reason: %{path: path}}),
    do: "could not read settings file: #{path}"

  defp default_message(%{kind: :not_a_git_repo, reason: path}),
    do: "not a git repository: #{path}"

  defp default_message(%{kind: :git_failed, reason: reason}),
    do: "git failed: #{inspect(reason)}"

  defp default_message(%{kind: :git_unavailable}), do: "the git binary is not available"

  defp default_message(%{kind: :invalid_tool_pattern, reason: reason}),
    do: "invalid tool pattern: #{inspect(reason)}"

  defp default_message(%{kind: :auth, reason: reason}),
    do: "authentication error: #{inspect(reason)}"

  defp default_message(%{kind: :invalid_render, reason: value}),
    do: "Structured render/1 returned #{inspect(value)}; expected a Prompt or a string"

  defp default_message(%{kind: :no_structured_output}),
    do: "the result carried no structured_output (no JSON schema took effect)"

  defp default_message(%{kind: :structured_result_error, reason: %{extra: extra}}),
    do: "the structured result was a native error (subtype #{inspect(extra["subtype"])})"

  defp default_message(%{kind: :invalid_structured_output}),
    do: "the result's structured_output was neither a JSON object nor an array"

  defp default_message(%{kind: :invalid_parse_result, reason: value}),
    do: "Structured parser returned #{inspect(value)}; expected {:ok, _} or {:error, _}"

  defp default_message(%{kind: kind}), do: "claude_wrapper error: #{kind}"
end
