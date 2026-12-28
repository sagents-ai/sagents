defmodule Sagents.TemplatesTest do
  @moduledoc """
  Coverage for what `mix sagents.setup` generates.

  Generated modules are copies: a dependency bump never touches them, so a
  defect shipped in a template stays in every application that ran the
  generator, and only a migration guide can reach it. These assertions pin the
  properties that are expensive to notice are missing.

  The templates are EEx, so they are not compiled by this suite. These render
  them and assert on the source text.
  """
  use ExUnit.Case, async: true

  @bindings [
    module: MyAppWeb.AgentLiveHelpers,
    conversations_module: MyApp.Conversations,
    conversations_alias: "Conversations",
    coordinator_module: MyApp.Agents.Coordinator,
    coordinator_alias: "Coordinator",
    subscriber_session_module: MyApp.Agents.AgentSubscriberSession,
    subscriber_session_alias: "AgentSubscriberSession",
    app: :my_app,
    app_module: MyApp,
    # coordinator.ex.eex
    presence_module: MyAppWeb.Presence,
    pubsub_module: MyApp.PubSub,
    factory_module: MyApp.Agents.Factory,
    factory_router_module: MyApp.Agents.FactoryRouter,
    agent_persistence_module: MyApp.Agents.AgentPersistence,
    display_message_persistence_module: MyApp.Agents.DisplayMessagePersistence,
    owner_type: "user",
    owner_field: :user_id,
    # sagents.gen.persistence/*
    context_module: MyApp.Conversations,
    owner_module: MyApp.Accounts.User,
    scope_module: MyApp.Accounts.Scope,
    repo: MyApp.Repo,
    table_prefix: "sagents_"
  ]

  defp render(name) do
    EEx.eval_file(Path.join([__DIR__, "..", "..", "priv", "templates", name]), @bindings)
  end

  # The persistence templates read their bindings as assigns, unlike the
  # top-level ones which take bare variables.
  defp render_persistence(name, overrides \\ []) do
    EEx.eval_file(
      Path.join([__DIR__, "..", "..", "priv", "templates", "sagents.gen.persistence", name]),
      assigns: Keyword.merge(@bindings, overrides)
    )
  end

  describe "agent_live_helpers.ex.eex" do
    setup do
      %{source: render("agent_live_helpers.ex.eex")}
    end

    test "renders to syntactically valid Elixir", %{source: source} do
      # The template is EEx, so nothing else in this suite would catch an edit
      # that breaks it. The generator's users would.
      assert {:ok, _ast} = Code.string_to_quoted(source)
    end

    test "subscribes tagged so a second subscription can be added later", %{source: source} do
      # A socket showing one conversation could take the bare `{:agent, event}`.
      # Naming the source costs it one wildcard per clause and means a host that
      # later opens a second panel adds a subscription rather than reworking
      # every clause it already wrote.
      assert source =~ "Subscriber.subscribe_to_agent(subs, agent_id, tagged: true)"
    end

    test "the emitted handle_info examples match the tagged envelope", %{source: source} do
      # The examples are what a host copies. An untagged example against a
      # tagged subscription is a FunctionClauseError on the first event, or
      # worse, a silent no-op for a host that wrote a catch-all.
      assert source =~ "{:agent, _agent_id, {:status_changed, :running, nil}}"
      refute source =~ "handle_info({:agent, {:status_changed"
    end

    test "the examples drop another agent's events before handling any", %{source: source} do
      # Clauses match in order, so the drop clause only works above the others.
      [before_handlers, _rest] =
        String.split(source, "def handle_info({:agent, _agent_id, ", parts: 2)

      assert before_handlers =~ "def handle_info({:agent, agent_id, _event}"
      assert before_handlers =~ "when agent_id != current do"
    end

    test "guards the conversation-load path on registry availability", %{source: source} do
      # AgentServer.get_status/1 raises Sagents.RegistryUnavailableError on a
      # draining node, past both its own `catch :exit` and this function's
      # `rescue Ecto.NoResultsError`. Without the guard, every generated app
      # crashes its LiveView mount for the length of every deploy.
      guard = index_of(source, "if Sagents.ready?() do")
      status_read = index_of(source, "AgentServer.get_status(agent_id)")

      assert guard, "load_conversation/3 has no Sagents.ready?/0 guard"
      assert status_read, "expected the template to still read the agent status"

      assert guard < status_read,
             "the Sagents.ready?/0 guard must come before the get_status/1 call"
    end

    test "reports a draining node with its own copy, not the generic failure" do
      source = render("agent_live_helpers.ex.eex")

      assert source =~ "@draining_message"
      assert source =~ "def flash_session_error(socket, reason, copy)"
      assert source =~ ":registry_unavailable ->"

      # Without an accessor a host test has to hardcode the copy, and then it
      # passes unchanged through the rewording the template invites.
      assert source =~ "def draining_message, do: @draining_message"
    end

    test "leaving a conversation gives back the viewer's presence entry", %{source: source} do
      # Presence tracks the host pid, which survives a conversation switch. A
      # switch that only unsubscribes leaves a viewer behind, and a viewer is
      # what stops an idle agent from shutting down, so every conversation
      # opened in a session pins another agent for its full inactivity timeout.
      assert source =~ "defp leave_current_conversation(socket) do"
      assert source =~ "AgentSubscriberSession.remove_tracked_viewer("
      assert source =~ "AgentSubscriberSession.add_tracked_viewer("

      # Both ways out route through a leaving step.
      refute source =~ "defp maybe_unsubscribe_previous(",
             "the switch path still only unsubscribes"

      # And there is no second way to take an entry. Reaching past the session
      # module to the coordinator's presence API is what lets the recorded entry
      # drift from what Presence holds, and it is how the next hand-rolled call
      # site gets added.
      refute source =~ "Coordinator.track_conversation_viewer"
      refute source =~ "Coordinator.untrack_conversation_viewer"
    end

    test "the switch releases only the conversation being left", %{source: source} do
      # These helpers show one conversation, but a host can view others from the
      # same process. Releasing everything held on a switch would tear down a
      # panel of sibling conversations the switch says nothing about.
      assert source =~ "socket.assigns[:conversation_id]"

      refute source =~ ~r/defp leave_current_conversation.*clear_tracked_viewers/s,
             "the switch path releases every entry this process holds"

      # Resetting is the opposite case: nothing is shown afterwards, and
      # init_agent_state/1 is about to rewrite the record either way.
      assert source =~ "defp leave_all_conversations(socket) do"
      assert source =~ "AgentSubscriberSession.clear_tracked_viewers(socket.assigns)"
    end

    test "offers an entry point for conversations opened without a DB read", %{source: source} do
      # A host that creates a conversation assigns :conversation_id itself and
      # navigates, so a same-id guard on the load path can short-circuit and
      # load_conversation/3 never runs for it. Without a supported entry point
      # those paths hand-roll a track call, and nothing releases it.
      assert source =~ "def enter_conversation(socket, conversation, opts \\\\ []) do"

      # One funnel, not two: the load path enters the same way.
      assert source =~ "defp enter(socket, conversation, conversation_id, user_id) do"
      assert source =~ "socket = enter(socket, conversation, conversation_id, user_id)"
    end

    test "reads the conversation before leaving the one on screen", %{source: source} do
      # A conversation_id that 404s must not take the subscription off the agent
      # still on screen. The {:error, socket} return promises the caller its
      # socket is unchanged.
      read = index_of(source, "conversations.get_conversation!(scope, conversation_id)")
      leave = index_of(source, "socket = enter(socket, conversation, conversation_id, user_id)")

      assert read, "expected the load path to still read the conversation"
      assert leave, "expected the load path to enter through the funnel"

      assert read < leave,
             "the load path leaves the open conversation before knowing the new one exists"
    end

    test "routes every session failure through the one funnel", %{source: source} do
      # A per-call-site clause is how the drain case gets missed on the paths
      # nobody thought about.
      refute source =~ ~r/Logger\.error\("halt dismissal failed/,
             "halt dismissal still formats its own error"

      refute source =~ ~r/Logger\.error\("#\{Keyword\.fetch!\(copy, :log_label\)\}/,
             "the resume funnel still formats its own error"
    end
  end

  describe "agent_live_helpers.ex.eex transcript updates" do
    setup do
      %{source: render("agent_live_helpers.ex.eex")}
    end

    defp function_body(source, head) do
      [_before, rest] = String.split(source, head, parts: 2)
      [body | _after] = String.split(rest, ~r/\n  (def|defp|@doc) /, parts: 2)
      body
    end

    test "a saved row is inserted, not reloaded", %{source: source} do
      # One saved message broadcasts one row each. A reload per row resends the
      # whole transcript several times a turn, and grows with the conversation.
      body = function_body(source, "def handle_display_message_saved(socket, display_msg) do")

      assert body =~ "stream_insert(:messages, display_msg)"
      refute body =~ "reload_messages_from_db"
      refute body =~ "load_"
    end

    test "a completed user request re-reads its own rows", %{source: source} do
      # `user_request_final` is written in bulk with no row event, so this is
      # where those flags reach the screen.
      body = function_body(source, "def handle_user_request_completed(socket, %{seq: seq})")

      assert body =~ "Conversations.load_user_request_display_messages("
      assert body =~ "stream_insert(&2, :messages, &1)"
    end

    test "a revived subscription reloads the transcript once", %{source: source} do
      # Rows saved while the subscription was down were never delivered.
      body = function_body(source, "def handle_presence_diff(socket, payload) do")

      assert body =~ "AgentSubscriberSession.handle_presence_diff_reporting("
      assert body =~ "reload_messages_from_db(socket)"
    end

    test "a reload sets has_messages from what it loaded", %{source: source} do
      # A revival reload can be the first thing to put rows on screen, in a
      # conversation that opened empty. Without this the empty state stays
      # over the rows.
      body = function_body(source, "def reload_messages_from_db(socket) do")

      assert body =~ "assign(:has_messages, messages != [])"
    end

    test "the context reads one user request's rows, within the scope" do
      source = render_persistence("context.ex.eex")

      body =
        function_body(
          source,
          "def load_user_request_display_messages(%Scope{} = scope, conversation_id, seq)"
        )

      assert body =~ "authorize_conversation(scope, conversation_id)"
      assert body =~ "transcript_order(:asc)"
    end
  end

  describe "agent_subscriber_session.ex.eex" do
    setup do
      %{source: render("agent_subscriber_session.ex.eex")}
    end

    test "renders to syntactically valid Elixir", %{source: source} do
      assert {:ok, _ast} = Code.string_to_quoted(source)
    end

    test "the session records the presence entry it holds", %{source: source} do
      # Untracking needs the key that was tracked. Recomputing it from the
      # current user is a guess about the past: the host may have no viewer id
      # by then (a reset) or a different one (a re-auth), and untracking a key
      # that was never tracked answers :ok while leaving the real entry behind.
      assert source =~ "tracked_viewers: %{}"
      assert source =~ "def add_tracked_viewer(state, conversation_id, viewer_id) do"
      assert source =~ "def remove_tracked_viewer(state, conversation_id) do"
      assert source =~ "def clear_tracked_viewers(state) do"

      # Taking an entry with nothing that gives it back is the leak.
      refute source =~ "def maybe_track_viewer("
    end

    test "the recovery helpers take the reporting return shapes", %{source: source} do
      # Both helpers return the single-subscription shape unless asked. Asking
      # here means the generated host is already written for the day it holds
      # several, and it is the shape the multi-panel guidance documents.
      assert source =~ "Subscriber.handle_publisher_down(subs, ref, reason, report: true)"
      assert source =~ "{:matched, _sub_key, new_subs} ->"
      assert source =~ "{new_subs, revived} ="

      assert source =~
               "Subscriber.handle_presence_diff(subs, Subscriber.presence_topic(), payload, report: true)"
    end

    test "only the subs map goes back into state", %{source: source} do
      # `sagents_subs` is read as a map on every path. Storing the reporting
      # tuple instead is what makes the *next* presence diff fail, one event
      # after the mistake.
      refute source =~ "%{sagents_subs: {"
    end

    test "the session holds a set, not a slot", %{source: source} do
      # One process can view any number of conversations at once: a split view,
      # a dashboard row per running agent, a panel of threads each backed by its
      # own agent. A single-slot record makes the second one impossible to hold.
      refute source =~ "tracked_viewer:", "the presence record is still a single slot"

      # The declarative shape, which is the one that cannot accumulate entries.
      assert source =~ "def sync_tracked_viewers(state, desired) do"
    end
  end

  describe "coordinator.ex.eex" do
    setup do
      %{source: render("coordinator.ex.eex")}
    end

    test "renders to syntactically valid Elixir", %{source: source} do
      assert {:ok, _ast} = Code.string_to_quoted(source)
    end

    test "every path that subscribes carries the same tag policy", %{source: source} do
      # A publisher keeps one entry per {channel, pid}, so whichever path
      # subscribes last decides the envelope. A load path that tags and an
      # action path that does not gives a conversation whose event shape
      # changes the first time the user does something, with no error anywhere.
      assert source =~ "@subscribe_opts [tagged: true]"

      for call <- [
            "Sagents.Session.ensure_running",
            "Sagents.Session.resume",
            "Sagents.Session.dismiss"
          ] do
        assert source =~ call, "expected the coordinator to still call #{call}"
      end

      # One occurrence per subscribing path.
      assert length(String.split(source, "++ @subscribe_opts")) - 1 == 3
    end

    test "ends a conversation's agent without waiting for its turn", %{source: source} do
      # `stop_agent/2` waits for a running turn, so the cancel has to be first.
      [_before, body] = String.split(source, "def end_conversation_session(", parts: 2)
      [before_stop, _rest] = String.split(body, "AgentsDynamicSupervisor.stop_agent(", parts: 2)

      assert before_stop =~ "Sagents.AgentServer.cancel(agent_id)"
    end

    test "ends an owner's agents starting from the ones that are running", %{source: source} do
      # Walking the owner's conversations costs a registry lookup or two for
      # each, and nearly all of them have no agent.
      body = function_body(source, "def end_all_conversation_sessions(scope) do")
      assert body =~ "running_conversation_ids()"
      assert body =~ "MyApp.Conversations.filter_conversation_ids(running_ids)"

      # An unavailable registry has to stop the caller's delete, not pass for
      # "nothing is running".
      body = function_body(source, "defp running_conversation_ids do")
      assert body =~ "Sagents.RegistryUnavailableError -> {:error, :registry_unavailable}"

      context = render_persistence("context.ex.eex")

      assert function_body(context, "def filter_conversation_ids(%Scope{} = scope") =~
               "scope_query(scope)"
    end

    test "reads conversation ids back out of the agent ids it makes", %{source: source} do
      assert source =~ ~S|"conversation-#{conversation_id}"|
      assert source =~ ~S|for "conversation-" <> id <- Sagents.AgentServer.list_running_agents()|
    end

    test "declares the viewer-presence contract it implements", %{source: source} do
      # A host that renames or drops one of these gets a compile warning rather
      # than an UndefinedFunctionError the next time someone switches threads.
      assert source =~ "@behaviour Sagents.ViewerPresence"
      assert source =~ "@impl Sagents.ViewerPresence"
    end
  end

  describe "conversation_search.ex.eex" do
    setup do
      %{
        source:
          EEx.eval_file(
            Path.join([__DIR__, "..", "..", "priv", "templates", "conversation_search.ex.eex"]),
            module: "MyApp.Agents.ConversationSearch",
            conversations_module: "MyApp.Conversations"
          )
      }
    end

    test "renders to syntactically valid Elixir", %{source: source} do
      assert {:ok, _ast} = Code.string_to_quoted(source)
    end

    test "defines every callback of the behaviour", %{source: source} do
      assert source =~ "@behaviour Sagents.ConversationSearch"

      for {name, arity} <- Sagents.ConversationSearch.behaviour_info(:callbacks) do
        args = List.duplicate("\\w+", arity) |> Enum.join(", ")

        assert source =~ ~r/@impl true\n(\s*#.*\n)*  def #{name}\(#{args}\)(,| do)/,
               "#{name}/#{arity} is missing"
      end
    end

    test "casts the id a model chose, and reads the conversation in the scope", %{source: source} do
      body = function_body(source, "def read_conversation(scope, conversation_id, opts) do")

      assert body =~ "Ecto.UUID.cast(conversation_id)"
      assert body =~ "MyApp.Conversations.get_conversation(scope, id, searchable: true)"
    end

    test "lists and reads through the same filter as search", %{source: source} do
      assert function_body(source, "def list_recent(scope, opts) do") =~ "searchable: true"

      context = render_persistence("context.ex.eex")
      assert context =~ "defp searchable_query(query), do: query"
      assert function_body(context, "defp search_filters(") =~ "searchable_query(query)"

      for head <- [
            "def get_conversation(%Scope{} = scope, id, opts \\\\ []) do",
            "def list_conversations(%Scope{} = scope, opts \\\\ []) do"
          ] do
        assert function_body(context, head) =~ "searchable_if(opts)", head
      end
    end

    test "search reports the words no conversation contains", %{source: source} do
      body = function_body(source, "def search(scope, query, opts) do")
      assert body =~ "MyApp.Conversations.unmatched_search_terms(scope, query, opts)"
      assert body =~ "{:ok, hits, %{unmatched_terms: unmatched}}"

      context = render_persistence("context.ex.eex")
      assert {:ok, _ast} = Code.string_to_quoted(context)

      body =
        function_body(
          context,
          "def unmatched_search_terms(%Scope{} = scope, query, opts \\\\ []) when is_binary(query) do"
        )

      # A word that full-text search drops was never searched.
      assert body =~ "numnode(websearch_to_tsquery('english', ?)) > 0"
      assert body =~ "not exists(subquery(rows_with_word(scope, since, excluded)))"
      assert body =~ "not exists(subquery(titles_with_word(scope, since, excluded)))"

      # The same conditions as the search, so the two agree.
      rows = function_body(context, "defp rows_with_word(")
      assert rows =~ ~s|m.message_type in ["user", "assistant"]|
      assert rows =~ "IS DISTINCT FROM 'narration'"
      assert rows =~ "search_vector(m)"
      assert rows =~ "scope_conversation_query(scope)"
      assert rows =~ "search_filters(since, excluded)"

      titles = function_body(context, "defp titles_with_word(")
      assert titles =~ "scope_query(scope)"
      assert titles =~ "search_filters(since, excluded)"

      # Both split the query the same way.
      assert function_body(context, "defp search_terms(") =~ "search_words()"
    end

    test "reads from either end, with tool calls, and only resume_work results", %{
      source: source
    } do
      body = function_body(source, "def read_conversation(scope, conversation_id, opts) do")
      assert body =~ "Keyword.get(opts, :from, :end)"
      assert function_body(source, "defp read_forward(") =~ "[from: :start]"

      assert source =~ ~s|defp entry(%{content_type: "tool_call"|
      assert source =~ "role: :activity"

      # The one tool result read is a `resume_work` result, as a resumed entry.
      assert [_one] = Regex.scan(~r/"tool_result"/, source)
      assert source =~ ~s|content: %{"name" => "resume_work", "content" => text}|
      assert source =~ "role: :resumed"
      assert source =~ ~s|content["is_error"]|

      context = render_persistence("context.ex.eex")
      assert function_body(context, "defp page_cursor(") =~ "[from: :start] ->"
      assert context =~ "defp load_page(conversation_id, :earliest, limit) do"
    end

    test "the context lists conversations since a time" do
      source = render_persistence("context.ex.eex")
      body = function_body(source, "def list_conversations(%Scope{} = scope, opts \\\\ []) do")

      assert body =~ "Keyword.get(opts, :since)"
      assert body =~ "c.last_message_at >= ^since"
    end
  end

  defp index_of(source, needle) do
    case :binary.match(source, needle) do
      {start, _length} -> start
      :nomatch -> nil
    end
  end

  describe "sagents.gen.persistence templates" do
    # Nothing else in this suite renders these, so an edit that breaks the EEx
    # or the Elixir underneath it would reach a host's generator run first.
    @persistence_templates ~w(
      agent_state.ex.eex
      context.ex.eex
      conversation.ex.eex
      display_message.ex.eex
      user_request.ex.eex
      migration.exs.eex
    )

    for template <- @persistence_templates do
      test "#{template} renders to syntactically valid Elixir" do
        source = render_persistence(unquote(template))
        assert {:ok, _ast} = Code.string_to_quoted(source)
      end
    end

    test "the display message schema documents every content key the framework writes" do
      # The generated schema is a copy: a host reads these docs to learn what
      # can turn up in `content`, and a key the framework writes but the schema
      # does not mention is a key nobody renders.
      source = render_persistence("display_message.ex.eex")

      for key <- ~w(stop_reason stop_details utterance display_text error_type) do
        assert source =~ ~s(- `"#{key}"`),
               "the schema template does not document the #{inspect(key)} content key"
      end
    end

    test "display rows carry their user request, cast from attrs" do
      source = render_persistence("display_message.ex.eex")

      assert source =~ "field :user_request_seq, :integer"
      assert source =~ "field :user_request_final, :boolean, default: false"

      # Both changesets cast the two fields.
      assert length(String.split(source, ":user_request_final\n")) == 3
    end

    test "the migration adds the user request columns and the user requests ledger" do
      source = render_persistence("migration.exs.eex")

      assert source =~ "add :user_request_seq, :integer"
      assert source =~ "add :user_request_final, :boolean, default: false, null: false"

      assert source =~
               "create index(:sagents_display_messages, [:conversation_id, :user_request_seq])"

      assert source =~ "create table(:sagents_user_requests, primary_key: false)"
      assert source =~ "create unique_index(:sagents_user_requests, [:conversation_id, :seq])"
    end

    test "the user request schema matches the ledger table" do
      source = render_persistence("user_request.ex.eex")

      assert source =~ ~r/defmodule (Elixir\.)?MyApp\.Conversations\.UserRequest do/
      assert source =~ ~s(schema "sagents_user_requests" do)
      assert source =~ "unique_constraint([:conversation_id, :seq])"
    end

    test "the context upserts user requests and keeps the host's classification" do
      source = render_persistence("context.ex.eex")

      assert source =~
               "def complete_user_request(%Scope{} = scope, conversation_id, attrs, final_row_ids)"

      assert source =~ "conflict_target: [:conversation_id, :seq]"
      assert source =~ "[:id, :conversation_id, :seq, :classification, :inserted_at]"
      assert source =~ "def trailing_answer_row_ids(%Scope{} = scope, conversation_id, seq)"
      assert source =~ "def user_requests_by_seq(%Scope{} = scope, conversation_id)"
    end

    test "the migration gives conversations an indexed last_message_at" do
      source = render_persistence("migration.exs.eex")

      assert source =~ "add :last_message_at, :utc_datetime_usec, null: false"
      assert source =~ "create index(:sagents_conversations, [:user_id, :last_message_at])"
      refute source =~ "create index(:sagents_conversations, [:updated_at])"
      refute source =~ "create index(:sagents_conversations, [:user_id])"
    end

    test "without an owner, the migration indexes last_message_at alone" do
      source = render_persistence("migration.exs.eex", owner_type: "none")

      assert {:ok, _ast} = Code.string_to_quoted(source)
      assert source =~ "create index(:sagents_conversations, [:last_message_at])"
      refute source =~ ":user_id"
    end

    test "the conversation schema sets last_message_at on create and never casts it" do
      source = render_persistence("conversation.ex.eex")

      assert source =~ "field :last_message_at, :utc_datetime_usec"
      assert source =~ "put_change(:last_message_at, DateTime.utc_now())"

      for cast_list <- Regex.scan(~r/cast\(attrs, \[([^\]]*)\]\)/, source) do
        refute List.last(cast_list) =~ "last_message_at"
      end
    end

    test "the context lists by latest message and moves it when a message is added" do
      source = render_persistence("context.ex.eex")

      assert source =~ "order_by([c], desc: c.last_message_at, desc: c.inserted_at)"
      refute source =~ "desc: c.updated_at"

      # The message and the conversation's timestamp commit together, and the
      # timestamp only moves forward.
      assert source =~ "touch_last_message_at(scope, conversation_id, message.inserted_at)"
      assert source =~ "defp touch_last_message_at(%Scope{} = scope, conversation_id, at)"
      assert source =~ ~s|fragment("GREATEST(?, ?)", c.last_message_at|
      assert source =~ "{0, _returned} -> Repo.rollback(:not_found)"
    end

    test "every display-message order is the transcript order, ending with id" do
      # Rows of different messages can share a timestamp and a sequence. Without
      # `id` last, Postgres returns them in no fixed order, and a page boundary
      # between two of them repeats one row and skips the other.
      source = render_persistence("context.ex.eex")

      helper = function_body(source, "defp transcript_order(query, direction)")

      assert helper =~
               ~r/\{\^direction, m\.inserted_at\},\s*\{\^direction, m\.sequence\},\s*\{\^direction, m\.id\}/

      # Every other order on display rows goes through the helper.
      refute source =~ "order_by([m]"
      assert length(Regex.scan(~r/\|> transcript_order\(:(asc|desc)\)/, source)) == 5
    end

    test "the context pages display messages by keyset, within the scope" do
      source = render_persistence("context.ex.eex")

      assert [body] =
               Regex.run(
                 ~r/def load_display_messages_page\(%Scope\{\} = scope, conversation_id, opts\) do\n(.*?)\n  end\n/s,
                 source,
                 capture: :all_but_first
               )

      assert body =~ "authorize_conversation(scope, conversation_id)"
      assert source =~ "defp page_query(conversation_id) do"
    end

    test "the page cursor predicates bound inserted_at so the index can seek" do
      # Postgres takes no index range from an `or`. The repeated bound is what
      # keeps a page deep in a long conversation from scanning every newer row.
      source = render_persistence("context.ex.eex")

      assert source =~
               ~r/defp before_cursor\(query, %DisplayMessage\{.*?m\.inserted_at <= \^at and/s

      assert source =~
               ~r/defp after_cursor\(query, %DisplayMessage\{.*?m\.inserted_at >= \^at and/s
    end

    # The search index covers a query only when both use the same expression
    # and the same row conditions.
    @search_expression "to_tsvector('english'::regconfig, left(COLUMN->>'text', 100000))"

    for prefix <- ["sagents_", "ai_chat_"] do
      test "the migration indexes message text for search, with prefix #{prefix}" do
        source = render_persistence("migration.exs.eex", table_prefix: unquote(prefix))

        assert {:ok, _ast} = Code.string_to_quoted(source)
        assert source =~ "CREATE INDEX #{unquote(prefix)}display_messages_search_index"
        assert source =~ "ON #{unquote(prefix)}display_messages\n"
        assert source =~ ~s("DROP INDEX #{unquote(prefix)}display_messages_search_index")
        assert source =~ String.replace(@search_expression, "COLUMN", "content")

        assert source =~
                 "WHERE content_type = 'text' AND message_type IN ('user', 'assistant')"
      end
    end

    test "the context searches with the index's expression and row conditions" do
      source = render_persistence("context.ex.eex", table_prefix: "ai_chat_")

      assert {:ok, _ast} = Code.string_to_quoted(source)
      assert source =~ String.replace(@search_expression, "COLUMN", "?")

      assert source =~
               ~s|where: m.content_type == "text" and m.message_type in ["user", "assistant"]|
    end

    test "the context searches conversations within the scope" do
      source = render_persistence("context.ex.eex")

      assert source =~ "def search_conversations(%Scope{} = scope, query, opts \\\\ [])"
      assert function_body(source, "defp matching_rows(") =~ "scope_conversation_query(scope)"
      assert function_body(source, "defp matching_titles(") =~ "scope_query(scope)"
      refute source =~ "search_messages"
    end

    test "the context ranks a match on the title alone below any match in the text" do
      source = render_persistence("context.ex.eex")

      assert function_body(source, "defp group_matches(") =~
               "Enum.sort_by(&{&1.fragments != [], &1.score}, :desc)"
    end

    test "the display message schema documents the total order" do
      source = render_persistence("display_message.ex.eex")

      assert source =~ "order_by: [asc: m.inserted_at, asc: m.sequence, asc: m.id]"
    end

    test "the schema accepts content carrying keys beyond the per-type ones" do
      # `utterance` and `stop_reason` ride inside `content` alongside `text`.
      # Validation matches on the keys it requires, so it must not be written
      # as an exact match, or the framework's own rows would be rejected.
      source = render_persistence("display_message.ex.eex")

      assert source =~ ~s|defp validate_content("text", %{"text" => _text}), do: :ok|
    end
  end
end
