defmodule Claudew.Sessions do
  @moduledoc """
  Resolve a session reference given on the command line.

  A reference is a full session id, a unique id prefix, or `latest` (the
  most recently active session for the working directory). `nil` means
  `latest`.
  """

  alias ClaudeWrapper.History
  alias ClaudeWrapper.History.SessionSummary

  @type resolved :: %{id: String.t(), path: String.t(), slug: String.t()}

  @spec resolve(History.t(), String.t() | nil, String.t()) ::
          {:ok, resolved()} | {:error, term()}
  def resolve(history, ref, cwd) when ref in [nil, "latest", "last"] do
    with {:ok, sessions} <- History.sessions_for_path(history, cwd, sort: :recency_desc) do
      case sessions do
        [%SessionSummary{} = s | _] -> found(history, s.session_id)
        [] -> {:error, {:no_session, cwd}}
      end
    end
  end

  def resolve(history, ref, _cwd) do
    case History.find_session(history, ref) do
      {:ok, {path, slug}} -> {:ok, %{id: ref, path: path, slug: slug}}
      {:error, _} -> by_prefix(history, ref)
    end
  end

  defp by_prefix(history, ref) do
    with {:ok, sessions} <- History.list_sessions(history) do
      case Enum.filter(sessions, &String.starts_with?(&1.session_id, ref)) do
        [one] -> found(history, one.session_id)
        [] -> {:error, ClaudeWrapper.Error.new(:not_found, reason: ref)}
        many -> {:error, {:ambiguous, ref, Enum.map(many, & &1.session_id)}}
      end
    end
  end

  defp found(history, id) do
    with {:ok, {path, slug}} <- History.find_session(history, id) do
      {:ok, %{id: id, path: path, slug: slug}}
    end
  end
end
