defmodule Sagents.FileSystemServer do
  @moduledoc """
  GenServer managing virtual filesystem with debounce-based auto-persistence.

  Manages file storage in GenServer state and handles per-file debounce timers.

  This server is designed to outlive AgentServer crashes when supervised with
  `:rest_for_one` strategy, providing crash resilience.

  ## Supervision

  FileSystemServer should be the first child in an AgentSupervisor with
  `:rest_for_one` strategy. This ensures that if AgentServer crashes,
  FileSystemServer survives and preserves all filesystem state.

  ## Graceful Shutdown

  FileSystemServer traps exits to ensure graceful shutdown. When the process
  terminates (via supervisor shutdown or any other reason), it automatically
  flushes all pending debounced writes to persistence before terminating.

  ## Configuration

  - `:scope_key` - Scope identifier (required) - Can be any unique term
    - Tuple format: `{:user, 123}`, `{:agent, "uuid"}`, `{:project, id}`
    - UUID string: `"550e8400-e29b-41d4-a716-446655440000"`
    - Database ID: `"12345"`
  - `:configs` - List of FileSystemConfig structs (optional, default: [])

  Subscribers receive events via direct `send/2`. Use
  `FileSystemServer.subscribe/1` from the subscribing process to enroll

  ## Examples

      # Memory-only filesystem with tuple scope
      {:ok, pid} = start_link(scope_key: {:user, 123})

      # Memory-only filesystem with UUID
      {:ok, pid} = start_link(scope_key: "550e8400-e29b-41d4-a716-446655440000")

      # Memory-only filesystem with database ID
      {:ok, pid} = start_link(scope_key: 789)

      # With disk persistence (tuple scope)
      {:ok, config} = FileSystemConfig.new(%{
        base_directory: "Memories",
        persistence_module: Sagents.FileSystem.Persistence.Disk,
        debounce_ms: 5000,
        storage_opts: [path: "/data/users/123"]
      })
      {:ok, pid} = start_link(
        scope_key: {:user, 123},
        configs: [config]
      )
  """

  use GenServer
  use Sagents.Publisher, state_field: :publisher
  require Logger

  alias Sagents.FileSystem.FileSystemState
  alias Sagents.FileSystem.FileSystemConfig
  alias Sagents.FileSystem.FileEntry
  alias Sagents.ProcessRegistry
  alias Sagents.Publisher

  # ======================================================================
  # Client API
  # ======================================================================

  @doc """
  Start FileSystemServer for a scope.

  ## Options

  - `:scope_key` - Scope identifier (required) - Can be any term that uniquely identifies the scope
    - Tuple: `{:user, 123}`, `{:agent, uuid}`, `{:project, id}`
    - UUID: `"550e8400-e29b-41d4-a716-446655440000"`
    - Database ID: `12345` or `"12345"`
  - `:configs` - List of FileSystemConfig structs (optional, default: [])
  - `:initial_subscribers` - List of `{channel, pid}` or `{channel, pid, opts}`
    tuples seeded as subscribers before `init/1` returns. The only valid
    channel today is `:main`. Use this when the caller wants subscribe + start
    to be atomic. `opts` accepts `:tag` / `:tagged`; see `subscribe/2`.
    Default: `[]`.

  ## Examples

      # Memory-only filesystem with tuple scope
      {:ok, pid} = start_link(scope_key: {:user, 123})

      # Memory-only filesystem with UUID
      {:ok, pid} = start_link(scope_key: "550e8400-e29b-41d4-a716-446655440000")

      # Memory-only filesystem with database ID
      {:ok, pid} = start_link(scope_key: 789)

      # With disk persistence
      {:ok, config} = FileSystemConfig.new(%{
        base_directory: "Memories",
        persistence_module: Sagents.FileSystem.Persistence.Disk,
        debounce_ms: 5000,
        storage_opts: [path: "/data/users/123"]
      })
      {:ok, pid} = start_link(
        scope_key: {:user, 123},
        configs: [config]
      )
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    scope_key = Keyword.fetch!(opts, :scope_key)
    GenServer.start_link(__MODULE__, opts, name: get_name(scope_key))
  end

  @doc """
  Child spec for starting under a supervisor.
  """
  def child_spec(opts) do
    scope_key = Keyword.fetch!(opts, :scope_key)

    %{
      id: {:filesystem_server, scope_key},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      # Allow 5s for graceful shutdown (flushing pending writes)
      shutdown: 5_000
    }
  end

  @doc """
  Get the FileSystemServer PID by scope key.

  The scope_key can be any term that uniquely identifies the filesystem scope.
  Common patterns include tuples like `{:user, 123}`, UUIDs like
  `"550e8400-e29b-41d4-a716-446655440000"`, or database IDs like `12345`.

  Returns `nil` when no FileSystemServer is registered for `scope_key`.

  Raises `Sagents.RegistryUnavailableError` when this node's registry cannot
  answer at all, which happens while the node is starting and while it drains
  during a rolling deploy. `nil` there would be indistinguishable from "not
  running", and callers act on that by starting a server. Use `fetch_pid/1` on
  request paths, where the condition is a value rather than a raise.
  """
  @spec whereis(term()) :: pid() | nil
  def whereis(scope_key) do
    case fetch_pid(scope_key) do
      {:ok, pid} ->
        pid

      {:error, :not_running} ->
        nil

      {:error, :registry_unavailable} ->
        raise Sagents.RegistryUnavailableError, operation: :"FileSystemServer.whereis/1"
    end
  end

  @doc """
  Get the FileSystemServer pid for `scope_key`, without raising.

  The three outcomes are kept distinct on purpose:

  - `{:ok, pid}` - a FileSystemServer is running
  - `{:error, :not_running}` - the registry answered, nothing is registered
  - `{:error, :registry_unavailable}` - this node's registry could not answer

  Prefer this over `whereis/1` anywhere a web request can reach. See
  `docs/deployment.md`.
  """
  @spec fetch_pid(term()) :: {:ok, pid()} | {:error, :not_running | :registry_unavailable}
  def fetch_pid(scope_key) do
    case ProcessRegistry.fetch({:filesystem_server, scope_key}) do
      {:ok, pid} -> {:ok, pid}
      {:error, :not_registered} -> {:error, :not_running}
      {:error, :registry_unavailable} = error -> error
    end
  end

  @doc """
  Get the scope key for a FileSystemServer PID.

  Returns the scope_key that was used to start the server.
  """
  @spec get_scope(pid()) :: {:ok, term()} | {:error, term()}
  def get_scope(pid) when is_pid(pid) do
    GenServer.call(pid, :get_scope)
  end

  @doc """
  Get the via tuple name for a scope key.

  The scope_key can be any term that uniquely identifies the scope.
  Common patterns include tuples like `{:user, 123}` or strings like `"agent-abc"`.
  """
  def get_name(scope_key) do
    ProcessRegistry.via_tuple({:filesystem_server, scope_key})
  end

  # The `get_state/1` function is available to aid in testing and not intended as a general public API.
  @doc false
  @spec get_state(term()) :: FileSystemState.t()
  def get_state(scope_key) do
    GenServer.call(get_name(scope_key), :get_state)
  end

  @doc """
  Write content to a file path.

  For existing files, preserves existing metadata (created_at, etc.)
  and only updates content-related fields. For new files, creates a fresh entry.

  Returns the updated FileEntry on success.

  ## Options

  - `:mime_type` - MIME type string

  ## Examples

      iex> {:ok, entry} = write_file({:user, 123}, "/tmp/notes.txt", "Hello")
      iex> entry.content
      "Hello"
  """
  @spec write_file(term(), String.t(), String.t(), keyword()) ::
          {:ok, FileEntry.t()} | {:error, term()}
  def write_file(scope_key, path, content, opts \\ []) do
    GenServer.call(get_name(scope_key), {:write_file, path, content, opts})
  end

  @doc """
  Read a file entry from filesystem with lazy loading.

  Returns the full FileEntry struct with content loaded. Application code
  can use all fields; the LLM tool layer extracts `.content` for the model.

  ## Returns

  - `{:ok, %FileEntry{}}` - Full file entry with content loaded
  - `{:error, :enoent}` - File doesn't exist
  - `{:error, reason}` - Other errors (permission, load failure, etc.)

  ## Examples

      iex> {:ok, entry} = read_file({:user, 123}, "/Memories/notes.txt")
      iex> entry.content
      "My notes..."
  """
  @spec read_file(term(), String.t()) :: {:ok, FileEntry.t()} | {:error, term()}
  def read_file(scope_key, path) do
    GenServer.call(get_name(scope_key), {:read_file, path})
  end

  @doc """
  Delete file or directory from filesystem.

  If file was persisted, it's also removed from storage immediately (no debounce).
  """
  @spec delete_file(term(), String.t()) :: :ok | {:error, term()}
  def delete_file(scope_key, path) do
    GenServer.call(get_name(scope_key), {:delete_file, path})
  end

  @doc """
  List all file entries in the filesystem (content NOT loaded).

  Returns entries with metadata suitable for building sidebar trees,
  directory listings, or LLM `ls` tool responses.

  ## Examples

      iex> entries = list_entries({:user, 123})
      iex> Enum.map(entries, & &1.path)
      ["/Notes/Ideas", "/Reports/Q3 Summary"]
  """
  @spec list_entries(nil | term()) :: [FileEntry.t()]
  def list_entries(scope_key)
  def list_entries(nil), do: []

  def list_entries(scope_key) do
    GenServer.call(get_name(scope_key), :list_entries)
  end

  @doc """
  Moves a file or directory (and its children) from one path to another.

  This is an atomic re-key operation — it does **not** trigger `delete_from_storage`
  or create new entries. If the persistence module implements `move_in_storage/3`,
  that callback is invoked for each moved entry. Otherwise, entries are marked dirty
  and persisted via the normal cycle.

  Returns `{:ok, moved_entries}` or `{:error, reason}`.

  ## Examples

      iex> :ok = write_file({:user, 1}, "/old-name", "content")
      iex> {:ok, _entries} = move_file({:user, 1}, "/old-name", "/new-name")
      iex> {:ok, entry} = read_file({:user, 1}, "/new-name")
      iex> entry.content
      "content"
  """
  @spec move_file(term(), String.t(), String.t()) ::
          {:ok, [FileEntry.t()]} | {:error, term()}
  def move_file(scope_key, old_path, new_path) do
    GenServer.call(get_name(scope_key), {:move_file, old_path, new_path})
  end

  @doc """
  Register a new persistence configuration.

  Allows dynamically adding persistence backends for different base directories.

  ## Parameters

  - `scope_key` - Scope identifier tuple
  - `config` - FileSystemConfig struct

  ## Returns

  - `:ok` on success
  - `{:error, reason}` if base_directory already registered

  ## Examples

      iex> config = FileSystemConfig.new!(%{
      ...>   base_directory: "user_files",
      ...>   persistence_module: MyApp.Persistence.Disk,
      ...>   storage_opts: [path: "/data/users"]
      ...> })
      iex> FileSystemServer.register_persistence({:user, 123}, config)
      :ok
  """
  @spec register_persistence(term(), FileSystemConfig.t()) :: :ok | {:error, term()}
  def register_persistence(scope_key, %FileSystemConfig{} = config) do
    GenServer.call(get_name(scope_key), {:register_persistence, config})
  end

  @doc """
  Register file entries in the filesystem.

  Useful for pre-populating the filesystem with file metadata.
  Accepts either a single FileEntry or a list of FileEntry structs.

  ## Parameters

  - `scope_key` - Scope identifier tuple
  - `file_entry_or_entries` - FileEntry struct or list of FileEntry structs

  ## Returns

  - `:ok` on success

  ## Examples

      iex> {:ok, entry} = FileEntry.new_memory_file("/scratch/temp.txt", "data")
      iex> FileSystemServer.register_files({:user, 123}, entry)
      :ok

      iex> {:ok, entry1} = FileEntry.new_memory_file("/scratch/file1.txt", "data1")
      iex> {:ok, entry2} = FileEntry.new_memory_file("/scratch/file2.txt", "data2")
      iex> FileSystemServer.register_files({:user, 123}, [entry1, entry2])
      :ok
  """
  @spec register_files(term(), FileEntry.t() | [FileEntry.t()]) :: :ok
  def register_files(scope_key, %FileEntry{} = file_entry) do
    register_files(scope_key, [file_entry])
  end

  def register_files(scope_key, file_entries) when is_list(file_entries) do
    GenServer.call(get_name(scope_key), {:register_files, file_entries})
  end

  @doc """
  Get all registered persistence configurations.

  Returns a map of base_directory => FileSystemConfig.

  ## Examples

      iex> FileSystemServer.get_persistence_configs({:user, 123})
      %{"user_files" => %FileSystemConfig{}, "S3" => %FileSystemConfig{}}
  """
  @spec get_persistence_configs(term()) :: %{String.t() => FileSystemConfig.t()}
  def get_persistence_configs(scope_key) do
    GenServer.call(get_name(scope_key), :get_persistence_configs)
  end

  @doc """
  Flush all pending debounce timers and persist immediately.

  Useful for graceful shutdown or checkpoints.
  """
  @spec flush_all(term()) :: :ok
  def flush_all(scope_key) do
    GenServer.call(get_name(scope_key), :flush_all)
  end

  @doc """
  Reset the filesystem to pristine persisted state.

  This operation:
  - Removes all memory-only files (not persisted)
  - Unloads all persisted files (discards in-memory modifications)
  - Cancels all pending debounce timers (discards unsaved changes)

  **Result**: Next read will reload persisted files from storage in their original state.

  This is useful when resetting to start fresh without carrying over
  transient in-memory file modifications.

  ## Examples

      iex> FileSystemServer.reset({:user, 123})
      :ok
  """
  @spec reset(term()) :: :ok
  def reset(scope_key) do
    GenServer.call(get_name(scope_key), :reset)
  end

  @doc """
  List all file paths in the filesystem.

  Returns paths for both memory and persisted files, regardless of load status.

  ## Examples

      iex> list_files({:user, 123})
      ["/file1.txt", "/Memories/file2.txt"]
  """
  @spec list_files(nil | term()) :: [String.t()]
  def list_files(scope_key)
  def list_files(nil), do: []

  def list_files(scope_key) do
    GenServer.call(get_name(scope_key), :list_files)
  end

  @doc """
  Check if a file exists in the filesystem.

  ## Examples

      iex> file_exists?({:user, 123}, "/notes.txt")
      true

      iex> file_exists?({:user, 123}, "/nonexistent.txt")
      false
  """
  @spec file_exists?(term(), String.t()) :: boolean()
  def file_exists?(scope_key, path) do
    GenServer.call(get_name(scope_key), {:file_exists?, path})
  end

  @doc """
  Get filesystem statistics.

  Returns map with various statistics about the filesystem state.
  """
  @spec stats(term()) :: {:ok, map()}
  def stats(scope_key) do
    GenServer.call(get_name(scope_key), :stats)
  end

  @doc """
  Subscribe the calling process to file change events for a filesystem scope.

  Events delivered (wrapped in `{:file_system, event}` tuple):
  - `{:file_system, {:file_updated, path}}` - File was created or updated at path
  - `{:file_system, {:file_deleted, path}}` - File was deleted at path
  - `{:file_system, {:file_moved, old_path, new_path}}` - File was moved

  Returns `{:ok, server_pid, monitor_ref}` on success — the subscriber may
  `Process.monitor/1` the returned `server_pid` to detect server death.

  Returns `{:error, :process_not_found}` if no FileSystemServer is running
  for the given scope.

  ## Options

  - `:subscriber_pid` — the pid to receive events. Defaults to `self()`.
  - `:tag` — address this subscription's events with the given value, so they
    arrive as `{:file_system, tag, change_info}`. `nil` is a legal tag.
  - `:tagged` — when `true`, address them with `scope_key`.

  A tag is what makes several scopes usable from one mailbox: the bare
  envelope names no scope, so changes in two filesystems arriving at the same
  process interleave with nothing to tell them apart.

  ## Examples

      # Subscribe to user's filesystem
      {:ok, _pid, _ref} = FileSystemServer.subscribe({:user, 123})

      # Receive events
      receive do
        {:file_system, {:file_updated, path}} -> IO.puts("File updated: \#{path}")
        {:file_system, {:file_deleted, path}} -> IO.puts("File deleted: \#{path}")
      end

      # Observing two scopes from one process
      {:ok, _pid, _ref} = FileSystemServer.subscribe(scope_a, tagged: true)
      {:ok, _pid, _ref} = FileSystemServer.subscribe(scope_b, tagged: true)

      receive do
        {:file_system, ^scope_a, {:file_updated, path}} ->
          IO.puts("A updated: \#{path}")

        {:file_system, ^scope_b, {:file_updated, path}} ->
          IO.puts("B updated: \#{path}")
      end
  """
  @spec subscribe(term(), keyword()) ::
          {:ok, pid(), reference()} | {:error, :process_not_found}
  def subscribe(scope_key, opts \\ []) when is_list(opts) do
    Publisher.subscribe(
      get_name(scope_key),
      :main,
      Keyword.get(opts, :subscriber_pid),
      Publisher.State.resolve_tag(opts, scope_key)
    )
  end

  @doc """
  Unsubscribe the calling process from file change events.

  Always returns `:ok`.
  """
  @spec unsubscribe(term()) :: :ok
  def unsubscribe(scope_key) do
    Publisher.unsubscribe(get_name(scope_key), :main)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    # Trap exits to ensure terminate/2 is called for graceful shutdown
    Process.flag(:trap_exit, true)

    case FileSystemState.new(opts) do
      {:ok, state} ->
        scope_key = state.scope_key
        Logger.debug("FileSystemServer started for scope #{inspect(scope_key)}")

        # Seed any subscribers passed at start time so they receive every
        # subsequent event without a subscribe-after-start race. Entries are
        # `{channel, pid}` or `{channel, pid, opts}`; `tagged: true` resolves
        # to this server's scope key.
        initial_subscribers = Keyword.get(opts, :initial_subscribers, [])
        publisher = Publisher.State.seed(state.publisher, initial_subscribers, scope_key)
        {:ok, %{state | publisher: publisher}}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:register_persistence, config}, _from, state) do
    case FileSystemState.register_persistence(state, config) do
      {:ok, new_state} ->
        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call(:get_persistence_configs, _from, state) do
    {:reply, state.persistence_configs, state}
  end

  @impl true
  def handle_call(:get_scope, _from, state) do
    {:reply, {:ok, state.scope_key}, state}
  end

  @impl true
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_call({:register_files, file_entries}, _from, state) do
    {:ok, new_state} = FileSystemState.register_files(state, file_entries)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call({:write_file, path, content, opts}, _from, state) do
    case FileSystemState.write_file(state, path, content, opts) do
      {:ok, entry, new_state} ->
        broadcast_file_change(new_state, {:file_updated, path})
        {:reply, {:ok, entry}, new_state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:read_file, path}, _from, state) do
    case FileSystemState.read_file(state, path) do
      {:ok, %FileEntry{loaded: true} = entry} ->
        # File is loaded, return full entry
        {:reply, {:ok, entry}, state}

      {:ok, %FileEntry{loaded: false}} ->
        # File exists but not loaded - load it first
        case FileSystemState.load_file(state, path) do
          {:ok, new_state} ->
            # Now get the full entry
            case FileSystemState.read_file(new_state, path) do
              {:ok, entry} ->
                {:reply, {:ok, entry}, new_state}

              {:error, :enoent} ->
                {:reply, {:error, :enoent}, new_state}
            end

          {:error, reason, state} ->
            {:reply, {:error, reason}, state}
        end

      {:error, :enoent} ->
        {:reply, {:error, :enoent}, state}
    end
  end

  @impl true
  def handle_call({:load_file, path}, _from, state) do
    case FileSystemState.load_file(state, path) do
      {:ok, new_state} ->
        # Return :ok WITHOUT the file content
        {:reply, :ok, new_state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call(:list_files, _from, state) do
    files = FileSystemState.list_files(state)
    {:reply, files, state}
  end

  @impl true
  def handle_call(:list_entries, _from, state) do
    entries = FileSystemState.list_entries(state)
    {:reply, entries, state}
  end

  @impl true
  def handle_call({:file_exists?, path}, _from, state) do
    exists = FileSystemState.file_exists?(state, path)
    {:reply, exists, state}
  end

  @impl true
  def handle_call(:stats, _from, state) do
    stats = FileSystemState.stats(state)
    {:reply, {:ok, stats}, state}
  end

  @impl true
  def handle_call({:move_file, old_path, new_path}, _from, state) do
    case FileSystemState.move_file(state, old_path, new_path) do
      {:ok, moved_entries, new_state} ->
        broadcast_file_change(new_state, {:file_moved, old_path, new_path})
        {:reply, {:ok, moved_entries}, new_state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:delete_file, path}, _from, state) do
    case FileSystemState.delete_file(state, path) do
      {:ok, new_state} ->
        broadcast_file_change(new_state, {:file_deleted, path})
        {:reply, :ok, new_state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call(:flush_all, _from, state) do
    new_state = FileSystemState.flush_all(state)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    new_state = FileSystemState.reset(state)
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_info({:EXIT, port, _reason}, state) when is_port(port) do
    # With trap_exit, linked ports (e.g. from System.cmd in persistence) send
    # {:EXIT, port, reason} when they close — ignore so the GenServer keeps running.
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Publisher.handle_down(state.publisher, ref, pid) do
      {:matched, new_pub} ->
        {:noreply, %{state | publisher: new_pub}}

      :no_match ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:persist_file, path}, state) do
    new_state = FileSystemState.persist_file(state, path)
    {:noreply, new_state}
  end

  @impl true
  def terminate(_reason, state) do
    # Flush all pending writes before terminating
    FileSystemState.flush_all(state)
    :ok
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Broadcast file changes to subscribers via direct send/2.
  # change_info is a tuple like {:file_updated, path} or {:file_deleted, path}.
  # An untagged subscription receives `{:file_system, change_info}`; one that
  # supplied a tag receives `{:file_system, tag, change_info}`, so a process
  # observing several scopes can tell them apart.
  defp broadcast_file_change(state, change_info) do
    Publisher.broadcast(
      state.publisher,
      :main,
      {:file_system, change_info},
      &{:file_system, &1, change_info}
    )

    :ok
  end
end
