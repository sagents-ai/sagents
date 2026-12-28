# Changelog

## v0.24.0

Subscribing to an agent, unsubscribing, and changing a subscription's tag now take effect during a running turn. A page reloaded mid-turn receives the rest of the turn live, where before it showed nothing until the turn ended. A LiveView that moves to another conversation stops receiving the previous one's events. Stopping an agent is also more dependable: a stopped agent can be started again straight away, a turn no longer outlives the agent that was stopped, and the generated coordinator can end the agent of a conversation that is being deleted.

**No breaking API changes.** An existing app compiles and runs after the dependency bump. Some behavior changes when an agent is stopped, and two small changes to code your app owns are recommended.

### Upgrading from v0.23.x - v0.24.0

Read
[MIGRATION_PROMPT_v0.23.x_TO_v0.24.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.23.x_TO_v0.24.0.md).
It is written to be handed to a coding agent. No database migration is needed.

- **Recommended:** add the `handle_info/2` clause that drops another agent's late events to each LiveView that shows one conversation at a time. A few events can already be in the mailbox when the page unsubscribes, and the library cannot take them back.
- **Recommended:** add `end_conversation_session/1` to your coordinator and call it before deleting a conversation. Without it, a running turn carries on calling the model for a conversation that is gone.
- **Check** that your streaming components accept a tool call with no `name`. A page that joins partway through a message can receive one.
- **Check** what calls `AgentServer.stop/1` or `Session.stop/2`. A turn still running after the 25 second wait is now ended.
- **Check** whether your app puts `Sagents.AgentSupervisor` directly under its own supervisor. It is no longer restarted after a normal stop or an inactivity timeout. To keep the agent always running, use `Supervisor.child_spec({Sagents.AgentSupervisor, opts}, restart: :permanent)`. Agents started through `Session` or `AgentsDynamicSupervisor` need no change.

### Added
- `Sagents.Publisher.State.new/2` accepts `shared: true`, for a producer that broadcasts from a process other than its own, such as a task it starts. `AgentServer` uses it. Other producers keep the default and are unaffected. https://github.com/sagents-ai/sagents/pull/283
- The generated coordinator has `end_conversation_session/1`, which cancels a running turn and stops the agent's whole process tree without the 25 second wait. https://github.com/sagents-ai/sagents/pull/283
- `docs/subscriptions_and_presence.md` explains why subscribers are kept in an ETS table, the order of events for a process that joins mid-turn, and dropping late events. https://github.com/sagents-ai/sagents/pull/283

### Changed
- `AgentServer.stop/1` and `Session.stop/2` end a turn that outlasts the 25 second wait, along with its sub-agents. Before, the turn kept calling the model and running tools with no server to receive the results. Call `AgentServer.cancel/1` first to end the turn without the wait. https://github.com/sagents-ai/sagents/pull/283
- `AgentServer.stop/1` also stops the agent's `AgentSupervisor`. https://github.com/sagents-ai/sagents/pull/283
- `AgentSupervisor`'s default child spec is `restart: :transient`, where it was `:permanent`. It is still restarted after a crash. https://github.com/sagents-ai/sagents/pull/283
- `Session.stop/2` returns `{:ok, :not_running}` when the agent exits between the lookup and the stop, where it used to exit with `:noproc`. https://github.com/sagents-ai/sagents/pull/283
- A process that subscribes mid-turn can receive deltas that start partway through a message, so text can begin mid-sentence and a streaming tool call can lack its `name`. The `:llm_message` event that follows is complete. https://github.com/sagents-ai/sagents/pull/283
- The generated `AgentLiveHelpers` docs start their example with the clause that drops another agent's events. https://github.com/sagents-ai/sagents/pull/283

### Fixed
- Subscription changes made during a turn were ignored until the turn ended, even though `unsubscribe/3` returned `:ok`. https://github.com/sagents-ai/sagents/pull/283
- Starting an agent again after `AgentServer.stop/1` or `Session.stop/2` always failed with `:timeout_waiting_for_agent`. A start that overlaps the end of a stop or an inactivity timeout now starts the agent again. https://github.com/sagents-ai/sagents/pull/283
- On a Horde cluster, a stopped agent was started again on another node when its own node left. https://github.com/sagents-ai/sagents/pull/283
- Messages that a turn finished during the shutdown wait were missing from the saved state when the turn did not finish in time. https://github.com/sagents-ai/sagents/pull/283
- An agent whose state could not be saved as a turn ended hung for 25 seconds before restarting. https://github.com/sagents-ai/sagents/pull/283
- `docs/lifecycle.md` no longer shows `AgentServer.stop/2`, which does not exist. https://github.com/sagents-ai/sagents/pull/283
- The `History` docs link to the `update_tool_status/4` callback correctly. https://github.com/sagents-ai/sagents/pull/282

### Known limitations
- A start that arrives while a stop is still waiting for a running turn returns `{:ok, pid}` for the agent that is about to stop. To avoid the wait, cancel the turn before stopping. https://github.com/sagents-ai/sagents/pull/283
- A deploy, and `AgentsDynamicSupervisor.stop_agent/1`, end an agent's sub-agents before its turn gets the 25 second wait, so a turn that is waiting on a sub-agent can lose that work. This is not new in this release.

## v0.23.4

The History middleware's sub-agents stop when nothing matches. A search that matches any of the words nearly always finds something, so a request about work that no past conversation holds used all 15 turns of both sub-agents, and the finder then offered unrelated conversations as candidates. The sub-agents are now told when "nothing" has been shown, and a conversation search can report the words of a query that no conversation contains, so they can tell that a name the user gave appears nowhere.

**No breaking changes.** The sub-agents' instructions change for every app. A search that returns `{:ok, hits}` works as before.

### Upgrading from v0.23.3 - v0.23.4

- **Optional:** report unmatched words from your `Sagents.ConversationSearch` module by returning `{:ok, hits, %{unmatched_terms: words}}` from `search/3`. Report only words that match no conversation in the scope, `:since` and exclusions, and leave out words the search can't match at all, such as stop words. This requires v0.23.4: older versions treat the three-tuple as a failed search.
- **Optional:** an app that generated its search with `mix sagents.setup` before this release can copy `unmatched_search_terms/3` (with `rows_with_word/3`, `titles_with_word/3` and `search_words/1`) from `priv/templates/sagents.gen.persistence/context.ex.eex`, and the `search/3` change from `priv/templates/conversation_search.ex.eex`.

### Added
- `c:Sagents.ConversationSearch.search/3` may return `{:ok, hits, %{unmatched_terms: words}}`. The sub-agents see "No conversation mentions: ..." with their search results, and the main agent is told the words when a sub-agent gives up or finds nothing. https://github.com/sagents-ai/sagents/pull/280
- `:nothing_found` results, and `:candidates` results with a `fallback`, carry `unmatched_terms` in `processed_content` when the search reported words. https://github.com/sagents-ai/sagents/pull/280
- The context generated by `mix sagents.setup` has `unmatched_search_terms/3`, and the generated search module returns its words with the hits. https://github.com/sagents-ai/sagents/pull/280

### Changed
- The History answerer and finder are told that a conversation matches only when it is about the names or subject in the request, and that two or three searches finding none means the answer is "nothing". The answerer is told its turn budget, as the finder was. https://github.com/sagents-ai/sagents/pull/280
- A finder that runs out of turns after searches reported unmatched words still returns its near misses as candidates, but the text names the words and says the candidates may not be the work. Results are unchanged for a search that reports none. https://github.com/sagents-ai/sagents/pull/280

## v0.23.3

A UI can now show what the History middleware's tools found and what they are looking for. `ask_history` and `resume_work` results carry `display_data`, so a tool card can name the conversation that was picked up, the conversations an answer came from, or that nothing was found. A `:display_texts` entry can be a function of the call's arguments, so the card can say what is being looked for while the tool runs.

**No breaking changes** for agents that run the History tools through `AgentServer` or `LLMChain`. Code that calls a History tool's `function` directly gets a different return shape; see below.

### Upgrading from v0.23.2 - v0.23.3

- **Optional:** an app that persists tool status can store `display_data` from `update_tool_status/4` on `:completed` for `ask_history` and `resume_work` calls, so the card still shows it after a reload. Stored as JSON, its keys and outcome values come back as strings, and `last_message_at` as an ISO 8601 string.
- **Only if your code calls a History tool's `function` directly** (for example in a test): it now returns `{:ok, %LangChain.Message.ToolResult{}}` instead of `{:ok, text, processed_content}`. The text is in `content`, and `processed_content` is unchanged.

### Added
- `Sagents.Middleware.History` results carry `display_data` for labeling the call in a UI: the `outcome` and the `conversations` involved (`conversation_id` as a string, `title`, `last_message_at`), plus `picked_by` for a brief and `fallback` for candidates when set. It is on the `:completed` `tool_execution_update` event and in `update_tool_status/4`. Errors carry none. https://github.com/sagents-ai/sagents/pull/278
- A `:display_texts` entry of `Sagents.Middleware.History` can be a function that receives the call's arguments and returns a label, or `nil` for the built-in text. The built-in text also shows while the arguments stream. Labels are put on one line and cut to 200 characters at a word boundary. https://github.com/sagents-ai/sagents/pull/278

### Changed
- The History tools return a `%ToolResult{}` rather than `{:ok, text, processed_content}`. The result text and `processed_content` are unchanged. https://github.com/sagents-ai/sagents/pull/278

## v0.23.2

A tool can hand the UI structured data to show its call with, such as the item it picked or the candidates it found. The `:completed` tool event now carries the tool result's `display_data`. A sub-agent that was paused for approval and then finishes is now reported as completed or failed with its real result, so its `task` call no longer stays on "awaiting approval". Each run also uses less memory, because the event callbacks no longer copy the agent's tools and messages into the execution task.

**No breaking changes.** Sagents now requires LangChain `>= 0.18.0`. See the [LangChain changelog](https://github.com/brainlid/langchain/blob/v0.18.0/CHANGELOG.md) for what that release adds and changes.

### Upgrading from v0.23.1 - v0.23.2

- **LangChain v0.18.0 is now the minimum.** Read its [upgrade notes](https://github.com/brainlid/langchain/blob/v0.18.0/CHANGELOG.md) for anything that affects your app's own LangChain use.
- **Optional:** an app that persists tool status can store `display_data` from `update_tool_status/4` on `:completed`, so the call still shows it after a reload. The tool result does not keep it in storage.

### Added
- The `:completed` `tool_execution_update` event, and the `tool_info` passed to `DisplayMessagePersistence.update_tool_status/4`, carry `display_data` from the tool result. Every `:completed` event has the key. It is `nil` when the tool sets none. `result` is unchanged. https://github.com/sagents-ai/sagents/pull/269

### Changed
- Requires LangChain `>= 0.18.0`. https://github.com/sagents-ai/sagents/pull/269
- `Agent.resume/4` fires the `:on_subagent_resolved` callback when a sub-agent paused for approval finishes. The callback now takes three arguments: the interrupt data, `:completed` or `:failed`, and the `ToolResult`. Nothing called it before, so a two-argument handler never ran. https://github.com/sagents-ai/sagents/pull/275
- AgentServer's event callbacks capture only the server state fields they use, so each run no longer copies the agent's tools, middleware config and message history into the execution task. https://github.com/sagents-ai/sagents/pull/265

### Fixed
- When a sub-agent paused for approval is resumed and finishes, the parent's `task` call is reported as `:completed` or `:failed` with the sub-agent's actual result or error. Its persisted placeholder is resolved through `resolve_tool_result/4`. Before, the call stayed on "awaiting approval" and the placeholder was never replaced. https://github.com/sagents-ai/sagents/pull/275

## v0.23.1

Dependency update release. The library code is unchanged from v0.23.0.

**No breaking changes.** No code changes are needed.

## v0.23.0

Agents can now use a user's past conversations. The new `Sagents.Middleware.History` gives the main agent two tools: `ask_history`, which answers a question about past work, and `resume_work`, which finds earlier work and returns a short brief to continue from (goal, what is done, decisions, open items, a next step). Sub-agents do the searching and reading, each in its own context, so a long transcript never fills the main agent's context. An app can also offer a "Continue this conversation" button with `History.resume_conversation/3`. Searching goes through a new behaviour, `Sagents.ConversationSearch`, and `mix sagents.setup` now generates an implementation that uses PostgreSQL full-text search. See the new [Conversation History](https://github.com/sagents-ai/sagents/blob/main/docs/history.md) guide.

**No breaking changes.** An existing app keeps working after the dependency bump. The few small behavior changes are listed under Changed and Fixed. Using History in an app generated before this release is opt-in, and needs one index migration and changes to generated code.

### Upgrading from v0.22.x - v0.23.0

Read
[MIGRATION_PROMPT_v0.22.x_TO_v0.23.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.22.x_TO_v0.23.0.md).
It is written to be handed to a coding agent. It applies the template changes to a conversations context you may have customized, adds the `ConversationSearch` module, and wires the middleware into your factory.

- **Only needed to use History.** Skipping it leaves your app as it is.
- **The paging from v0.22.0 comes first.** The `ConversationSearch` module reads conversations with `load_display_messages_page/3`.
- **Build the index concurrently** in its own migration, and keep its expression and `WHERE` clause exactly as given. If they don't match the query, PostgreSQL ignores the index without an error.
- **Decide what history may see** in the new `searchable_query` filter, such as leaving out archived conversations. Search, listing and reading by id all go through it.
- An app that already has the generated `search_messages/2` keeps it. It is no longer generated, and `search_conversations/3` does not replace it: it is a separate function with a different purpose.

### Added
- `Sagents.Middleware.History` with the `ask_history` and `resume_work` tools, `resume_conversation/3` and `resume_message/2`. Results carry the conversation ids in `processed_content`, so a UI can link to the originals. https://github.com/sagents-ai/sagents/pull/267
- History is checked in code:
  - A conversation id a model submits must come from that call's own search results.
  - Every read is checked against the agent's scope.
  - The current conversation is never searched.
  - Past tool calls are shown only as one line the app writes, and past tool results are never read, except an earlier `resume_work` brief.

  https://github.com/sagents-ai/sagents/pull/267
- When a search picks one conversation, the agent is told to name it to the user, and is given the others that came close (`picked_by`, `also_considered`). When the sub-agent that chooses gives up, the conversations the search found come back as candidates for the user to pick from. https://github.com/sagents-ai/sagents/pull/267
- Resuming a conversation that itself continued another carries the earlier brief forward, and may read the conversation it continued, one step back. https://github.com/sagents-ai/sagents/pull/267
- Apps can fit History to their domain:
  - `:system_prompt`, `:tool_descriptions` and `:display_texts` set what the main agent and the user see.
  - `History.default_system_prompt/1` and `History.default_tool_description/1` return the built-in text to build on.
  - `:answer_instructions`, `:finder_instructions` and `:distiller_instructions` add to each sub-agent's instructions.

  https://github.com/sagents-ai/sagents/pull/267
- `Sagents.ConversationSearch` behaviour: `search/3`, `list_recent/2`, `read_conversation/3`, and an optional `describe_tool_call/2` that writes the one-line description of a past tool call. https://github.com/sagents-ai/sagents/pull/267
- Generated code:
  - `mix sagents.setup` generates a `ConversationSearch` module.
  - The conversations context gains `search_conversations/3`, a ranked full-text search grouped by conversation, and its index.
  - A match only in the title ranks below any match in the text.

  https://github.com/sagents-ai/sagents/pull/267
- Generated conversations context, existing functions: `list_conversations/2` takes `:since` and `:searchable`, `get_conversation/3` takes `:searchable`, and `load_display_messages_page/3` takes `from: :start`. https://github.com/sagents-ai/sagents/pull/267
- `docs/history.md` guide, and History in the README's middleware table. https://github.com/sagents-ai/sagents/pull/267

### Changed
- Cancelling a run reports a sub-agent started by a custom tool under that tool's name, not `"task"`. A tool call that started several sub-agents is reported once. https://github.com/sagents-ai/sagents/pull/267
- General-purpose sub-agents don't inherit `History`, because its tools start sub-agents of their own. https://github.com/sagents-ai/sagents/pull/267
- `SubAgent.start_subagent/5` is documented for a middleware's own tools. The docs include a working example and its `{:ok, text, %ToolResult{}}` result, and say that the call has no timeout and that killing the caller doesn't stop the sub-agent. https://github.com/sagents-ai/sagents/pull/267
- The generated conversations context no longer has `search_messages/2`, which nothing called. https://github.com/sagents-ai/sagents/pull/267

### Fixed
- Metadata that a middleware message wrote during a run, such as the title from `ConversationTitle`'s background task, was lost when the run ended, because the run's result replaced the AgentServer's state. The server now keeps those keys. https://github.com/sagents-ai/sagents/pull/267
- The `start_subagent/5` spec gave the wrong interrupt shape. It now matches the `{:interrupt, message, interrupt_data}` the function returns, which Dialyzer had flagged. https://github.com/sagents-ai/sagents/pull/267
- `docs/conversations_architecture.md` names the generator task correctly (`mix sagents.setup`). https://github.com/sagents-ai/sagents/pull/267

## v0.22.1

Middleware can now receive process messages sent to the AgentServer. A middleware that subscribes the server to a `Phoenix.PubSub` topic in `on_server_start/2` gets each broadcast in the new optional `handle_info/3` callback, so it can react when work finishes instead of polling for it. The AgentServer also no longer mistakes another process's task reply or `:DOWN` message for its own run's. Middleware can use `Task.async/1` and `Process.monitor/1` inside the server, and their messages arrive in `handle_info/3`.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.22.0 - v0.22.1

- `handle_info/3` is optional. Middleware that do not define it behave as before, and a message no middleware takes is still logged at debug level and dropped.
- A `:DOWN` message the server does not recognize no longer puts the agent into `:error`. Only the agent's own execution task going down does.

### Added
- Optional `Sagents.Middleware.handle_info/3` callback. Process messages the AgentServer does not handle itself, such as `Phoenix.PubSub` broadcasts, are offered to every middleware with a matching clause, in middleware order. See "Process Messages" in `docs/middleware_messaging.md`. https://github.com/sagents-ai/sagents/pull/258
- `[:sagents, :middleware, :info, :received]` telemetry event, emitted for each middleware that takes a process message. https://github.com/sagents-ai/sagents/pull/258

### Fixed
- The AgentServer treated any `{reference, term}` message as its execution task's result, and any unrecognized `:DOWN` as the task crashing. A reply from a `Task.async/1` or a `:DOWN` from a `Process.monitor/1` started inside the server could crash it, or end a run in flight with `:error`. Both are now matched to the task's own reference, and other replies and `:DOWN` messages go to middleware through `handle_info/3`. https://github.com/sagents-ai/sagents/pull/263

## v0.22.0

Generated apps can show a long conversation a page at a time. The persistence generator adds `load_display_messages_page/3`, which loads display messages before, after or around a given row, for infinite scrolling. Rows now sort by `inserted_at`, then `sequence`, then `id`, so no two rows tie and a page boundary never repeats or skips a row. The generated LiveView helpers also keep the screen in step with the database in two cases they missed: the `user_request_final` flags set when a user request finishes, and rows an agent saves while the LiveView's subscription is down.

**No breaking changes.** The library's own behavior is unchanged. Only the code `mix sagents.setup` and `mix sagents.gen.live_helpers` generate is different, so an existing app keeps working exactly as before after the dependency bump. Adopting the changes is opt-in and needs no database migration.

### Upgrading from v0.21.x - v0.22.0

Read
[MIGRATION_PROMPT_v0.21.x_TO_v0.22.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.21.x_TO_v0.22.0.md).
It is written to be handed to a coding agent, applies the changes to generated code you may have customized, and covers both apps that stream display message rows and apps that stream grouped items.

- **Apply the conversations context changes first.** The other steps call the private `transcript_order/2` helper it adds.
- **Add `handle_info` clauses** for `{:display_message_saved, row}` and `{:user_request_completed, report}` if your LiveView does not already route them to the helpers.
- **A reload must set `:has_messages`.** The reload after a revived subscription can be the first thing to put rows on screen. If your own reload builds groups or other items, set the flag from what it streams.

### Added
- The generated conversations context has `load_display_messages_page/3`. It takes a `before:`, `after:` or `around:` display message id and a `:limit`, and returns `%{messages, more_before?, more_after?}`. The cursor query keeps a leading `inserted_at` bound so PostgreSQL can use the index. https://github.com/sagents-ai/sagents/pull/262
- The generated conversations context has `load_user_request_display_messages/3`, which loads the rows of one user request. https://github.com/sagents-ai/sagents/pull/262
- The generated `AgentLiveHelpers.handle_user_request_completed/2` re-reads the finished request's rows and updates them on screen, which is when their `user_request_final` flags appear. https://github.com/sagents-ai/sagents/pull/262
- The generated `AgentSubscriberSession.handle_presence_diff_reporting/2` returns `{changes, revived_agent_ids}`. `handle_presence_diff/2` returns the same changes as before. https://github.com/sagents-ai/sagents/pull/262
- `MIGRATION_PROMPT_v0.21.x_TO_v0.22.0.md` for applying the template changes to an existing app. https://github.com/sagents-ai/sagents/pull/262

### Changed
- Generated display message queries order by `inserted_at`, then `sequence`, then `id`, defined once in a private `transcript_order/2`. https://github.com/sagents-ai/sagents/pull/262
- The generated `handle_display_message_saved/2` inserts the saved row into the stream instead of reloading the whole transcript. https://github.com/sagents-ai/sagents/pull/262
- The generated `handle_presence_diff/2` in `AgentLiveHelpers` reloads the transcript when the diff revives the LiveView's own agent subscription. https://github.com/sagents-ai/sagents/pull/262
- The generated `reload_messages_from_db/1` sets `:has_messages` from the rows it loads. https://github.com/sagents-ai/sagents/pull/262
- `mix sagents.gen.live_helpers` prints the `handle_info` clauses for `:display_message_saved` and `:user_request_completed`. https://github.com/sagents-ai/sagents/pull/262
- `docs/persistence.md` documents paging, and `docs/subscriptions_and_presence.md` and the README describe the `:user_request_completed` handler. https://github.com/sagents-ai/sagents/pull/262

### Fixed
- In generated LiveViews, the `user_request_final` flags reach a page that is already showing the request's rows. They are set by a bulk update that sends no row event, so they used to appear only after a reload. https://github.com/sagents-ai/sagents/pull/262
- In generated LiveViews, rows an agent saved while the subscription was down appear when presence revives the subscription. https://github.com/sagents-ai/sagents/pull/262

## v0.21.8

Two things in this release: Anthropic conversations can share a cached system prompt, and the chains that `ConversationTitle` and `Summarization` run on their own can now be metered and traced. With the new `:system_prompt_cache_control` option, the base system prompt carries its own prompt cache breakpoint. Conversations with the same tools and base prompt then reuse one cached prefix, while middleware prompts still differ per user. The title and summary chains now carry the agent's `agent_id`, `conversation_id` and `user_request_seq`, and `Summarization` accepts `:callbacks`. A host can attribute those models' token usage and spans to the conversation and user request that caused them.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.7 - v0.21.8

- sagents now requires `langchain` 0.17.0 or later, the first release where the title and summary chains take a `custom_context`. Run `mix deps.update langchain` if your lock file has an older version.
- `:system_prompt_cache_control` is opt-in. Unless you set it, the system prompt is sent as before.
- When the state has no `conversation_id`, the state that `Agent.execute/3` and `Agent.resume/4` return now carries the `:conversation_id` from the agent's `tool_context`. A sub-agent's state carries its parent's `conversation_id`. The field is virtual, so this changes nothing that is persisted.
- The conversation title task now runs with the agent's `Sagents.Middleware.ProcessContext`, so any context your `ProcessContext` applies (OpenTelemetry, Sentry, tenancy) is also applied in that task.
- A failed title now logs a "Title generation failed" warning. Before, the failure was dropped without one.

### Added
- `:system_prompt_cache_control` attribute on `Agent.new/2` and `SubAgent.Config`. It takes `true` or a `cache_control` map, and puts a prompt cache breakpoint after `base_system_prompt`, with the middleware system prompts after it. It applies only when the model and every fallback model send to Anthropic's Messages API. See "Sharing the Cached Prompt Across Conversations" in `docs/middleware.md`. https://github.com/sagents-ai/sagents/pull/257
- `:system_prompt_cache_control` also applies to `ChatReqLLM` models that reach Anthropic, including Anthropic models on Amazon Bedrock. https://github.com/sagents-ai/sagents/pull/259
- `Sagents.Middleware.Summarization` accepts `:callbacks`, which are attached to the summary chain. On the default middleware stack, pass them through `Agent.new/2`'s `summarization_opts`. https://github.com/sagents-ai/sagents/pull/260
- `Sagents.Middleware.side_chain_context/2` builds the `custom_context` for a chain a middleware runs on its own, with the same identity keys as the agent's chain. https://github.com/sagents-ai/sagents/pull/260
- The `ConversationTitle` and `Summarization` chains set `custom_context` to the agent's `agent_id`, `conversation_id` and `user_request_seq`. A title is attributed to the user request that triggered it. https://github.com/sagents-ai/sagents/pull/260

### Changed
- `Agent.execute/3` and `Agent.resume/4` put a `tool_context` `:conversation_id` on a state that has none, so middleware and the agent's chain read the same value. A sub-agent's state carries its parent's `conversation_id`. https://github.com/sagents-ai/sagents/pull/260
- The title task applies the agent's `ProcessContext`, so its spans join the agent's trace. https://github.com/sagents-ai/sagents/pull/260
- Updated dependencies, including `langchain` 0.17.0, `ecto` 3.15.0, `phoenix` 1.8.18, `phoenix_pubsub` 2.4.1, `plug` 1.20.5 and `req_llm` 1.32.0, resolving reported CVE listings. https://github.com/sagents-ai/sagents/pull/260

### Fixed
- A failed or crashed title generation now reaches `ConversationTitle.handle_message/3` through the AgentServer. Before, it was sent to the agent's execution task and lost. https://github.com/sagents-ai/sagents/pull/260

## v0.21.7

The model can now title each sub-agent it starts. While a sub-agent runs, its `task` call shows a short label such as "Investigate DESKTOP-01 state" instead of "Running task", so several sub-agents started in one turn can be told apart. Approval prompts raised inside a sub-agent carry the same label.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.6 - v0.21.7

- sagents now requires `langchain` 0.15.9 or later, the first release with `Function.display_text_from_args`. Run `mix deps.update langchain` if your lock file has an older version.
- The `:interrupted` and `:completed` tool updates for a sub-agent approval now carry the `task` call's label as `display_text` when it has one. When it has none, they still say "Task awaiting approval" and "Task completed". If your UI matched on those exact strings, match on the event's status instead.
- A `:subagent_hitl` interrupt has a new `:display_text` key when the `task` call has a label. It is absent otherwise.

### Added
- The `task` tool takes an optional `title` argument, and the system prompt asks the model to give one on every call. The title becomes the call's label and is never passed to the sub-agent. A title is collapsed to one line and cut at a word boundary within 60 characters. Without a title, the sub-agent's configured `display_text` is used, then "Running task". https://github.com/sagents-ai/sagents/pull/254

### Changed
- The `task` call is labelled through langchain's `Function.display_text_from_args`. `Sagents.Middleware.SubAgent.callbacks/1` now returns no callbacks, and the middleware no longer fires `:on_tool_call_identified` itself. https://github.com/sagents-ai/sagents/pull/254
- Updated `sobelow` to 0.19 (dev and test only). https://github.com/sagents-ai/sagents/pull/254

### Fixed
- The interrupt type table in the `Sagents.Middleware` docs lists the keys a `:subagent_hitl` interrupt actually has. https://github.com/sagents-ai/sagents/pull/254

## v0.21.6

Under `:horde`, an agent that Horde places on the node that requested its start is now built once, in the calling process. Since v0.21.4, every start through `Sagents.Session` built the agent a second time inside Horde's shared supervisor process. That second build broke test suites and evals: it ran outside the test's Ecto sandbox, without its Mimic stubs, and without the caller's `ProcessContext` (Sentry, OpenTelemetry, tenancy). It also made every other start and stop on the node wait for it. The Horde child spec still carries no agent or state.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.5 - v0.21.6

- `Sagents.AgentSupervisor.get_pid/1` can now find a supervisor whose agent is still being built, because the build runs in the supervisor's `init/1`, after its name is registered. Before using the agent, wait for the `AgentServer`: use `Sagents.AgentServer.fetch_pid/1`, `Sagents.Session.fetch_running/2`, or the return of `start_agent_sync/1`. `Session` and `start_agent_sync/1` already do this.
- `[:sagents, :agent, :built]` fires only when a hosting node builds the agent: a start placed on another node, a handover, or a supervisor restart. On v0.21.4 and v0.21.5 it fired for every `:horde` start through `Session`, so adjust any alerts or dashboards built on that rate.
- A persistence `load_state/2` error during a `Session` start now returns `{:error, reason}`, with `{:load_failed, reason}` from the `AgentServer` inside it. It used to raise a `CaseClauseError` in the caller.
- On a cluster of N nodes, Horde places about 1 start in N on the calling node. The other starts still run the router and factory twice, once in the caller and once on the hosting node. The factory and router must still not depend on the calling process. Derive context such as a tenant from the scope or `:request_opts`; see "Where the capture runs" in `Sagents.Middleware.ProcessContext`.

### Changed
- A build on the hosting node runs in the agent's own `AgentSupervisor` process, during `init/1`, not in Horde's shared supervisor process. The router's and factory's process-dictionary writes stay with that agent. https://github.com/sagents-ai/sagents/pull/252
- `Session` no longer reads the persisted conversation while building. The `AgentServer` reads it when it starts, so a start reads it once. Under `:horde` it used to be read three times. https://github.com/sagents-ai/sagents/pull/252

### Fixed
- Under `:horde`, a `Session` start that Horde places on the calling node uses the agent and state built in the caller, handed over through a node-local table. It is no longer rebuilt in Horde's `ProcessesSupervisor`, a shared process outside any test's sandbox that blocked the node's other starts and stops for the length of each build. https://github.com/sagents-ai/sagents/pull/252

## v0.21.5

Answering an `AskUserQuestion` question no longer crashes the next LLM request on models that use the Chat Completions format (OpenAI-compatible providers). This regression shipped in v0.21.1 and affected every answer and cancel. Anthropic models were not affected.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.4 - v0.21.5

- No migration is needed. A conversation saved with an answered question from v0.21.1 through v0.21.4 is converted when it loads, so an agent stuck on that error works again once it restarts on v0.21.5.

### Fixed
- `AskUserQuestion` stored an answered question's tool result `content` as a bare string instead of a list of content parts, and the Chat Completions encoder raised a `FunctionClauseError` on the next request. The answer is now a text content part. https://github.com/sagents-ai/sagents/pull/250

## v0.21.4

Two fixes for the `:horde` distribution backend. `stop_agent/2` now stops an agent even when this node's supervisor does not hold it yet, and idle agents no longer replicate their full agent and state to every node on each sync.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.3 - v0.21.4

- `AgentsDynamicSupervisor.stop_agent/2` can now return `{:error, reason}` (for example on a `:timeout`) where it returned `:ok` before. The `:reason` and `:timeout` options are now applied.
- Under `:horde`, a start through `Sagents.Session` runs the router, factory, and `State.load_or_new` twice: once in the caller and once on the hosting node. Starts already placed on another node did this.
- If you call `start_agent/1` with your own builder under `:horde`, leave `:agent` and `:initial_state` out of the start options and let the builder supply them. See `docs/clustering.md`.

### Fixed
- Under `:horde`, `stop_agent/2` returned `:ok` while the agent kept running when the registry named an `AgentSupervisor` that this node's supervisor CRDT did not hold yet. It now stops that supervisor directly by pid, and returns errors from the stop instead of swallowing them. https://github.com/sagents-ai/sagents/pull/245
- Under `:horde`, `Session` no longer puts the built `%Agent{}` and loaded `State` in the Horde child spec. Horde resends those options to every member on each sync tick, so idle agents cost tens of kilobytes each of continuous CPU and network per node. The hosting node now builds from the builder. https://github.com/sagents-ai/sagents/pull/248

## v0.21.3

A mode switch requested by a tool that returns a `LangChain.MessageExpansion` is now recorded in the conversation. This is the usual shape for a tool that starts a skill or slash command. In v0.21.2 the switch message was added only to the tool's fallback content, which the expansion replaces with its trimmed `result_content`, so the model never saw the switch.

**No breaking changes.** No code changes are needed.

### Upgrading from v0.21.2 - v0.21.3

- A tool that returns a `MessageExpansion` and requests a switch now reads `<result_content>` followed by the switch message once the expansion is applied. If you added switch wording to `result_content` yourself to work around this, remove it, or it will appear twice.

### Fixed
- When a tool's requested mode switch applies and its result carries a `MessageExpansion` with a `result_content`, the switch message is now added to `result_content` as well as to the fallback content, so the model reads it whether or not the expansion is applied. This includes the default `result_content` that `MessageExpansion.expand/3` sets. The tool's own text is unchanged, and a `nil` `result_content` (keep the content) is left alone. https://github.com/sagents-ai/sagents/pull/246

## v0.21.2

Mode switches made by tools other than `switch_mode` are now recorded in the conversation. When a tool's `AbilitySetSwitcher.request_mode_switch/2` switch applies, the target mode's switch message is added to that tool's result, in the same words a `switch_mode` call leaves. Without it, the model's tools changed for no visible reason and models called `switch_mode` for the mode they were already in. The system prompt's `## Modes` section also states the active mode up front and marks it in the list.

**No breaking changes.** No API or option changes, and no code changes are needed. The text the model sees is different, so tests that assert on the old prompt or error wording need updating.

### Upgrading from v0.21.1 - v0.21.2

- Tests asserting on `Current mode: <set>.` should look for `Active mode: <set> (<Name>).`, or `Active mode: none.` with no set active. Mode list entries read `- <set> (<Name>): ...`, with `, active` inside the parentheses for the active set.
- A tool that calls `request_mode_switch/2` no longer needs to describe the switch in its own result. A tool that already does will now say it twice; drop its own sentence.
- A set's `:switch_message` callback now also runs for switches requested by other tools.
- The system prompt changes for every agent with an `AbilitySetSwitcher`, so expect one prompt-cache miss per mode after upgrading.

### Changed
- When a tool other than `switch_mode` requests a switch that applies, the target set's switch message (its `:switch_message`, or the default) is added to that tool's result as a separate text part. The tool's own content is unchanged, so a JSON result stays parseable. A request that does not apply (the set is already active, or an earlier switch in the batch wins) adds nothing. Calls approved through HITL get the same treatment on resume. https://github.com/sagents-ai/sagents/pull/243
- The `## Modes` section of the system prompt opens with an `Active mode:` statement saying the active mode's tools are already available and not to switch to it. Each mode in the list shows its display name, and the active one is marked. https://github.com/sagents-ai/sagents/pull/243
- `switch_mode` for the mode already active returns `Already in the <Name> mode. Its tools are in your tool definitions; continue with them.` https://github.com/sagents-ai/sagents/pull/243

## v0.21.1

`AskUserQuestion` can be configured to offer a different question tool, so an app no longer needs its own tool that duplicates it. Options set the tool's name, description, display text, system prompt section, option count limits, and which arguments it takes. A resumed question's tool result is now named after the call it answers, rather than always `ask_user`.

**One breaking change:** `AskUserQuestion` rejects option keys it does not recognize. A config with a misspelled or leftover key now fails in `Agent.new/2` instead of having the key silently ignored.

### Upgrading from v0.21.0 - v0.21.1

- Check every `AskUserQuestion` config for keys other than `:response_types`, `:allow_other`, `:allow_cancel`, the new options below, and `:id`. `Agent.new/2` returns an error naming any unknown key.
- The tool schema changes, so expect one prompt-cache miss after upgrading. `options` now carries `minItems`/`maxItems`. With exactly one enabled response type, `response_type` is no longer in the schema. Calls that passed validation before still pass.
- An app that wrote its own question tool raising `:ask_user_question` interrupts can replace it with a configured `AskUserQuestion`. Questions already pending under the old tool's name still resume, and their answers keep that name.

### Added
- `AskUserQuestion` options `:tool_name`, `:description`, `:display_text`, and `:system_prompt` (a string used verbatim, or `false` for no section). The built-in prompt section names the configured tool. https://github.com/sagents-ai/sagents/pull/241
- `AskUserQuestion` options `:min_options` and `:max_options` (default 2 and 10). They are enforced when the tool runs, sent in the schema as `minItems`/`maxItems`, and used in the prompt's suggested option count. https://github.com/sagents-ai/sagents/pull/241
- `AskUserQuestion` options `:option_values` and `:context_field`. Setting either to `false` removes `options[].value` or `context` from the tool, so a "pick one" tool can take only `question` and `options` with a `label` and `description`. https://github.com/sagents-ai/sagents/pull/241
- The `AskUserQuestion` moduledoc has a "Customizing the tool" section with a full example. https://github.com/sagents-ai/sagents/pull/241

### Changed
- `AskUserQuestion.init/1` rejects unknown option keys. `:id` and the keys the agent injects are allowed. https://github.com/sagents-ai/sagents/pull/241
- With exactly one enabled response type, `AskUserQuestion` leaves `response_type` out of the tool schema and infers it. A `response_type` the model sends anyway is accepted when it names the enabled type. https://github.com/sagents-ai/sagents/pull/241

### Fixed
- A resumed `:ask_user_question` interrupt fills the answer into the interrupt's placeholder tool result. The answered result keeps the name and display text of the call it answers, rather than being renamed `ask_user` and losing its display text. The `AgentServer` `:completed` tool event uses the same name. https://github.com/sagents-ai/sagents/pull/241

## v0.21.0

Generated conversation lists show the most recently active conversation first. The persistence generator adds a `last_message_at` column to conversations, moves it forward every time a display message is added, and sorts `list_conversations/2` by it. The generated code sorted by `updated_at`, which messages never touch because they live in their own table, so the list came out in roughly creation order.

**No breaking changes.** The library's own behavior is unchanged. Only the code `mix sagents.setup` generates is different, so an existing app keeps working exactly as before after the dependency bump. Adopting the new ordering is opt-in and needs a database migration that fills in existing rows.

### Upgrading from v0.20.x - v0.21.0

Read
[MIGRATION_PROMPT_v0.20.x_TO_v0.21.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.20.x_TO_v0.21.0.md).
It is written to be handed to a coding agent, and every step comes with the searches that find the code it affects.

- **The migration fills in existing rows.** Each conversation gets the `inserted_at` of its latest display message, or its own `inserted_at` when it has none. The guide gives two ways to do it: one migration that does everything, or, for projects that keep data changes out of schema migrations, a schema migration, a separate batched fill-in, and a later `NOT NULL` migration. Choose the one that fits your project's conventions.
- **Switch the sort only after the fill-in is done.** PostgreSQL sorts NULLs first in a descending order, so sorting by `last_message_at` while rows are still unfilled puts every old conversation at the top. The guide gives a temporary sort to use until then.
- **Your generated `Conversation` schema and conversations context** need the field, the transaction version of `append_display_message/3`, and the new `order_by`. Re-running `mix sagents.setup` and diffing works too; delete the full-schema migration it writes.
- **Check your own code for `updated_at` used to mean "last active"**, such as cleanup jobs for stale conversations or a "last message" label in a list.

### Added
- The generated `Conversation` schema has a `last_message_at` field, `NOT NULL` in the generated migration. `create_changeset/2` sets it, and it is never cast from attrs. The owner index is `[owner_field, :last_message_at]`, or `[:last_message_at]` with `--owner-type none`. https://github.com/sagents-ai/sagents/pull/240

### Changed
- The generated `append_display_message/3` saves the message and sets the conversation's `last_message_at` to the message's `inserted_at` in one transaction. The update goes through `scope_query/2` and only moves the time forward, and the return values are unchanged. https://github.com/sagents-ai/sagents/pull/240
- The generated `list_conversations/2` orders by `last_message_at`, newest first, and then by `inserted_at` when two conversations share a time. Renaming a conversation or editing its metadata no longer changes its place in the list. https://github.com/sagents-ai/sagents/pull/240
- The generated migration no longer creates an index on `conversations.updated_at`. https://github.com/sagents-ai/sagents/pull/240
- `docs/conversations_architecture.md` and `docs/persistence.md` describe `last_message_at`. The stale-conversation cleanup example filters on it, and an example that passed an `order_by:` option `list_conversations/2` ignores is fixed. https://github.com/sagents-ai/sagents/pull/240

## v0.20.1

Tools see the right `context.conversation_id` for the whole run. When a tool returned a state delta, the conversation id was cleared from the merged state, so every chain built later in the same run, such as the one after a `switch_mode`, gave its tools `nil`.

No breaking changes, and no code changes are needed to upgrade.

### Fixed
- `State.merge_states/2` keeps `conversation_id` the way it keeps `agent_id`. It was reset to `nil` by the first tool state delta of a run (from `write_todos`, `switch_mode`, or `AbilitySetSwitcher.request_mode_switch/2`, for example), so tools on a chain built later in that run read `context.conversation_id` as `nil` and later spans lost `gen_ai.conversation.id`. The chain context also uses a `conversation_id` the host put in `tool_context` when the state has none. https://github.com/sagents-ai/sagents/pull/236

## v0.20.0

Ability set switching holds up across multi-mode turns. An agent can switch modes more than once in a turn, a tool batch with several switches is settled to one, and the switch result no longer reads like a full tool inventory. Any tool can now request a switch, and the `task` tool can hand work to a sub-agent running in another mode while the parent stays where it is. Interrupts that are set aside no longer break OpenAI-compatible models.

**One breaking change:** `AbilitySetSwitcher` no longer accepts `max_switches_per_run`. A config that still passes it fails in `Agent.new/2`.

### Upgrading from v0.19.x - v0.20.0

- Remove `max_switches_per_run` from every `AbilitySetSwitcher` config. There is no switch budget, and `:max_runs` bounds a run. `Agent.new/2` returns an unknown-option error naming the key until it is removed.
- The default `switch_mode` result names the new mode instead of listing the tools the switch added. A custom `:switch_message` callback still receives those tools in `info.tools`.
- Custom execution modes that call `Sagents.Mode.Steps.hint_inactive_tool_calls/2` keep working. It now delegates to `settle_ability_set_batch/2`.

### Added
- `AbilitySetSwitcher.request_mode_switch/2` returns the state a tool returns to switch modes. A requested switch rebuilds the chain, runs the entering set's `before_model/2`, and publishes the same events and telemetry as a `switch_mode` call. https://github.com/sagents-ai/sagents/pull/232
- The `task` tool takes an optional `mode` for the `general-purpose` sub-agent. The sub-agent works in that ability set and cannot switch, and the parent stays in its own set. `general_purpose_modes: false` on the SubAgent middleware turns it off. https://github.com/sagents-ai/sagents/pull/232
- `Sagents.Mode.Steps.settle_ability_set_batch/2` settles a tool batch to one switch. The first switch applies, a later `switch_mode` call gets an error naming it, and a call to a tool of the set being entered is told to retry on the next step. https://github.com/sagents-ai/sagents/pull/232
- `SubAgent` has `ability_set` and `ability_set_source` (`:requested` or `:inherited`) fields. Both are in `{:subagent_started, metadata}`, and a sub-agent's spans report its own `"sagents.ability_set"`. https://github.com/sagents-ai/sagents/pull/232

### Changed
- `max_switches_per_run` and the per-run switch count are removed from `AbilitySetSwitcher`. https://github.com/sagents-ai/sagents/pull/232
- The default `switch_mode` result names the mode and points the model at its tool definitions. The `## Modes` system prompt and the `switch_mode` description tell the model to call `switch_mode` alone. https://github.com/sagents-ai/sagents/pull/232

### Fixed
- An interrupted tool result that `State.cancel_pending_interrupts/1` or `State.clean_stale_interrupts/2` sets aside keeps its content as a list of `ContentPart`s. It was stored as a plain string, which crashed the next LLM call on `ChatOpenAI` and other OpenAI-compatible models, and every later turn of that conversation. Saved conversations with the string recover when they load. https://github.com/sagents-ai/sagents/pull/233

## v0.19.2

Agents and sub-agents can now set the failure limits of the chain they run. A new `max_refusal_count` gives refusals their own budget. A refusal is a tool call turned down before it changed anything, such as arguments that fail validation. Strict argument checks, common on Human-in-the-Loop gated calls, can then let the model correct its call without hitting "Exceeded max failure count". Saved state now keeps each tool result's `is_exception` and `is_refusal` flags.

No breaking changes, and no code changes are needed to upgrade. Both limits are opt-in, and an unset one keeps `LLMChain`'s default. Requires `langchain` `>= 0.15.7`, which changes two behaviors:

- When a failed tool call is resent with the same arguments and fails again, its error text now starts with a notice telling the model to change the call.
- `:until_success` mode fires `:on_retries_exceeded`.

### Added
- `Agent.new/2` attributes `max_retry_count` and `max_refusal_count`, each a positive integer, forwarded to the agent's `LLMChain` when set. With `max_refusal_count` set, a tool round whose errors are all refusals counts against it instead of `max_retry_count`. https://github.com/sagents-ai/sagents/pull/230
- `SubAgent.Config` and `SubAgent.new_from_compiled/1` accept the same two limits. A sub-agent uses its own values, or `LLMChain`'s defaults, and never inherits the parent agent's limits. https://github.com/sagents-ai/sagents/pull/230

### Changed
- Requires `langchain` `>= 0.15.7` for `ToolResult.is_refusal` and `LLMChain`'s `max_refusal_count`. https://github.com/brainlid/langchain/pull/696

### Fixed
- `StateSerializer` saves and restores each tool result's `is_exception` and `is_refusal`. `is_exception` used to be lost on restore. State saved by earlier versions restores both as `false`. https://github.com/sagents-ai/sagents/pull/230

## v0.19.1

Long turns are no longer cut off by the inactivity timeout. An agent that is running a turn is never stopped by it, and approved tool calls to `async: true` tools now run concurrently after a Human-in-the-Loop approval (from `langchain` v0.15.6), so a batch of slow approved calls takes about as long as the slowest one instead of the sum. Tools can report progress, which also counts as activity. An agent that loses a registry name conflict now shuts down cleanly instead of crashing, and under Horde an agent restarted after a node leaves the cluster no longer loses its registered name.

No breaking changes, and no code changes are needed to upgrade. Two behavior changes are worth checking:

- If you relied on `inactivity_timeout` to stop a turn that runs too long, it no longer does. Cancel the agent instead.
- `touch/1` updates presence `last_activity_at` at most once every 30 seconds. It still resets the inactivity timer on every call.

### Added
- `AgentServer.report_tool_progress/2` lets a running tool report progress with its own `context`. Subscribers receive `{:agent, {:tool_progress, tool_call_id, payload}}`, and the report counts as agent activity, so a long tool that reports progress keeps its agent alive. https://github.com/sagents-ai/sagents/pull/227
- `Sagents.Horde.RegistrationKeeper` re-registers a Sagents `:via` name (`:agent_server`, `:agent_supervisor`, `:sub_agents_supervisor`, `:sub_agent`, `:filesystem_server`) that the Horde registry drops while its owner is still running. It acts only for a live owner on its own node when no other process holds the name, and leaves every other key alone. `Sagents.Supervisor` starts it under `:horde`; you do not start it yourself. https://github.com/sagents-ai/sagents/pull/228
- `[:sagents, :registry, :restored]` telemetry, with `%{count: 1}` and `%{key: key, pid: pid}`, is emitted each time a name is restored, along with a warning log. https://github.com/sagents-ai/sagents/pull/228

### Changed
- The inactivity timeout never stops an agent whose status is `:running`. It re-arms instead, without updating `last_activity_at`, and the idle countdown starts when the turn ends. A long turn used to be stopped mid-run, losing its results. https://github.com/sagents-ai/sagents/pull/227
- Events published with `AgentServer.publish_event_from/2` count as activity and reset the inactivity timer, the same as `touch/1`. Debug events and `notify_middleware/3` messages do not. https://github.com/sagents-ai/sagents/pull/227
- Presence `last_activity_at` updates from activity (`touch/1` and published events) are written at most once every 30 seconds, since each presence write is broadcast across the cluster. Status changes still update presence immediately. https://github.com/sagents-ai/sagents/pull/227
- An agent's AgentSupervisor is stopped by pid, not looked up by agent id, for inactivity, no-viewers, and name-conflict shutdowns. A lookup by name could find another process once the name had moved. https://github.com/sagents-ai/sagents/pull/227
- Under `:horde`, `Sagents.Supervisor` starts `Sagents.Horde.RegistrationKeeper` before the registry, and the registry lists it as a listener. A crash of the keeper restarts the registry and everything after it through the existing `:rest_for_one` chain. https://github.com/sagents-ai/sagents/pull/228
- Requires `langchain` `>= 0.15.6`. On a Human-in-the-Loop resume, approved and edited calls to `async: true` tools run concurrently, the same as calls the model makes directly, and `:on_tool_execution_started` fires for every call before any runs. https://github.com/brainlid/langchain/pull/694

### Fixed
- Under `:horde`, an agent restarted on a surviving node after another node left could keep running with its `{:agent_supervisor, id}` name gone. Lookups then reported nothing running, and the next request started a second agent for the same conversation. The cause is a race in `Horde.Registry`, which prunes a departed node's names by key and can delete a registration made for the same key since. `Sagents.Horde.RegistrationKeeper` now restores the name. The upstream fix is https://github.com/elixir-horde/horde/pull/302. https://github.com/sagents-ai/sagents/pull/228
- An AgentServer that loses a Horde name conflict stops itself and its own AgentSupervisor with `{:shutdown, :name_conflict}`. It does not persist state over the winner's, kills a running task instead of waiting on it, and broadcasts `{:agent_shutdown, ...}` so subscribers can find the winner. It used to crash with a `KeyError`. https://github.com/sagents-ai/sagents/pull/227
- A linked process exit that arrives after a turn has ended no longer crashes the AgentServer with a `KeyError` on `:task`. https://github.com/sagents-ai/sagents/pull/227
- `docs/tool_context_and_state.md` is included in the published HexDocs extras. https://github.com/sagents-ai/sagents/pull/226

## v0.19.0

Provider tool search. An agent declares every tool up front, keeps most of them out of the model's context, and lets the model load the ones it needs by searching. The tool list and system prompt stay the same for the life of a conversation, so the prompt cache and earlier reasoning survive a load. Add `Sagents.Middleware.ToolSearch` to the stack and declare a namespace on a middleware with the new `tool_search/1` callback. It works on Anthropic and the OpenAI Responses API (`ChatAnthropic`, `ChatOpenAIResponses`, and `ChatReqLLM` on either), and every other chat model falls back to sending every tool. It is opt-in: an agent without the middleware behaves as before. Tool search is independent of ability sets, and the two compose.

**One change is not caught by the compiler.** A middleware given a custom `:id` now keeps it in a dynamic sub-agent. Code in a sub-agent that routed to such a middleware by its module name must use the custom id. The display support for searches is opt-in and needs changes to your generated persistence files to use.

### Upgrading from v0.18.x - v0.19.0

Read
[MIGRATION_PROMPT_v0.18.x_TO_v0.19.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.18.x_TO_v0.19.0.md).
It is written to be handed to a coding agent, and it is search-driven: every
step comes with the searches that find the code it affects.

- **Tool search** needs no changes to existing code. Adding the middleware and declaring namespaces is opt-in.
- **Search display rows** are opt-in. Your generated `DisplayMessage` schema and persistence module are your own copies, so an existing install gets none of the template changes from the dependency bump. The guide covers the `"tool_search"` content type, its content validation, the `extract_display_items/2` option, and the trailing-answer scan.
- **Custom middleware ids in dynamic sub-agents** are the one behavior change to check for.

### Added
- `Sagents.Middleware.ToolSearch` turns on provider tool search. It adds the provider's search tool, and its options are `:variant` (`:bm25` or `:regex`), `:catalog`, and `:namespaces` (overrides keyed by middleware entry id, where `false` keeps a middleware's tools visible). It must sit outside every ability set. https://github.com/sagents-ai/sagents/pull/224
- The optional `Sagents.Middleware.tool_search/1` callback declares a middleware's tools as one namespace, with `:namespace` and `:description`. Its `LangChain.Function`s are deferred and grouped under that namespace. Options a function sets itself win, so a middleware can keep one tool visible or split its tools across namespaces. A middleware's system prompt fragment is always sent. https://github.com/sagents-ai/sagents/pull/224
- A catalog fragment in the system prompt lists each namespace with deferred tools among the tools sent, for Anthropic models, which see nothing about deferred tools until they search. Each ability set's prompt lists only its own namespaces. https://github.com/sagents-ai/sagents/pull/224
- `Agent.new/2` validates namespaces: the name pattern, a missing or conflicting description, an unknown declaration key, and a `:namespaces` key naming no entry. It warns at ten or more functions in one namespace. The resolved index is `agent.tool_search_index`. https://github.com/sagents-ai/sagents/pull/224
- `Sagents.ToolSearch.loaded/2` reads the namespaces and tools a conversation has loaded from its history. Each message holding search results emits `[:sagents, :tool_search, :loaded]` telemetry, for `AgentServer` runs, direct `Agent.execute/3` runs, and inherited sub-agents. https://github.com/sagents-ai/sagents/pull/224
- `DisplayHelpers.extract_display_items/2` with `tool_search: true` adds a `:tool_search` display item for each search, in content order, with the tools, namespaces, provider, and query. The generator templates pass the option and accept the `"tool_search"` content type. https://github.com/sagents-ai/sagents/pull/224
- `MiddlewareEntry` has a new `tool_search` field, the entry's resolved namespace, or `nil`. https://github.com/sagents-ai/sagents/pull/224

### Changed
- `MiddlewareEntry.to_raw_spec/1` keeps a custom `:id`, and drops only an `:id` equal to the module. A middleware with a custom id used to come back in a dynamic sub-agent under its module name, and two instances of one module shared one id there. https://github.com/sagents-ai/sagents/pull/224
- The `Sagents.Middleware.tools/1` callback may return `LangChain.NativeTool`s as well as `LangChain.Function`s. https://github.com/sagents-ai/sagents/pull/224
- Requires `langchain` `>= 0.15.5`, the release with provider tool search.

## v0.18.1

Ability sets can hold any number of tools without a warning.

### Changed
- An ability set with more than 15 tools no longer logs a warning when the agent is built. A large set is a valid setup. https://github.com/sagents-ai/sagents/pull/222

## v0.18.0

Ability sets let an agent work in modes. Each mode is a named set of middleware. The model switches between modes with a `switch_mode` tool, so each LLM call sends only the active mode's tools and prompt fragments. Switching uses ordinary function calling, so it shortens the tool list on every chat model, including OpenAI-compatible services that have no tool search. It is opt-in: an agent without the switcher behaves as before.

### Added
- `Sagents.Middleware.AbilitySetSwitcher` and `Sagents.AbilitySet` for declaring ability sets. Middleware outside every set stay active in all of them. The active set is stored in `state.metadata["active_ability_set"]`, so it persists with the conversation. A switch continues the same `execute` on a chain built for the new set, and the new tools are available on the next LLM call. Calls to a tool from an inactive set get a hint naming the mode to switch to. Dynamic sub-agents inherit the parent's active set but cannot switch. See the switcher's moduledoc. https://github.com/sagents-ai/sagents/pull/220
- Each switch publishes `{:agent, {:ability_set_changed, from, to}}`, emits `[:sagents, :ability_sets, :switched]` telemetry, and runs the optional `:on_switch` callback. Spans carry a `sagents.ability_set` attribute. The tool result for a switch lists the newly available tools, and can be customized per set with `:switch_message`. https://github.com/sagents-ai/sagents/pull/220
- `State.delta/1` builds a tool's state delta holding only the changes. It leaves the todos untouched unless `:todos` is given. `docs/middleware.md` now uses it, and explains why returning `context.state` or a bare `%State{}` causes problems. https://github.com/sagents-ai/sagents/pull/220
- `MiddlewareEntry` has a new `ability_sets` field. It is `nil` for middleware outside every set. https://github.com/sagents-ai/sagents/pull/220

### Changed
- `State.merge_states/2`, given a plain map without a `:todos` key, now leaves the todos untouched. It used to clear them. Merging a `%State{}` struct works as before: its default `todos: []` still clears the list, so use `State.delta/1` for tool deltas. https://github.com/sagents-ai/sagents/pull/220
- Requires `langchain` `>= 0.15.4`.

## v0.17.1

Human-in-the-loop now only asks a human about tool calls that can actually run.

### Added
- HITL checks each gated tool call before interrupting, using the tool's own `:parse_args` parser (which can take the tool context) or the required-parameter check. A call the tool refuses is not put to a human. It is answered with the tool's error message so the model can correct it. If no call needs approval, the batch runs immediately. Refused calls in a mixed batch are recorded in `interrupt_data.pre_decided` and stay rejected on resume, including in sub-agents. A new docs section, "Parsing arguments with the tenant scope" in `docs/tool_context_and_state.md`, shows a context-aware parser. https://github.com/sagents-ai/sagents/pull/217
- `HumanInTheLoop.check_for_interrupt/3` takes a `:parse_arguments` option and can return `{:settle, tool_calls, pre_decided}`. `HumanInTheLoop.pre_decided_decisions/2` and `HumanInTheLoop.remove_approval_placeholders/1` are new. `AgentUtils.build_full_decisions/5` accepts an optional `pre_decided` map. https://github.com/sagents-ai/sagents/pull/217

### Changed
- Requires `langchain` `>= 0.15.3` for `LLMChain.parse_tool_call_arguments/2`.
- Deprecated `AgentUtils.check_for_hitl_interrupt/2` in favor of `HumanInTheLoop.check_for_interrupt/3`. https://github.com/sagents-ai/sagents/pull/217

## v0.17.0

A big release. Two changes make agents more fit for production work that is billed
and approved:

- **User requests.** Each human message, and all the work done for it, is now
  one numbered *user request*. It covers every run, model turn, tool call,
  sub-agent, summarization, and `ask_user` or HITL pause it took. Each message
  and display row carries its request number. When a request finishes, the
  host is told its status, final answer, and total token usage, including
  sub-agents and summarization. That is what you need to fold a finished
  request's work behind its answer in the UI, or to bill per request. The
  demo app does both.
- **Agent resilience and durable approvals.** A slow or backed-up
  `Phoenix.Presence` can no longer crash an agent. A restarted agent resumes
  from the latest persisted conversation rather than an older snapshot. A
  pending HITL approval, and a tool the user already approved, now survive the
  agent process. An agent that crashes or moves to another node comes back
  still waiting for the approval, and an approved tool's side effect is never
  silently lost.

**Neither change is caught by the compiler.** A dependency bump compiles
cleanly and can still break at runtime. A LiveView with no catch-all
`handle_info` crashes on the new events. A `persist_state/3` that matches on
the lifecycle makes every approval fail. A `case` with no fallback raises on
the new `{:error, {:outcome_unknown, reason}}` result. Read the migration guide
before upgrading.

### Upgrading from v0.16.x - v0.17.0

Read
[MIGRATION_PROMPT_v0.16.x_TO_v0.17.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.16.x_TO_v0.17.0.md).
It is written to be handed to a coding agent, and it is search-driven: every
step comes with the searches that find the code it affects.

- **Part 1, user requests,** adds two `display_messages` columns, a new
  `user_requests` ledger table, three context functions, and the optional
  `complete_user_request/3` callback. Your generated persistence modules are
  your own copies, so an existing install gets none of this from the
  dependency bump. Handling the two new events is required. The rest is opt-in.
- **Part 2, resilience and approvals,** needs no template or database changes.
  It covers the new `:outcome_unknown` error and the copy to show for it, the
  new `:on_resume` persistence lifecycle, `load_state/2` running on every agent
  start, the placeholder results that now end an interrupted HITL state, and
  test updates for asynchronous presence.

Each part ends with checks that confirm the upgrade is actually wired up. A
green test suite alone does not prove it.

### Added

- User requests: per-conversation request numbering on `State`, messages, and
  display rows, the `{:user_request_started, _}` and
  `{:user_request_completed, report}` events, the optional
  `DisplayMessagePersistence.complete_user_request/3` callback, and a generated
  `user_requests` ledger with token usage summed across sub-agents and
  summarization.
  [#213](https://github.com/sagents-ai/sagents/pull/213)
- `Sagents.PresenceWriter`, a per-node process that makes presence writes for
  agents so they never wait on the tracker.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- A per-tool `recovery:` policy on `interrupt_on` (`:report_unknown` or
  `:reexecute`) for an approved tool interrupted by the agent stopping.
  [#215](https://github.com/sagents-ai/sagents/pull/215)

### Changed

- Lifecycle calls return `{:error, {:outcome_unknown, reason}}` when the agent
  took the call and then failed. `{:error, :agent_not_running}` now means only
  that the request never reached a running agent.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- `AgentServer` loads persisted state in its own `init/1` on every start, and
  `persist_state/3` is called with a new `:on_resume` lifecycle before approved
  tools run.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- An interrupted HITL state ends with placeholder tool results, which is how
  the pending approval is persisted.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- A run that errors or crashes stops its sub-agents, as a cancel does.
  [#213](https://github.com/sagents-ai/sagents/pull/213)

### Fixed

- Agents crash-looping when presence calls timed out under load.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- A restarted agent overwriting newer turns with the state it booted from.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- HITL approvals and approved tool results lost when the agent process
  stopped, and middleware tool callbacks not firing for approved calls.
  [#215](https://github.com/sagents-ai/sagents/pull/215)
- A node using its own view of the cluster instead of the Horde membership set
  by nodes it cannot see yet.
  [#211](https://github.com/sagents-ai/sagents/pull/211)

## v0.16.2

The `ask_user` tool no longer requires a `value` on each option. Some models
leave it out, and the tool refused those calls until the turn failed with
"Exceeded max failure count". The label is now used as the value when one is
missing, so the model gets back the answer the user actually picked.
`ConversationTitle` also accepts `:callbacks`, so title generation can be
observed and metered like the agent's own LLM calls.

No code changes are required. One result format changes, described below.

### Upgrading from v0.16.1 - v0.16.2

**Multi-select answers are a bullet list.** Labels can contain commas, so a
comma-joined answer could not be split back apart. The tool result for a
`multi_select` question, and the transcript message from `user_facing_attrs/2`,
now list one selection per line:

```
User selected:
- postgresql
- redis
```

instead of `User selected: postgresql, redis`. Single-select and freeform
answers are unchanged. Update any host tests or parsing that match the old
comma-joined text. Code that needs the answer should read the new structured
`processed_content` (see Added) instead of parsing the text.

Hosts that render options and post back `option.value` need no changes: every
normalized option still has a `:value`, and persisted interrupts with the old
shape still restore and resume.

### Added

- `ConversationTitle` accepts a `:callbacks` option, a list of LangChain
  callback maps attached to the title chain. Use it to record token usage or
  observe the title model's calls, which the agent's callbacks never see. The
  generated factory shows how to set it.
  [#210](https://github.com/sagents-ai/sagents/pull/210)
- A resolved `ask_user` tool result carries the answer in `processed_content`
  for host code (not sent to the LLM):
  `%{type: :answer, selected: [%{label:, value:}], other_text:}` or
  `%{type: :cancel}`.
  [#209](https://github.com/sagents-ai/sagents/pull/209)

### Changed

- `ask_user` option `value` is optional. When omitted (or `nil`, empty, or not
  a string), the label is used, and the tool schema and system prompt no longer
  prompt the model to invent one.
  [#209](https://github.com/sagents-ai/sagents/pull/209)
- `ask_user` multi-select results and transcript messages are a Markdown bullet
  list instead of a comma-joined string.
  [#209](https://github.com/sagents-ai/sagents/pull/209)
- `ask_user` labels are normalized to a single trimmed line rather than
  refused, and labels and values must both be unique after normalization.
  [#209](https://github.com/sagents-ai/sagents/pull/209)

### Fixed

- `ask_user` calls whose options lacked a `value` were refused until the turn
  failed with "Exceeded max failure count". Refusals for genuinely bad options
  (missing label, plain strings instead of objects) now include a correct
  example the model can follow.
  [#209](https://github.com/sagents-ai/sagents/pull/209)

## v0.16.1

Fixes a HITL bug that could approve the wrong tool. When an interrupt held
several tool calls and the user decided them in an order other than first to
last, each decision was applied to whichever tool held that position, not the
tool the user chose. Rejecting the second tool and then approving the first ran
the second tool and rejected the first. Hosts that only ever decide the first
pending tool were not affected.

Code that worked correctly before still works the same way.
`AgentUtils.advance_hitl_decisions/3` gains one return value, described below.

### Upgrading from v0.16.0 - v0.16.1

**New return value.** `AgentUtils.advance_hitl_decisions/3` returns
`{:error, :not_pending}` when no pending tool matches: an index outside the
pending list, an empty list, or a `tool_call_id` that was already decided (for
example, a repeated click). Before, those calls quietly recorded a decision for
the wrong tool, or resumed with a made-up one. Nothing is recorded now. Add a
clause wherever you `case` on the result, including the generated
`handle_hitl_decision/3` helpers. Without one, the call raises
`CaseClauseError`:

```elixir
case AgentUtils.advance_hitl_decisions(socket.assigns, tool_call_id, :approve) do
  {:resume, decisions, changes} -> ...
  {:more, changes} -> ...
  {:error, :not_pending} -> {:noreply, socket}
end
```

To pick up the matching changes in generated code, re-run the generator or copy
the `handle_hitl_decision/3` change from `priv/templates/agent_live_helpers.ex.eex`.

**Decisions carry a `:tool_call_id`.** Decisions built by
`advance_hitl_decisions/3` now look like
`%{type: :approve, tool_call_id: "call_1"}`. Update host tests that compare the
accumulated `hitl_decisions` exactly.

**Don't mix decisions with and without ids.** In one resume, either every
decision carries a `:tool_call_id` or none does. A list mixing the two is
refused.

### Added

- `advance_hitl_decisions/3` accepts a `tool_call_id` as well as an index. A
  UI that shows several pending tools at once should use the id, because
  positions shift as tools are decided.
  [#207](https://github.com/sagents-ai/sagents/pull/207)
- `AgentUtils.pair_decisions/2` matches each HITL decision to the tool it was
  made for: by `:tool_call_id` when decisions carry one, by position otherwise.
  [#207](https://github.com/sagents-ai/sagents/pull/207)
- HITL decisions passed to `AgentServer.resume/2` or `Agent.resume/3` may name
  their tool with `:tool_call_id` and come in any order. Duplicate, unknown, or
  missing ids are rejected.
  [#207](https://github.com/sagents-ai/sagents/pull/207)

### Fixed

- HITL decisions made out of order are applied to the tools they were made
  for, in both `HumanInTheLoop` and `SubAgent.resume`. `allowed_decisions` is
  checked against that same tool.
  [#207](https://github.com/sagents-ai/sagents/pull/207)

## v0.16.0

Agents moved between nodes by Horde are built by the node that runs them. During
a rolling deploy, a handed-over agent no longer comes back with the previous
build's configuration and tool functions it cannot call. Also, a model whose
response was cut off is told why its tool calls did not run.

No function signatures change. The minor version reflects a new requirement on
the factory and router used with `Sagents.Session`, described below.

### Upgrading from v0.15.3 - v0.16.0

**Factories and routers may run outside the calling process.** `Sagents.Session`
now starts every agent with a builder that re-runs your `Sagents.FactoryRouter`
and `Sagents.Factory`. That builder runs on the node hosting the agent, inside a
supervisor, whenever the agent lands somewhere other than the node run that
built it: a Horde handover, a start Horde placed on another member, or an agent
holding functions its node cannot call (for example after a hot code reload in
development). A router or factory that reads the caller's process dictionary,
uses `self()`, or relies on Logger or tracing context the caller set must build
from its arguments instead. Pass per-request inputs through the scope and
`:request_opts`.

**New start result.** `AgentsDynamicSupervisor.start_agent/1`,
`start_agent_sync/1`, and `AgentSupervisor.start_link_sync/1` can return
`{:error, :stale_closures}`, and `AgentSupervisor.start_link/1` can return
`:ignore`. This happens when the options hold an anonymous function the hosting
node cannot call and no `:builder` is given. Agents started through `Session`
always have a builder.

### Added

- `:builder` start option (`{module, function, args}`) for `AgentSupervisor`
  and `AgentsDynamicSupervisor`, called on the hosting node to build the agent
  when the one given cannot be trusted there. `Session` supplies one
  automatically. Emits `[:sagents, :agent, :built]`.
  [#204](https://github.com/sagents-ai/sagents/pull/204)
- `Sagents.Closures.stale_modules/1` reports anonymous functions in a term that
  the local node cannot call.
  [#203](https://github.com/sagents-ai/sagents/pull/203)
- `[:sagents, :agent, :stale_closures]` telemetry event when a start is refused
  for that reason. [#203](https://github.com/sagents-ai/sagents/pull/203)

### Changed

- `AgentsDynamicSupervisor.start_agent/1` records the requesting node in the
  child spec, so a start can be told apart from a handover.
  [#204](https://github.com/sagents-ai/sagents/pull/204)
- `PatchToolCalls` answers the tool calls of a response cut off at the output
  token limit with an error saying none of them ran and asking for smaller
  output, instead of the generic cancellation message.
  [#205](https://github.com/sagents-ai/sagents/pull/205)
- Clustering and deployment guides describe how a moved agent is rebuilt, and
  `Sagents.Factory` documents where a factory runs.
  [#203](https://github.com/sagents-ai/sagents/pull/203),
  [#204](https://github.com/sagents-ai/sagents/pull/204)

### Fixed

- An agent handed over by Horde to a node on a different build no longer runs
  with tool closures that raise `BadFunctionError` on every call until its
  inactivity timeout. [#203](https://github.com/sagents-ai/sagents/pull/203),
  [#204](https://github.com/sagents-ai/sagents/pull/204)

## v0.15.3

Picks up `langchain` 0.14.3. A provider can now report whether the model ended
its turn (`end_turn`), and the agent follows that report ahead of the narration
label. A response the provider cut off now ends the run as an error instead of
being returned as a finished turn.

### Upgrading from v0.15.2 - v0.15.3

No API changes. One behavior change is worth checking: when the model's
response is cut off by the output token limit, the context window, or the
provider's content filter, `Agent.execute/3` returns
`{:error, %LangChainError{type: "response_truncated"}}` (or
`"content_filtered"`) instead of `{:ok, state}`. An `AgentServer` ends in
status `:error` rather than `:idle`. Tool calls in a cut-off response are not
executed. The partial message still reaches the transcript, marked with its
`"stop_reason"`, and no separate error row is written for it. Hosts that
treated a `"length"` stop reason as a normal finished turn should expect the
error status alongside it.

### Changed

- The declared `langchain` requirement is raised to `>= 0.14.3`.
  [#199](https://github.com/sagents-ai/sagents/pull/199)
- A response with status `:length` or `:content_filtered` ends the run with a
  `"response_truncated"` or `"content_filtered"` error.
  [#199](https://github.com/sagents-ai/sagents/pull/199)
- An assistant message the provider reports as not ending the turn
  (`end_turn: false`) keeps the agent running, and `end_turn: true` ends the
  turn even on narration. [#199](https://github.com/sagents-ai/sagents/pull/199)

### Fixed

- `AgentServer` no longer writes an error row under a cut-off message that is
  already shown in the transcript with its `"length"` or `"content_filtered"`
  stop reason. A cut-off response with nothing displayable still gets the
  error row. [#199](https://github.com/sagents-ai/sagents/pull/199)

## v0.15.2

An agent keeps running when the model narrates instead of answering.

OpenAI's Responses API labels some assistant messages as commentary, a preamble
such as "I'll check the deployment status first." GPT-5.x models on tool-heavy
runs often send one with no tool calls attached. An agent treated that as the
end of its turn: the run returned `{:ok, state}` on a sentence of intent, the UI
cleared its progress indicator, and `until_tool` runs failed with
`until_tool_not_called`. The agent now runs the model again after a message that
is entirely narration.

No breaking changes. The minimum `langchain` version is raised to `0.14.2`,
which provides the narration label and the chain continuation this relies on.

Hosts can tell narration from a reply when rendering. Each text and thinking
item from `DisplayHelpers.extract_display_items/1` carries an `"utterance"` key
in its `content`, holding `"narration"` or `"answer"`. The key is absent when
the model did not label the part, so a host that ignores it renders exactly as
before. Display rows built from `extract_display_items/1` store it with no
migration. A host that builds its own content map should copy the key across,
or a reloaded conversation renders every preamble as a reply.

### Added

- `Sagents.Message.DisplayHelpers.narration?/1` reports whether a message is
  narration. A message holding narration and an answer is not narration.
  [#197](https://github.com/sagents-ai/sagents/pull/197)
- Display items carry a per-item `"utterance"` key (`"narration"` or
  `"answer"`), and the generated display message schema documents it.
  [#197](https://github.com/sagents-ai/sagents/pull/197)

### Changed

- The declared `langchain` requirement is raised to `>= 0.14.2`.
  [#197](https://github.com/sagents-ai/sagents/pull/197)

### Fixed

- An assistant message made up entirely of narration no longer ends the agent's
  turn, for both `ChatOpenAIResponses` and `ChatReqLLM`, including `until_tool`
  runs. The narration label survives a `StateSerializer` round trip, so a
  restored conversation classifies the same way.
  [#197](https://github.com/sagents-ai/sagents/pull/197)

## v0.15.0

One process subscribed to two agents could not tell their events apart. Every
main-channel event was `{:agent, event}`, and the fan-out is a direct `send/2`,
so there was no sender, no topic, and no payload field to recover identity from.
Two agents streaming into one mailbox interleaved with nothing to separate them.

A subscription can now carry a **tag**, and every event delivered on it names
its source:

```elixir
# Unchanged. Still {:agent, event}.
Subscriber.subscribe_to_agent(subs, agent_id)

# Library-supplied identity: {:agent, agent_id, event}
Subscriber.subscribe_to_agent(subs, agent_id, tagged: true)

# Host-supplied routing key: {:agent, card_id, event}
Subscriber.subscribe_to_agent(subs, agent_id, tag: card_id)
```

The tag lives in the subscription rather than in the agent, so two hosts watching
the same agent can address it differently, and a host can use a key it already
has, a card id or a `{:note, id}` tuple, instead of keeping an
`agent_id => element` map purely to undo the library's choice.

| Channel | Untagged | Tagged |
| --- | --- | --- |
| `:main` | `{:agent, event}` | `{:agent, tag, event}` |
| `:debug` | `{:agent, {:debug, event}}` | `{:agent, tag, {:debug, event}}` |
| filesystem | `{:file_system, change_info}` | `{:file_system, tag, change_info}` |

`nil` is a legal tag: the option is read as "was `:tag` given", not "is the value
truthy". The shape covers every delivery on a subscription: live broadcasts, the
status snapshot sent at subscribe time, events broadcast during the agent's boot
when the subscription was seeded through `:initial_subscribers`, and the
re-subscription that follows a producer crash. A subscription that starts
`:pending` because its agent is not running yet comes back carrying its tag.

**The tagging change breaks nothing in your application.** A subscription that
asks for no tag receives byte-identical messages to v0.14.0 on every channel.
Upgrade the dependency, change no host code, and every event arrives exactly as
it did before.

The release does carry one breaking change, unrelated to tagging: `Agent.new/2`
raises on options passed in its attributes map, the deprecation v0.14.3
announced. See
[Agent.new/2 raises on misplaced options](#agentnew2-raises-on-misplaced-options).

### Adding a tag is a breaking change *within your own app*

`Phoenix.LiveView.Channel` calls `view.handle_info/2` whenever the view exports
it at all. So a host with no catch-all raises `FunctionClauseError` on the first
event of an unexpected shape and crashes loudly, while a host **with** a
catch-all silently swallows every event: the app stays up, the agents run, the
state persists, and the UI never updates, with nothing in the logs.

The more defensively written host is the one that gets the silent failure.
Anyone adding a tag to an existing subscription must update that subscription's
`handle_info` clauses in the same change.

The trap has a second edge. Every path that subscribes to a given agent must
agree on the tag: a publisher keeps one entry per `{channel, pid}`, so whichever
path subscribes last decides the envelope. A load path that tags and an action
path that does not gives a conversation whose event shape changes the first time
the user does something. In a generated app that means `AgentLiveHelpers` and the
`Coordinator`'s `Sagents.Session` calls, which the v0.15.0 templates keep in step
through a single `@subscribe_opts` attribute.

### Which subscription an event concerns

Two consumer-side helpers already computed the answer and discarded it. They now
report it on request:

```elixir
{:matched, sub_key, new_subs} =
  Subscriber.handle_publisher_down(subs, ref, reason, report: true)

{new_subs, revived_keys} =
  Subscriber.handle_presence_diff(subs, topic, payload, report: true)
```

`report: true` is opt-in for the same reason the tag is. Without it both return
exactly what they returned in v0.14.0, namely `{:matched, new_subs} | :no_match`
and a bare subs map, so an existing host keeps working untouched. That includes
a generated `AgentSubscriberSession` that a dependency bump never touches.

`subs` is now guarded as a map on every clause of `handle_presence_diff/4`,
including the one that ignores the payload. Feeding the reporting tuple back in
on the next diff is the mistake that guard catches, and Elixir 1.19's type checker
rejects it at compile time rather than letting it surface as a `BadMapError`
raised two events later from inside the library.

### The generator emits the tagged shape

`mix sagents.setup` now produces a host that is tagged from the start: events
arrive as `{:agent, agent_id, event}` and the emitted `handle_info` examples
match. That costs a single-conversation socket one wildcard per clause and means
a host that later opens a second panel adds a subscription rather than reworking
every clause it already wrote.

Your generated files are copies. A dependency bump does not update them, so
existing apps stay on the bare envelope until they choose otherwise.

### Producer-side signature changes

Only reached by a host that implemented its own producer on
`use Sagents.Publisher`, and only if it wants tags. All three take defaults, so
existing calls are unaffected:

```elixir
Sagents.Publisher.State.add/3      → add/4       # trailing tag, defaults :untagged
Sagents.Publisher.State.seed/2     → seed/3      # trailing default_identity
Sagents.Publisher.subscribe/3      → subscribe/4 # trailing tag
Sagents.Publisher.broadcast/3      → broadcast/4 # trailing per-subscriber envelope fun
```

`Sagents.Publisher.State.resolve_tag/2` is the single interpreter of `:tag` and
`:tagged`; `tag_to_opts/1` is its inverse, which is how a revived subscription
round-trips its tag back through the public subscribe path.

### Agent.new/2 raises on misplaced options

`Agent.new/2` and `Agent.new!/2` raise `ArgumentError` when one of their options
appears in the attributes map instead of the second argument. v0.14.3 logged a
warning in this case and announced the raise for this release.

`Ecto.Changeset.cast/3` drops keys it does not recognize, so an option placed
among the attributes was discarded and the agent was built with a configuration
other than the one asked for. An agent told to `replace_default_middleware`
received the full default stack anyway, and an `interrupt_on` config never
reached `HumanInTheLoop`, leaving tools ungated that were meant to require
approval. Nothing failed at the call site, and the mistake surfaced later as
behavior nobody had configured.

Six keys are rejected, in either atom or string form:

```
:replace_default_middleware
:todo_opts
:filesystem_opts
:summarization_opts
:subagent_opts
:interrupt_on
```

Move them to the second argument:

```elixir
# Raises ArgumentError
Agent.new(%{model: model, replace_default_middleware: true, middleware: [MyMiddleware]})

# Correct
Agent.new(%{model: model, middleware: [MyMiddleware]}, replace_default_middleware: true)
```

To find the call sites in your own code:

```
grep -rnE "replace_default_middleware|todo_opts|filesystem_opts|summarization_opts|subagent_opts|interrupt_on" lib test
```

The factory generated by `mix sagents.setup` already passes its options
correctly, so a generated factory needs no change unless it was edited by hand.

Fixing a call site changes behavior, because the option takes effect once it is
read. With `replace_default_middleware` honored, the default middleware
(TodoList, FileSystem, SubAgent, Summarization, PatchToolCalls) is absent along
with its tools and system prompt text, so tests that counted on them may need
updating. With `interrupt_on` honored, invalid values such as `:always` fail
`HumanInTheLoop` initialization; use `true`, `false`, or a config map.

### Upgrading from v0.14.x to v0.15.0

Read
[MIGRATION_PROMPT_v0.14.x_TO_v0.15.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.14.x_TO_v0.15.0.md).
It is written to be handed to a coding agent.

It covers the required `Agent.new/2` fix first, then the optional work of
adopting the tagged shape. An app that adopts no tags keeps working.

### Changed

- `Agent.new/2` raises `ArgumentError` when `replace_default_middleware`,
  `todo_opts`, `filesystem_opts`, `summarization_opts`, `subagent_opts`, or
  `interrupt_on` is passed in the attributes map. v0.14.3 logged a warning and
  built the agent without the option.
  [#194](https://github.com/sagents-ai/sagents/pull/194)
- The declared `langchain` requirement is raised to `>= 0.14.1`, the floor the
  tool result expansion added in v0.14.2 needs. Dependency resolution enforces
  it rather than the release notes alone, so `mix deps.get` upgrades `langchain`
  or reports the conflict.
  [#195](https://github.com/sagents-ai/sagents/pull/195)

## v0.14.3

Subagents keep their configured run budget and the caller's tracing context.
`Sagents.Agent.new/2` now warns when one of its options is passed in the
attributes map.

No breaking changes and no migration.

### Deprecation

`Agent.new/2` reads `replace_default_middleware`, `todo_opts`,
`filesystem_opts`, `summarization_opts`, `subagent_opts`, and `interrupt_on`
from its second argument. `Ecto.Changeset.cast/3` drops keys it does not
recognize, so one of these placed in the attributes map is ignored: an agent
asked to `replace_default_middleware` gets the full default stack, and an
`interrupt_on` config never reaches `HumanInTheLoop`.

Such a call now logs a warning naming each misplaced key. **It will raise in
v0.15.0.** Move them to the second argument:

```elixir
# Warns, and replace_default_middleware has no effect
Agent.new(%{model: model, replace_default_middleware: true, middleware: [MyMiddleware]})

# Correct
Agent.new(%{model: model, middleware: [MyMiddleware]}, replace_default_middleware: true)
```

The factory generated by `mix sagents.setup` already passes its options
correctly, so a generated factory needs no change unless it was edited by hand.
To find other call sites, search for the option names:

```
grep -rnE "replace_default_middleware|todo_opts|filesystem_opts|summarization_opts|subagent_opts|interrupt_on" lib test
```

Once an option is moved it takes effect, which can change behavior. With
`replace_default_middleware` honored, the default middleware (TodoList,
FileSystem, SubAgent, Summarization, PatchToolCalls) and their tools and system
prompt text are no longer present. Tests that depended on them, such as LLM
stubs that count messages expecting a system message, may need updating. With
`interrupt_on` honored, invalid values such as `:always` fail `HumanInTheLoop`
initialization; use `true`, `false`, or a config map.

### Changed

- `Agent.new/2` logs a warning naming each option found in the attributes map.
  [#192](https://github.com/sagents-ai/sagents/pull/192)
- The `Sagents`, `Sagents.Agent`, and `Sagents.Middleware.PatchToolCalls` module
  docs show options in the second argument of `Agent.new/2`.
  [#182](https://github.com/sagents-ai/sagents/pull/182)
- The `usage_rules` dev dependency is upgraded to 1.2.8 for CVE-2026-82710 and
  configured through `mix.exs`. It is dev-only, so applications using `sagents`
  are unaffected. [#191](https://github.com/sagents-ai/sagents/pull/191)

### Fixed

- A subagent's configured `max_runs` is carried through to execution instead of
  falling back to the default of 50. The budget is checked before the next LLM
  call, so tools returned by the last permitted response still run, including an
  `until_tool` target and an approved `HumanInTheLoop` tool on resume.
  [#183](https://github.com/sagents-ai/sagents/pull/183)
- Subagents run inside the caller's OpenTelemetry context, so their spans join
  the parent trace. [#187](https://github.com/sagents-ai/sagents/pull/187)

## v0.14.2

A tool can now deliver material as conversation messages, and the model reads
them on its very next LLM call in the same run.

No breaking changes, but this release requires LangChain v0.14.1 or later.

### Upgrading from v0.14.1 - v0.14.2

Upgrade `langchain` to v0.14.1 or later alongside `sagents`:

```
mix deps.update langchain sagents
```

### Added

- **Tool results that expand into messages.** A tool that returns
  `LangChain.MessageExpansion.expand/3` has its result expanded into messages
  (at the roles it chooses) before the next LLM call, and its tool result is
  trimmed to the short `result_content`. The expansion runs as the first step of
  `Sagents.Modes.AgentExecution`, so tools approved through `HumanInTheLoop`
  expand on resume just like ungated tools. A turn that interrupts or satisfies
  an `until_tool` contract ends without expanding. Expanded messages are saved in
  `Sagents.State` but fire no `:on_message_processed` callback, so they produce
  no transcript rows.
  [#189](https://github.com/sagents-ai/sagents/pull/189)
- Docs and a `@spec` for `Sagents.Subscriber.subscribe_to_agent/4`.
  [#186](https://github.com/sagents-ai/sagents/pull/186)

## v0.14.1

A newly started agent is now reachable by every caller by the time
`Sagents.AgentsDynamicSupervisor.start_agent_sync/1` reports it ready.

No breaking changes and no migration.

### Fixed

- **`start_agent_sync/1` could report an agent ready before callers could reach
  it.** Its readiness wait polled the `AgentSupervisor`'s registration rather
  than the `AgentServer`'s, and the two are made at different points in startup:
  a supervisor registers before its own `init/1` runs, while its `AgentServer`
  child registers only once that `init/1` has loaded persisted state. A caller
  acting on the premature success got `:agent_not_running` from its very next
  call, leaving the fresh agent idle until its inactivity timeout. Most visible
  under the `:horde` backend, where the two registrations reach another node at
  different times.
  [#184](https://github.com/sagents-ai/sagents/pull/184)

### Changed

- `start_agent_sync/1` now waits on the `AgentServer` itself, so the wait spans
  the persisted-state load. A start that exceeds `:startup_timeout` (default
  5000ms) returns `{:error, :timeout_waiting_for_agent}` where it previously
  returned success and failed downstream. The success and error shapes are
  unchanged.
  [#184](https://github.com/sagents-ai/sagents/pull/184)

## v0.14.0

A subscriber process that switches between conversations now hands back the
viewer-presence entry it held on the one it left. `Sagents.Presence.track/4`
tracks `self()`, and a LiveView is the same process for every conversation it
shows, so an entry taken when one opened survived the switch to the next.
`Sagents.AgentServer` reads the viewer list to decide an idle agent may *not*
shut down yet, so each stale entry pinned an agent for its full inactivity
timeout. `Phoenix.Presence` reaps entries when the tracked process dies, so
closing the tab cleans up perfectly, which is what kept the leak invisible in
development and visible only in production.

`Sagents.ViewerPresence` is the new home for that bookkeeping. It records what
Presence actually holds for the calling process, keyed per conversation, because
`Phoenix.Tracker` answers `:ok` to an untrack of a key it never tracked: a
release aimed at the wrong viewer id reports success while leaving the real entry
in place. It holds a **set**, not a slot, which is the groundwork for a host
viewing several agents at once.

**Nothing here breaks your application.** Upgrade, change no host code, and your
app compiles clean, passes its tests, and behaves as v0.13.2 did, plus the
shutdown-timer fix below. The leak is also still there: the functions that fix it
live in modules `mix sagents.setup` generated into your app, which a dependency
bump does not touch.

### Upgrading from v0.13.x to v0.14.0

Read
[MIGRATION_PROMPT_v0.13.x_TO_v0.14.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.13.x_TO_v0.14.0.md).
It is written to be handed to a coding agent, and because the compiler gives
almost no signal here, it ships the searches that find the affected call sites.

In short: `AgentSubscriberSession` gains a `tracked_viewers` record and four
functions replacing `maybe_track_viewer/2`; `AgentLiveHelpers` funnels every open
through one path that leaves the previous conversation first; and your own code
needs auditing, which is where the real risk is. A hand-rolled
`Coordinator.track_conversation_viewer/3` in a `mount/3`, or a direct
`:conversation_id` assign before a navigate, puts the leak back with every
generated file correctly updated.

Two rules keep it fixed: never assign `:conversation_id` directly, and never call
the coordinator's viewer-presence functions from host code.

No database migration.

### Added

- `Sagents.ViewerPresence`, holding the viewer-presence entries a subscriber
  process owns as `%{conversation_id => viewer_id}`. `track/4`, `untrack/3` and
  `untrack_all/2` are incremental; `sync/3` declares the set being viewed now and
  diffs it against what is held. Prefer `sync/3`: the incremental pair can
  accumulate entries, since nothing here knows when one of the host's panels went
  away. [#180](https://github.com/sagents-ai/sagents/pull/180)
- `Sagents.ViewerPresence` behaviour callbacks `track_conversation_viewer/3` and
  `untrack_conversation_viewer/2`, which the generated coordinator now declares.
  [#180](https://github.com/sagents-ai/sagents/pull/180)
- Generated `AgentSubscriberSession` gains `add_tracked_viewer/3`,
  `remove_tracked_viewer/2`, `clear_tracked_viewers/1` and
  `sync_tracked_viewers/2`, replacing `maybe_track_viewer/2`. Non-LiveView hosts
  use the same functions on their own state map.
  [#180](https://github.com/sagents-ai/sagents/pull/180)
- Generated `AgentLiveHelpers.enter_conversation/3`, for opening a conversation
  the caller already holds without a database read.
  [#180](https://github.com/sagents-ai/sagents/pull/180)
- `docs/subscriptions_and_presence.md` covers where the release belongs and what
  a host viewing several conversations at once can and cannot do today.
  [#180](https://github.com/sagents-ai/sagents/pull/180)

### Changed

- **Generated `AgentLiveHelpers.load_conversation/3` reads the conversation
  before leaving the current one**, so a conversation that is not there leaves the
  socket where it was rather than taking the subscription off an agent still on
  screen. [#180](https://github.com/sagents-ai/sagents/pull/180)
- Generated `AgentLiveHelpers.reset_conversation/1` releases every viewer entry
  the socket holds, not just the subscription.
  [#180](https://github.com/sagents-ai/sagents/pull/180)
- Developed and tested against `langchain` v0.12.0. The requirement stays
  `>= 0.8.11`. [#180](https://github.com/sagents-ai/sagents/pull/180)

### Fixed

- **A no-viewers shutdown fired even when the viewer had come back or the agent
  had gone back to work.** The decision was made `check_delay` earlier and the
  timer is not revocable. The condition is re-read when the timer fires, which
  also makes the duplicate timers every leave broadcast schedules harmless. No
  host change needed. [#180](https://github.com/sagents-ai/sagents/pull/180)
- **A subscriber switching conversations left its viewer entry on the previous
  one**, pinning that idle agent for its full inactivity timeout instead of
  letting it stop promptly. Needs the migration above.
  [#180](https://github.com/sagents-ai/sagents/pull/180)

## v0.13.2

`Sagents.Todo.resolved?/1` and `open?/1` now take a bare status, so code holding
serialized todo data can ask about a `"status"` value without rebuilding a
struct for the comparison.

No breaking changes and no migration.

### Added

- `Sagents.Todo.status/0` type, naming the four statuses the schema already
  defines so the widened specs can refer to them.
  [#178](https://github.com/sagents-ai/sagents/pull/178)

### Changed

- `Sagents.Todo.resolved?/1` and `Sagents.Todo.open?/1` accept a status atom or
  string in addition to a `%Todo{}` struct. Consumers restoring todos from
  persisted maps can call `Todo.resolved?(map["status"])` rather than running the
  map back through `from_map/1` just to make the comparison, which also works on
  maps whose id is missing or in the legacy base64 form. A status outside the
  four known values reads as open, matching how `from_map/1` treats an
  unrecognized status.
  [#178](https://github.com/sagents-ai/sagents/pull/178)

## v0.13.1

A TODO list that ends with a cancelled item now clears like any other finished
list.

`Sagents.Todo` gains the vocabulary for that distinction: `:pending` and
`:in_progress` are *open*, `:completed` and `:cancelled` are *resolved*.

No breaking changes and no migration.

### Added

- `Sagents.Todo.resolved?/1` and `Sagents.Todo.open?/1`, naming the split
  between statuses that still need work and statuses that have been dealt with.
  [#176](https://github.com/sagents-ai/sagents/pull/176)

### Changed

- `write_todos` reports "TODO list cleared - all tasks resolved" when it
  collapses a finished list. The previous wording claimed every task was
  completed, which is untrue of a list that ended in cancellations.
  [#176](https://github.com/sagents-ai/sagents/pull/176)

### Fixed

- **A cancelled TODO kept the list from ever clearing.** The auto-clear
  recognized only `:completed`, so a single cancelled item pinned the list in
  `state.todos` for the rest of the conversation, re-serialized and re-broadcast
  on every turn. Cancelling is ordinary work: a step can stop applying once an
  earlier step reports its findings, and the middleware's own system prompt
  already tells the model to mark such steps cancelled.
  [#176](https://github.com/sagents-ai/sagents/pull/176)

## v0.13.0

A stream that dies mid-flight now keeps the text the model already produced, and
the two transcript rows the framework writes itself — cancellation and error —
are classified rather than fabricated as assistant prose.

**Breaking for hosts that implement `save_synthetic_message/3`.** Those two rows
now take that callback instead of `save_message/3`, which changes their shape and
the event they broadcast. See
[#173](https://github.com/sagents-ai/sagents/pull/173) for the reasoning.

### Upgrading from v0.12.1 - v0.13.0

**If your persistence module does not implement `save_synthetic_message/3`**,
you keep the prose rows. Only the cancellation wording changed, to
"Agent execution cancelled." — the previous text claimed the partial response was
discarded, which overstated it.

**If it does**, three things change and need attention:

- Cancellation arrives as `content_type: "notification"` carrying
  `content["stop_reason"] = "cancelled"`; a failed turn as `content_type:
  "error"` carrying `content["error_type"]`. Both use `message_type: "system"`.
  Add renderers for them, or read `content["text"]`, which still carries readable
  English.
- These rows broadcast `{:display_message_saved, _}` **only**, not
  `{:llm_message, _}`. If you render cancellations live from the latter, switch.
- If you already render `content["stop_reason"]`, the cancellation row reuses the
  same key and value as a model message the caller stopped, so one branch covers
  both.

No migration. `"notification"` and `"error"` are already in the generated
`@content_types` and validate on `%{"text" => _}`, so the extra keys pass.

The dead-stream fix needs no host action at all.

### Added

- `content["error_type"]` on error rows, carrying the `LangChainError` type
  behind the failure (`"overloaded"`, `"exceeded_max_runs"`). Absent when the
  failure named none. [#173](https://github.com/sagents-ai/sagents/pull/173)
- `Sagents.Persistence.StateSerializer` carries a narrow projection of
  `LangChain.Message.metadata`, so `DisplayHelpers.streaming_error/1` and
  `stop_details/1` answer for restored history. The error's `:original` is not
  projected. Additive and unversioned — nothing to migrate.
  [#173](https://github.com/sagents-ai/sagents/pull/173)

### Changed

- **Cancellation and error rows are persisted via `save_synthetic_message/3`
  when the host implements it**, classified rather than written as assistant
  prose a host can neither style nor translate. A host without the callback keeps
  the previous behaviour. [#173](https://github.com/sagents-ai/sagents/pull/173)
- Those rows use `message_type: "system"`. They previously claimed
  `"assistant"`, asserting the model said something it did not.
  [#173](https://github.com/sagents-ai/sagents/pull/173)

### Fixed

- **A stream that died discarded the text the model had already produced.** The
  partial reaches the transcript marked
  `content["stop_reason"] = "stream_error"`, and `AgentServer`'s rolling state
  matches the chain. No host change needed.
  [#173](https://github.com/sagents-ai/sagents/pull/173)
- **A dead stream no longer also writes "Sorry, I encountered an error".** That
  row is written only when there was no partial to show.
  [#173](https://github.com/sagents-ai/sagents/pull/173)
- **A restored message classified as `:cancelled` when the stream had actually
  died.** LangChain below v0.10.0 records a dead stream as `:cancelled` plus
  `metadata[:streaming_error]`, where metadata was the only discriminator and did
  not survive persistence, so restored history reported a caller-initiated stop.
  [#173](https://github.com/sagents-ai/sagents/pull/173)

## v0.12.1

A message the model did not finish now leaves a trace in the display transcript.

Hitting the output token cap, a provider content filter, and a stream that dies
mid-flight all end a turn early without raising. The chain proceeds, nothing is
broadcast as an error, and the conversation stays usable. Nothing marked the
message, so a response truncated inside a collapsed thinking block was
indistinguishable from a hung agent: no error, no status change, and text simply
stopped arriving.

The information was never missing, it was dropped.
`DisplayHelpers.extract_display_items/1` narrowed a `LangChain.Message` to
three-key maps, and neither `status` nor `metadata` crossed that boundary. It now
stamps `content["stop_reason"]` onto the **last** item a message produces, as one
of `"length"`, `"cancelled"`, `"content_filtered"` or `"stream_error"`. A
finished message carries no such key, so render on presence.

No breaking changes and no migration. Hosts get the persisted mark with no code
change, because the generated `save_message/3` copies `item.content` verbatim
into the JSONB column and the schema's `validate_content/2` is pattern matched,
so the extra keys pass. Rendering it is opt-in, and the data is captured either
way — a host that upgrades today and adds rendering next month loses nothing in
between.

### Upgrading from v0.12.0 - v0.12.1

Nothing is required. Two things are worth doing.

**Render the mark.** Read `content["stop_reason"]` and show a note when it is
present. Place it as a **sibling** of the message body rather than inside it: the
reported case is a thinking block, whose body sits in a collapsed container until
expanded, so a note nested there is invisible to exactly the reader wondering why
nothing is moving.

**Apply the `sequence` fix**, a one-line update to generated code you own.
`mix deps.update` cannot reach it. Without it, the rows of a multi-item message
are all inserted at the schema default `0` and ordered by microsecond
`inserted_at` ties. In your `save_message/3`:

```elixir
display_items
|> Enum.with_index()
|> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, acc} ->
  attrs = %{
    "message_type" => Atom.to_string(item.message_type),
    "content_type" => Atom.to_string(item.type),
    "content" => item.content,
    "sequence" => index
  }
```

Prefer the hand edit to regenerating: host copies of
`display_message_persistence.ex` are routinely hand-edited and drift from the
template, so regenerating risks overwriting local changes for the sake of one
line. There is no migration and no backfill, and existing rows stay at `0` and
keep sorting exactly as they do today.

To classify `:content_filtered` and `:stream_error`, and to receive
`content["stop_details"]`, you also need LangChain v0.10.0. The floor stays at
`>= 0.8.11` and older releases keep working — `stop_reason/1` handles both shapes
the supported range records a dead stream in, so hosts see no difference.

### Added

- `Sagents.Message.DisplayHelpers.stop_reason/1`, classifying why a message
  stopped as `nil | :length | :cancelled | :content_filtered | :stream_error`,
  normalized across the supported LangChain range.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- `DisplayHelpers.streaming_error/1`, returning the `LangChainError` that killed
  a stream. `Sagents.Agent` delegates to it, so the `metadata[:streaming_error]`
  convention is known in one place.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- `DisplayHelpers.stop_details/1`, returning the provider's own description of
  the cause. Anthropic sends this on a refusal as
  `%{"type" => "refusal", "category" => ..., "explanation" => ...}`. Being plain
  JSON rather than a struct, it is carried into `content["stop_details"]` and
  survives persistence. Absent when the provider named no cause.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- `content["stop_reason"]` and `content["stop_details"]` on the last item
  `extract_display_items/1` produces. The last-item rule is the framework's
  decision, documented so hosts render it identically.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- The generated `display_message.ex` moduledoc gains "Content Keys Written By The
  Framework" and "Metadata Keys" inventories, so a host reading the schema can
  learn which keys exist. [#172](https://github.com/sagents-ai/sagents/pull/172)

### Changed

- **`Agent.execute/3` now returns `{:error, error}` rather than
  `{:ok, state, tool_result}` when a run producing the three-element result
  (`until_tool` and friends) had its stream die.** Only the two-element clause
  checked for a dead stream, so those callers were handed a silently truncated
  turn as a success. This surfaces a failure that was already happening.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- `Sagents.DisplayMessagePersistence.save_message/3`'s docs now state that
  `content` must be stored verbatim, since the framework writes keys of its own
  that an implementation rebuilding the map key by key would drop.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- The `langchain` lock moved to 0.10.0 so CI exercises the new statuses against
  a real release. The dependency floor is unchanged.
  [#172](https://github.com/sagents-ai/sagents/pull/172)

### Fixed

- **A message the model did not finish left no trace in the display transcript.**
  The reported case was a response cut off inside a collapsed thinking block,
  which from the author's seat was indistinguishable from a hung agent.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- **The generated persistence module never assigned `sequence`.** Every row of a
  multi-item message was inserted with the schema default `0` while
  `load_display_messages/3` ordered by `[asc: :inserted_at, asc: :sequence]`, so
  the order of thinking against text within one message came down to microsecond
  timestamp ties. The library documented a contract its own template broke.
  [#172](https://github.com/sagents-ai/sagents/pull/172)
- **Dead-stream detection survives the LangChain upgrade.**
  `check_for_streaming_error/1` keyed on `status: :cancelled`, which LangChain
  v0.10.0 no longer uses for a dead stream. It now reads the metadata, so
  upgrading LangChain does not silently stop the detection.
  [#172](https://github.com/sagents-ai/sagents/pull/172)

## v0.12.0

A node stops being able to serve agent requests the moment `Sagents.Supervisor`
shuts down, and it keeps accepting connections for the rest of the platform's
grace period. That is every rolling deploy, every scale-down, every machine
migration. `Sagents.Registry` lives in ETS tables owned by a local process, so
when that process stops no lookup on the node can succeed and no retry helps.

Before this release that condition had no name. Neither registry backend reports
it: both raise `ArgumentError` from inside `:ets`, and where Sagents caught that
or never triggered it, the answer came back as `nil`, `[]`, `false`, or `0`. A
caller reads that as "nothing is running" and responds by starting an agent,
which on a draining node silently produces a second `AgentServer` for a
conversation that already has one elsewhere, both holding and persisting its
state.

v0.12.0 makes the condition a first-class answer: `Sagents.ready?/0` for your
readiness check, `{:error, :registry_unavailable}` from every API whose return
shape can carry it, and `Sagents.RegistryUnavailableError` raised by the APIs
whose shape cannot, rather than answering with a plausible-looking default.

**No compile-time breakage, and two behaviour changes that arrive with no action
on your part.** Functions you use today can now raise, though only on a node
whose Sagents tree is down, so your tests pass and local development never sees
it. And a registry crash now restarts that node's agents instead of leaving them
running but unfindable. Every changed return type is *additive*, a new
`{:error, :registry_unavailable}` member in a union, so a `case` that handles the
old answers still compiles and raises `CaseClauseError` at runtime on a draining
node.

### Upgrading from v0.11.x to v0.12.0

Read
[MIGRATION_PROMPT_v0.11.x_TO_v0.12.0.md](https://github.com/sagents-ai/sagents/blob/main/MIGRATION_PROMPT_v0.11.x_TO_v0.12.0.md).
It is written to be handed to a coding agent, and because the compiler gives no
signal here, it is search-driven: every step ships the greps that find the
affected call sites.

Upgrading and changing nothing is safe. Your app behaves as v0.11.1 did, except
that the failures during a drain are now named instead of anonymous. The guide is
what turns that naming into a fix. The four steps that matter most:

1. **Make the platform stop routing to the node before the tree comes down.** One
   mechanism with five parts, most of which do nothing on their own. Note that
   `Sagents.ready?/0` first answers false when the supervision tree stops, which
   is *after* the load balancer needed the signal, so readiness needs a second
   source: a drain flag you set when shutdown begins.
2. **Patch your generated `AgentLiveHelpers`.** Every app generated by
   `mix sagents.setup` ships a `load_conversation/3` that calls
   `AgentServer.get_status/1` inside a `rescue Ecto.NoResultsError`, which does
   not catch the new error. The symptom is a crashed LiveView mount for the whole
   drain window of every deploy.
3. **Audit call sites by how they reach the registry**, not by module. A
   `GenServer.cast` on a `:via` tuple is safe, because Elixir wraps `cast` in a
   `try` that swallows the error; a `GenServer.call` on the same tuple raises,
   and a `catch :exit` clause does not catch a raise.
4. **Answer `:registry_unavailable` as its own thing.** A catch-all that reads it
   as "not running" and starts an agent is the exact failure this release exists
   to prevent.

### Added

- `Sagents.ready?/0`, a boolean answering whether this node can host and route
  agent sessions. Intended for a **readiness** check, never a liveness check.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
- `Sagents.RegistryUnavailableError`, raised by the functions whose return shape
  cannot express the condition.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
- Non-raising siblings for every raising lookup, so request paths have something
  to call: `Sagents.ProcessRegistry.fetch/1` and
  `Sagents.AgentServer.fetch_pid/1`
  ([#168](https://github.com/sagents-ai/sagents/pull/168)), plus
  `Sagents.Session.fetch_running/2`,
  `Sagents.FileSystem.fetch_filesystem_running/1` and
  `Sagents.FileSystemServer.fetch_pid/1`
  ([#170](https://github.com/sagents-ai/sagents/pull/170)).
- `Sagents.RegistryWatcher`, which monitors the process owning the registry's ETS
  tables and fails in its place. Both backends restart that process internally,
  so a registry failure never surfaces as a failed child of `Sagents.Supervisor`.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
  [#169](https://github.com/sagents-ai/sagents/pull/169)
- `Sagents.LocalRegistry` and `Sagents.ProcessRegistry.watched_name/0`, covering
  the `:local` backend's restart race and the fact that the watched process is
  not always the one registered as `Sagents.Registry`.
  [#169](https://github.com/sagents-ai/sagents/pull/169)
- The generated `AgentLiveHelpers` gains `flash_session_error/3`, a single funnel
  that gives a draining node its own product copy and logs it at `:warning`
  rather than `:error`, plus a `draining_message/0` accessor so host tests can
  assert which message a path produced without hardcoding the string. The
  generated `Coordinator` gains `fetch_session_running/1`.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- [Deployment guide](https://github.com/sagents-ai/sagents/blob/main/docs/deployment.md),
  covering the drain sequence, a complete drain process, why only SIGTERM runs
  `terminate/2` at all, and the silent misconfigurations that make the whole
  mechanism a no-op: `force_ssl` redirecting the probe, `Plug.SSL` matching paths
  by equality rather than prefix, and Fly's `checks` / `http_checks` sub-keys
  decoding into no check whatsoever.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
  [#169](https://github.com/sagents-ai/sagents/pull/169)
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- Expanded architecture and clustering docs on registry ownership, membership,
  and what Horde does and does not guarantee during a handoff.
  [#169](https://github.com/sagents-ai/sagents/pull/169)

### Changed

- **A registry crash now restarts that node's agents.** `Sagents.Supervisor`
  supervises `:rest_for_one` with the registry first, so a registry failure
  restarts the agent and filesystem dynamic supervisors under it. Running agents
  on that node stop and are re-created from persisted state on the next request,
  which costs the in-flight LLM turns. That is deliberate: an `AgentServer`
  registers its `:via` name once, at start, and nothing re-registers it, so a
  registry that comes back empty would otherwise leave agents running but
  invisible to every lookup, and the next request would start a duplicate.
  Restarting is recoverable; a silent duplicate is not.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
  [#169](https://github.com/sagents-ai/sagents/pull/169)
- **Functions whose return shape cannot carry the condition now raise**
  `Sagents.RegistryUnavailableError` rather than answering with a default that
  reads as "nothing is running". The two most easily met by accident are
  `Sagents.Session.running?/2` and `Sagents.FileSystem.filesystem_running?/1`,
  because a name ending in `?` is the last thing a reader suspects of raising.
  `Sagents.AgentServer.get_status/1` is the next one: it wraps its call in
  `try/catch :exit`, so every call site reads as though it cannot fail, while the
  raise happens before reaching the call that `catch` guards. Full list in the
  migration guide. [#168](https://github.com/sagents-ai/sagents/pull/168)
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- **`{:error, :registry_unavailable}` is now a possible return** from
  `Sagents.Session` (`start/3`, `ensure_running/3`, `resume/4`, `dismiss/3`,
  `stop/2`), the `Sagents.AgentServer` lifecycle calls (`execute/1`, `cancel/1`,
  `resume/2`, `add_message/3`, `reset/1`, `dismiss_interrupt/1`, `subscribe/3`),
  the `Sagents.FileSystem` layer (`ensure_filesystem/3`, `stop_filesystem/2`,
  `get_filesystem_pid/1`), and `Sagents.AgentSupervisor` (`get_pid/1`, `stop/2`).
  Note that the not-found atom differs by layer while `:registry_unavailable` is
  spelled the same everywhere, so copying a `case` shape across layers gives a
  `CaseClauseError` on the drain path.
  [#168](https://github.com/sagents-ai/sagents/pull/168)
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- `ensure_filesystem/3` deliberately does not start a filesystem it could not
  first check for, because a draining node cannot see whether one already exists
  elsewhere. A caller that reads any error as "start failed, carry on degraded"
  is making a different decision than the one reported.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- Three functions swallow the condition rather than reporting it, because the
  caller has no possible response: `AgentServer.notify_middleware/3` logs and
  returns `:ok`, `AgentServer.unsubscribe/3` returns `:ok`, and
  `AgentServer.queue_message_from_tool/3` folds it into its existing
  `{:error, :no_server}`. `Sagents.Subscriber` records a subscription it cannot
  make as `:pending` and waits for the next presence diff, which is safe here
  specifically because nothing starts a producer off the back of a pending entry.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- **Horde redistribution is documented as not a guarantee.** Horde hands a
  departed node's processes to a survivor only once that survivor has converged
  on the departure. An agent placed immediately before its node departs is
  dropped in roughly one departure in four, cleanly, with the next
  `Session.ensure_running/3` starting it from persisted state. Anything that must
  happen needs a driver that survives the node.
  [#169](https://github.com/sagents-ai/sagents/pull/169)

### Fixed

- `Sagents.Middleware.Summarization` no longer picks a cutoff that orphans a tool
  result. Keeping a `:tool` message whose originating assistant tool call was
  summarized away is rejected outright by providers, OpenAI with "No tool call
  found for function call output", so a long conversation could start failing
  every turn after its first compaction. Cuts landing between consecutive results
  from parallel tool calls hit the same way. The middleware is now slightly more
  willing to summarize nothing rather than produce an invalid transcript, so if
  you tuned `messages_to_keep` against the old behaviour, check that compaction
  still triggers where you expect. The two safe-cutoff tests passed a `nil` model
  and asserted `{:ok, _result}`, which held for any cutoff including none at all;
  they now assert the post-compaction message shape.
  [#167](https://github.com/sagents-ai/sagents/pull/167)
- A `:local` registry restart that raced the outgoing registry's own shutdown
  took `Sagents.Supervisor` down permanently. `Registry.Partition` traps exits,
  so it holds its registered name for a few milliseconds after the registry
  itself is gone, and a restart landing in that window failed with
  `{:already_started, pid}`. A failed restart is not something a supervisor
  retries its way out of, so it gave up and exited `:shutdown`, taking both
  dynamic supervisors and every running agent with it.
  [#169](https://github.com/sagents-ai/sagents/pull/169)
- The generated `AgentLiveHelpers` crashed its LiveView mount for the entire
  drain window of every deploy. `load_conversation/3` now guards on
  `Sagents.ready?/0`, since everything in its body needs the registry and there
  is nothing worth half-rendering on a node that is going away.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- `AgentServer.subscribe/3`, `AgentServer.unsubscribe/3` and the `Subscriber`
  filesystem paths resolve a pid rather than handing `Sagents.Publisher` a `:via`
  tuple. `Publisher.subscribe/3` is a `GenServer.call`, so the via resolution
  raised out of `:ets` past its own `catch :exit` guard.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- The `Sagents.FileSystem` public API kept raising on a draining node because its
  registry key had two independent readers and only one was guarded.
  `FileSystemSupervisor.get_filesystem/1` now delegates to the single guarded
  reader. [#170](https://github.com/sagents-ai/sagents/pull/170)
- `AgentSupervisor.stop/2` matched only the two answers `get_pid/1` used to give,
  turning a drain into a `CaseClauseError` that looks unrelated to deploying.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- Cancelling a main agent no longer risks taking the `AgentServer` down mid
  teardown. Resolving a sub-agent's id for the parent's fallback broadcast reads
  the registry, and an error escaping there ran inside the `:cancel`
  `handle_call`. The best-effort observability event is dropped instead.
  [#170](https://github.com/sagents-ai/sagents/pull/170)
- `Subscriber.handle_presence_diff/3` no longer probes a dead registry once per
  joining agent per broadcast for the length of a drain. The presence topic is
  cluster-wide, so it fires for agents booting anywhere in the cluster.
  [#170](https://github.com/sagents-ai/sagents/pull/170)

## v0.11.1

A bug fix release. `Sagents.Middleware.Summarization` crashed at the one moment
it was supposed to work: when a conversation crossed the token threshold and the
middleware tried to summarize. It built its `SummarizeConversationChain` with
`threshold_count: 0`, but LangChain validates `threshold_count >= 2`, so
`new!/1` raised on every summarization attempt. If you have the Summarization
middleware in your stack, upgrade.

Also adds a guide for driving Sagents from a React front end, covering the
"subscription bridge" pattern: a long-lived GenServer that holds the
subscription and session state a LiveView would otherwise hold in `assigns`, and
republishes serialized events onto a transport the browser can consume.

No breaking changes and no migration required.

### Added

- [Using Sagents with a React Front End](https://github.com/sagents-ai/sagents/blob/main/docs/using_with_a_react_front_end.md)
  guide. Examples use Absinthe GraphQL subscriptions, but the bridge pattern is
  transport agnostic and the guide covers the alternatives.
  [#163](https://github.com/sagents-ai/sagents/pull/163)

### Fixed

- `Sagents.Middleware.Summarization` no longer raises when it actually
  summarizes. The `threshold_count` passed to the summarizer chain is now `2`,
  LangChain's minimum. The value is behaviorally irrelevant here since Sagents
  partitions the messages itself and only uses the chain to summarize
  pre-partitioned text, but it has to satisfy validation. Test coverage now
  exercises a full summarization run and the summarizer-failure fallback.
  [#164](https://github.com/sagents-ai/sagents/pull/164)

## v0.11.0

An open `ask_user` question no longer disappears when the agent goes to sleep.

The interrupt was always durable — it is persisted with the state, and a fresh
boot rebuilds it and comes up `:interrupted`. The loss was in the host UI, which
treated "the process went away" as a status change and cleared the prompt. This
release separates the two facts hosts were conflating: `agent_status` is what the
conversation is waiting on, `agent_alive?` is whether a process is backing it
right now. Answering an interrupt now goes through `Sagents.Session.resume/4`,
which wakes a sleeping agent and hands it the answer at boot.

The same is true of any other restorable interrupt, including a `:halt` panel,
whose Dismiss button goes through the matching `Sagents.Session.dismiss/3`. **If
your app renders a halt panel, read step 6 of the migration guide**, since the
button has to be routed through the new path to work on a dormant conversation.

**No compile-time breakage**, and upgrading without touching host code is safe:
everything behaves as v0.10.1 did, bug included. The fix is opt-in, because the
affected modules were generated into your app. See
[MIGRATION_PROMPT_v0.10.x_TO_v0.11.0.md](MIGRATION_PROMPT_v0.10.x_TO_v0.11.0.md)
— it is written to be handed to a coding agent.

Full write-up in [#159](https://github.com/sagents-ai/sagents/pull/159).

### Added

- `Sagents.Session.resume/4` — answer an interrupt, waking the agent if needed.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `Sagents.Session.dismiss/3` — acknowledge a terminal `:halt`, waking the agent
  if needed. The mirror of `resume/4` for the interrupt type that is dismissed
  rather than answered. A halt is restorable, so its panel now survives a nap,
  and `AgentServer.dismiss_interrupt/1` alone cannot clear one on a dormant
  conversation. An interrupt that needs a real response is passed through as an
  error rather than woken. The generated Coordinator gains
  `dismiss_agent_session/2` and the generated `AgentLiveHelpers` gains
  `handle_halt_dismissal/1`.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `:pending_resume`, a start option applied during boot before the initial status
  broadcast, so a woken agent announces `:running` rather than an `:interrupted`
  snapshot it is about to leave.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `Sagents.AgentUtils.shutdown_session_changes/2` and the `agent_alive?`
  subscriber-state key.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `Sagents.State.interrupt_restorable?/2` is now public — the authoritative
  predicate for whether an interrupt survives a cold boot.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `{:agent_shutdown, _}` payloads carry `:interrupt_restorable`.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- `Sagents.Session.start/3`'s `session_info` gained `:started`.
  [#159](https://github.com/sagents-ai/sagents/pull/159)

### Changed

- **`on_subscribed/3` no longer fires for a pid already subscribed to that
  channel.** It is a *newly registered* subscriber hook, and an already-registered
  pid has nothing to resync. If you relied on re-subscribing to force a refresh,
  use `Sagents.AgentServer.get_info/1`. This is the only non-opt-in behaviour
  change in the release. [#159](https://github.com/sagents-ai/sagents/pull/159)
- **A `:halt` panel now survives a shutdown**, for hosts that adopt
  `AgentUtils.shutdown_session_changes/2`. `Haltable.restorable_interrupt?/1`
  reports `%{type: :halt}` as restorable and the shutdown helper counts
  `:pending_halt` as a pending interrupt, so a halt is preserved on exactly the
  same terms as an open question. Route the panel's Dismiss action through
  `Session.dismiss/3`: `AgentServer.dismiss_interrupt/1` talks to a live process
  and returns `{:error, :agent_not_running}` against a dormant one. See step 6 of
  the migration guide. Previously the generated
  `handle_agent_shutdown/2` cleared the halt on the way out, so this path was
  unreachable. [#159](https://github.com/sagents-ai/sagents/pull/159)
- All three `{:agent_shutdown, _}` emit sites now send the same shape.
  `terminate/2` previously sent only `%{reason:, status:}`, omitting the agent id
  hosts need to correlate the event. Additive for subset map patterns.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- An empty `:multiple_interrupts` wrapper is no longer treated as restorable.
  [#159](https://github.com/sagents-ai/sagents/pull/159)

### Fixed

- A process seeded via `:initial_subscribers` that then called `subscribe/3`
  received the boot status broadcast twice. This is the exact shape
  `Sagents.Session.ensure_running/3` produces.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- The generated `handle_agent_shutdown/2` destroyed the agent subscription rather
  than letting presence-driven recovery restore it, and cleared `agent_id`,
  breaking `handle_conversation_title_generated/3`.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- The generated interrupt handlers crashed on a duplicate question submission and
  could resume with a fabricated HITL decision on a duplicate approval.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- The generated `resume_or_flash/5` built the log line and the user-facing flash
  from a single `error_prefix`, so an internal error term reached the end user
  verbatim (`Failed to submit response: "Cannot resume, server is not
  interrupted"`), in wording that says "agent". It now takes `:log_label` and
  `:user_message` separately, and only the label is paired with the reason.
  [#159](https://github.com/sagents-ai/sagents/pull/159)
- The generated `AgentLiveHelpers` exposes a single public `agent_request_opts/1`
  instead of a private, resume-only `resume_request_opts/1` stub. Every path that
  can start an agent should read it, including the host's own
  `ensure_agent_session_running/2` call sites. Two copies of this decision drift
  silently, and the symptom is an agent configured differently only on the paths
  that had to wake it. [#159](https://github.com/sagents-ai/sagents/pull/159)

## v0.10.2

Adds `:suppress_debug_events` on a sub-agent config. When set, that sub-agent
type publishes none of its events on the parent's `:debug` channel: not the
initial messages, not the inner LLM messages as they arrive, and not the full
inner chain that a failed or cancelled run would otherwise republish.

```elixir
{Sagents.Middleware.SubAgent, [
  model: model,
  subagents: [
    Sagents.SubAgent.Config.new!(%{
      name: "pii-extractor",
      description: "Extract structured fields from a sensitive document",
      tools: [extract_tool],
      suppress_debug_events: true
    })
  ]
]}
```

The parent still receives the run's outcome as the `task` tool result, so only
the observer fan-out is silenced. The setting is per sub-agent type and
all-or-nothing. It does not apply to the general-purpose sub-agent, which is
created dynamically and so has no config to carry the flag.

This covers the `:debug` channel only. If you are reaching for it to keep
sensitive content out of your observability stack, note that OpenTelemetry
content capture is configured separately and globally through
`LangChain.OpenTelemetry.setup/1`, and defaults to off.

Defaults to `false`. Additive only: nothing changed arity or return type, and no
migration is required.

### Added

- `:suppress_debug_events` on `Sagents.SubAgent.Config` and `Sagents.SubAgent`,
  silencing every event that sub-agent would publish on the parent's `:debug`
  channel.
  [#158](https://github.com/sagents-ai/sagents/pull/158)

## v0.10.1

Adds `:otel_attributes`, a flat map of your application's context (tenant, user,
feature) that lands on **every** OpenTelemetry span an agent produces: the
`invoke_agent` span, each `chat` span, and each `execute_tool` span, including
tools running in their own process.

```elixir
{:ok, agent} =
  Sagents.Agent.new(%{
    model: model,
    name: "support_agent",
    otel_attributes: %{
      "user.id" => current_user.id,
      "organization.id" => org.id,
      "myapp.plan" => org.plan
    },
    middleware: [...]
  })
```

No middleware, no callbacks, no OpenTelemetry knowledge. Additive only: nothing
changed arity or return type, and no migration is required. Requires `langchain`
0.9.5 or later for the attributes to reach spans.

Full details in the
[Observability guide](https://github.com/sagents-ai/sagents/blob/main/docs/observability.md).

### Added

- `:otel_attributes` on `Sagents.Agent`, plus `Sagents.Agent.put_otel_attributes/2`
  for values that are only known after the agent is built.
  [#155](https://github.com/sagents-ai/sagents/pull/155)
- An `AgentServer` now stamps its `conversation_id` onto the state it executes,
  so `gen_ai.conversation.id` is set with no configuration. Combined with the
  agent's `:name`, traces group by conversation and by agent out of the box.
  Tools can read both from `custom_context`.
  [#155](https://github.com/sagents-ai/sagents/pull/155)
- Sub-agents inherit the parent's `:otel_attributes` and conversation id, and add
  their own lineage: `gen_ai.agent.id` is the sub-agent's id and
  `sagents.parent_agent_id` is the parent's.
  [#155](https://github.com/sagents-ai/sagents/pull/155)
- `Sagents.State.conversation_id`, a virtual field the `AgentServer` supplies on
  each execution. Not persisted; the server remains the source of truth.
  [#155](https://github.com/sagents-ai/sagents/pull/155)

## v0.10.0

Headlined by a **pending-message queue**: a user can now type while the agent is
working without their message being lost, and a tool can hand the model
instructions as a real user turn rather than as tool-result data.

The rest is a correctness pass on sub-agents. Interrupts raised inside a
sub-agent now behave the way their type says they should: a `:halt` reaches the
parent as a halt, a tool-raised interrupt fails cleanly instead of crashing the
caller, and sub-agents no longer receive an `ask_user` tool no one can answer.
Plus two new hooks for host applications: a middleware callback for shaping
display messages, and a way for a mode to report *why* it paused.

**No breaking API changes.** No function changed arity or return type, and no
migration is required. There are four intentional behavior changes worth knowing
about before you upgrade, described below.

### Upgrading from v0.9.0 to v0.10.0

- **`AgentServer.add_message/2` no longer returns an error while a run is in
  flight.** It used to reply
  `{:error, "Cannot execute, server is in state: running"}` and then discard the
  message anyway; it now queues the message and returns `:ok`. The arity and the
  `:ok | {:error, term()}` type are unchanged, so the compiler will not flag
  this. Host code that matched that error tuple to render an "agent is busy"
  notice should drop the branch and instead subscribe to
  `{:agent, {:message_queued, %Message{}}}` if it wants to show queued state.
  [#152](https://github.com/sagents-ai/sagents/pull/152)
- **Sub-agents no longer inherit `Sagents.Middleware.AskUserQuestion`.** If a
  sub-agent genuinely needs it, name it in that sub-agent's own `:middleware`
  list on its `SubAgent.Config`. Explicit configuration still receives it.
  Inherited `ask_user` calls previously produced an empty approval prompt rather
  than a visible question, so there is little working behavior to preserve.
  [#151](https://github.com/sagents-ai/sagents/pull/151)
- **A sub-agent `:halt` now reaches the parent as `:halt`**, not as
  `%{type: :subagent_hitl}`. Parent code matching on `:subagent_hitl` to catch
  halts needs to match `:halt` instead.
  [#150](https://github.com/sagents-ai/sagents/pull/150)
- **A failed `until_tool` termination now returns the tool's own error content**
  as `{:error, content}` instead of a generic extraction failure.
  [#143](https://github.com/sagents-ai/sagents/pull/143)

### Added

- **Pending-message queue on `AgentServer`.** A single-slot queue on
  `ServerState` holds a message that arrives mid-run and delivers it as an
  ordinary `:user` message at the head of a follow-up run, so nothing downstream
  has to know where it came from. Two doors into it:
  [#152](https://github.com/sagents-ai/sagents/pull/152)
  - `add_message/3` (the human door) queues instead of erroring when the server
    is `:running`. Non-`:user` roles are still rejected. Two messages queued
    during one run merge their content parts into one turn.
  - `queue_message_from_tool/3` (the tool door) lets a tool hand the model a
    playbook or slash-command body as instruction rather than as tool-result
    data. It is a `cast` so a tool cannot deadlock against a concurrent
    `:cancel`, and returns `{:error, :no_server}` under a bare `Agent.execute/3`
    or inside a sub-agent so callers can take a fallback path.
  - A `:display` option on both doors splits the transcript half from the
    model-visible half. `:none` is model-visible and transcript-invisible; an
    explicit `%LangChain.Message{}` supplies both halves, which may differ in
    role. Resolution happens at queue time, so a user sees their own words
    immediately rather than a turn later.
  - Drain policy is explicit per terminal clause: `{:ok, _}` drains and starts a
    follow-up run, while `{:interrupt, _, _}`, `{:pause, _}` and `{:error, _}`
    hold. The drained branch deliberately does not broadcast
    `{:status_changed, :idle, nil}`, so a UI never flickers "done" between the
    two runs.
  - A circuit breaker caps the framework at 10 consecutive self-started runs.
    The counter resets on the human door and never on the tool door. This is
    distinct from `:max_runs`, which counts LLM calls within one execution and
    resets on every fresh chain. A tripped breaker still appends the message; it
    only declines to start another run.
  - `pending_message` is serialized alongside state and restored at boot, so a
    node dying mid-run does not lose the user's words. Payloads written before
    this release simply lack the key and read as "nothing queued".
  - New events: `{:agent, {:message_queued, %Message{}}}`, plus
    `{:messages_drained, count}`, `{:pending_message_held, :error}` and
    `{:auto_execution_limit_reached, limit}` on the debug channel.
  - Known scope limit: delivery is at the **run** boundary, not the turn
    boundary. A message typed twenty tool calls into a long job is late, not
    lost. Turn-boundary delivery is deliberately out of scope.
- New optional middleware callback `transform_display_message/2`, the outbound
  mirror of `MessagePreprocessor`. Each middleware gets a chance to annotate
  `metadata` (or rewrite content) on a message before it is persisted as a
  display message and broadcast to subscribers. The message in agent state is
  left untouched, so the LLM never sees the annotation. Passthrough default;
  composes across the stack. [#139](https://github.com/sagents-ai/sagents/pull/139)
- Pause cause on the `:paused` status event. A mode step may now return
  `{:pause, chain, reason}`; `Sagents.Mode.Steps.normalize_pause/1` folds the
  reason into `custom_context.pause_reason`, the agent reads it onto the new
  virtual `State.pause_reason` field, and `AgentServer` broadcasts it as the
  payload of `{:agent, {:status_changed, :paused, pause_reason}}`, which was
  previously always `nil`. `Agent.execute/3` still returns `{:pause, state}`, and
  a pause without a reason broadcasts `nil` as before.
  [#149](https://github.com/sagents-ai/sagents/pull/149)

### Changed

- `AgentServer.add_message/2` returns `:ok` instead of an error when a run is in
  flight, because the message is now queued rather than rejected. See the
  Upgrading section. [#152](https://github.com/sagents-ai/sagents/pull/152)
- `langchain` moves from 0.8.12 to 0.9.4 in `mix.lock`, along with transitive
  bumps to `ecto`, `finch`, `mint`, `hpax`, `plug`, `plug_crypto` and `req`. The
  `mix.exs` requirement is unchanged; `>= 0.8.11` already allowed this.
  [#152](https://github.com/sagents-ai/sagents/pull/152)
- `Sagents.Middleware.AskUserQuestion` is added to a new
  `@never_inherited_middleware` list alongside `Sagents.Middleware.SubAgent`, so
  neither is inherited by a sub-agent from its parent's stack. Explicitly
  configured `additional_middleware` is unaffected.
  [#151](https://github.com/sagents-ai/sagents/pull/151)
- CI workflow dependency bumps: `actions/checkout` 6.0.2 → 7.0.0
  ([#132](https://github.com/sagents-ai/sagents/pull/132)), `actions/cache` and
  its `save`/`restore` variants 5.0.5 → 6.1.0
  ([#136](https://github.com/sagents-ai/sagents/pull/136),
  [#137](https://github.com/sagents-ai/sagents/pull/137),
  [#138](https://github.com/sagents-ai/sagents/pull/138)), and `erlef/setup-beam`
  1.24.0 → 1.24.1 ([#140](https://github.com/sagents-ai/sagents/pull/140)).

### Fixed

- A user message added while the agent was `:running` is no longer silently
  destroyed. It was written into the rolling server state, then wiped moments
  later when `handle_execution_result/2` replaced that state wholesale with the
  canonical state from `Agent.execute/3`, while the caller was told the server
  was busy. The message is now queued and delivered on the next run.
  [#152](https://github.com/sagents-ai/sagents/pull/152)
- A `:halt` raised inside a sub-agent is propagated to the parent as a halt
  instead of being wrapped as `:subagent_hitl`. Previously the wrapper defeated
  every guarantee halt makes: the parent resumed and called the LLM again, the
  interrupt was not restorable across a cold start, and the author's message was
  never shown, so the user saw an empty approval dialog. The sub-agent process is
  now stopped, and the propagated halt preserves `:source_tool` and adds
  `:source_task`. Applies to both the initial run and a post-approval resume.
  [#150](https://github.com/sagents-ai/sagents/pull/150)
- `SubAgent.extract_result/1` now reads the matched terminating tool's result on
  an `until_tool` run. Every `until_tool` termination ends on a tool-result
  message, which the previous `ChainResult.to_string/1` path could not handle, so
  extraction failed on success and failure alike and the parent received a
  generic error. A tool result flagged `is_error` becomes `{:error, content}`;
  runs ending in assistant prose are unchanged. Fixes
  [#141](https://github.com/sagents-ai/sagents/issues/141).
  [#143](https://github.com/sagents-ai/sagents/pull/143)
- `SubAgent.resume/3` no longer crashes with a `KeyError` when the sub-agent's
  interrupt was raised from inside a tool body. Such an interrupt carries neither
  `:action_requests` nor `:hitl_tool_call_ids`, and is not resumable through this
  path; it now returns `{:error, {:unsupported_interrupt, :tool_raised}}`, which
  `Middleware.SubAgent.handle_resume/5` already turns into a clean error tool
  result for the parent. Fixes
  [#142](https://github.com/sagents-ai/sagents/issues/142).
  [#144](https://github.com/sagents-ai/sagents/pull/144)
- Creating a file with empty or whitespace-only content no longer discards it.
  Ecto's default `:empty_values` treated `""`, `"\n"`, `"   "`, and `"\t"` as
  absent and replaced them with `nil` while still reporting a successful write.
  `FileEntry.internal_changeset/2` now passes `empty_values: []` so content is
  stored verbatim. Only the first write to a path was affected; overwrites bypass
  the changeset and always worked.
  [#147](https://github.com/sagents-ai/sagents/pull/147)

## v0.9.0

Reworks the optional `:horde` distribution backend so cluster membership is
correct, dynamic, and scopable. Full write-up in
[#134](https://github.com/sagents-ai/sagents/pull/134).

### `members: :participation` — dynamic, role-scoped membership

    config :sagents, :distribution, :horde
    config :sagents, :horde, members: :participation

Membership becomes exactly the nodes that run `Sagents.Supervisor`, discovered
via an OTP `:pg` group and kept current on `:nodeup`/`:nodedown` by the new
`Sagents.Horde.MembershipManager`. Gate `Sagents.Supervisor` to your
agent-hosting role(s) and membership follows automatically — no node-name
predicate, and dead nodes are pruned for free. Prefer this over `:auto` whenever
the Erlang cluster also contains nodes that should not host agents.

### `:partition` — isolate participation into independent groups

    config :sagents, :horde,
      members: :participation,
      partition: System.get_env("FLY_REGION")

An optional per-node `:partition` (any stable, opaque grouping key) scopes
membership further so a node only clusters with same-partition nodes. The
motivating case is geographic — set it to a Fly.io `FLY_REGION` so an agent for
an Illinois user is never placed on, or routed through, a node in France — but it
works for any per-node grouping. Cross-partition request routing remains an
infra/app concern (e.g. Fly `fly-replay`). See
[`docs/clustering.md`](https://github.com/sagents-ai/sagents/blob/main/docs/clustering.md).

### Also in this release

See [#134](https://github.com/sagents-ai/sagents/pull/134) for details on each:

- **`members: :auto` is now real** — potential behaviour change. It previously
  froze to a one-time node snapshot; it now drives Horde's `NodeListener` for
  genuine dynamic membership with dead-node pruning. The undocumented static
  `:members` forms (list / `function/0` / `{m, f, a}`) are removed; the only
  values are `:auto` (default) and `:participation`.
- **Registration-timeout resilience** — `AgentsDynamicSupervisor.start_agent_sync/1`
  retries on Horde's hardcoded-5s `:via` registration timeout, via new
  `:registration_retries` / `:registration_retry_backoff` options.
- **FileSystem distribution-safety** — dropped `Process.alive?/1` checks on
  potentially-remote pids that could raise.

## v0.8.0

A large release that reworks the runtime foundations of the library: a new direct point-to-point event transport (replacing `Phoenix.PubSub`), session/factory lifecycle ownership moved into the library, interrupts that survive a process restart, a richer interrupt model (`:halt`, configurable `ask_user`), structured data extraction through the full middleware stack, cross-process caller-context propagation, and new tool-driven stop conditions.

This entry consolidates everything relevant to upgrading from the previous public release, **`v0.7.x`**. The `v0.8.0` line went through 13 release candidates; several breaking changes were introduced and then superseded *within* the RC cycle and therefore do not affect anyone moving directly from `v0.7.x` to `v0.8.0`. For the complete, blow-by-blow history of every intermediate change, see the archived [`v0.8.0-rc.13` changelog](https://github.com/sagents-ai/sagents/blob/v0.8.0-rc.13/CHANGELOG.md).

**Breaking changes** — see the Upgrading section below.

### Upgrading from v0.7.x to v0.8.0

The recommended path is to **re-run the generators on a clean, committed workspace and merge your customizations back in**, then apply a handful of host-code renames.

**1. Regenerate scaffolding.** Run `mix sagents.setup` (or the individual `mix sagents.gen.*` tasks) with the same options you used originally, accept the overwrites, and merge your customizations back with a diff tool. This absorbs the structural changes in one step: the new `Session` / `Factory` / `FactoryRouter` triad (replacing the old monolithic `coordinator.ex` + `factory.ex`), the new `agent_subscriber_session.ex` template, integer todo ids in `valid_todo_entry?/1`, the denormalized `tool_call_id` column in the persistence schema/context, and restorable-interrupt support. [#97](https://github.com/sagents-ai/sagents/pull/97) [#79](https://github.com/sagents-ai/sagents/pull/79) [#116](https://github.com/sagents-ai/sagents/pull/116) [#127](https://github.com/sagents-ai/sagents/pull/127) [#96](https://github.com/sagents-ai/sagents/pull/96)

**2. Transport: `Sagents.PubSub` is removed.** Replace any direct `Sagents.PubSub.subscribe/1` / `broadcast/2` calls with `use Sagents.Subscriber` plus the generated `subscribe/2` helper, or pass `:initial_subscribers` when starting servers to enroll the caller inside `init/1` and avoid the start/subscribe race. Existing `handle_info/2` clauses keep matching — event payload shapes (`{:agent, _}`, `{:file_system, _}`, `{:status_changed, _, _}`, `{:llm_deltas, _}`, etc.) are unchanged. [#79](https://github.com/sagents-ai/sagents/pull/79)

**3. SubAgent: `subagent_type` → `task_name`.** The `task` and `get_task_instructions` tools now take `task_name`. Rename the key in any interrupt-data pattern match (`%{type: :subagent_hitl, task_name: type, sub_agent_id: id}`) and in any `context.resume_info` maps you build for sub-agent resume. Persisted v1 state is migrated to v2 automatically by `StateSerializer`. The available-tasks listing moved into an `## Available Tasks` system-prompt section (suppressible via `:include_task_list`); update any custom prompts referencing the old wording. [#78](https://github.com/sagents-ai/sagents/pull/78)

**4. Session API rename.** `Coordinator.ensure_session_running/1` is now `ensure_agent_session_running/1` — update LiveViews, controllers, and tests. Factory helpers that were `get_model/0` / `get_middleware/0` become `build_model/1` / `build_middleware/1`, branching on a `%FactoryConfig{}` struct. Per-request data (timezone, tool_context, project records) now flows through `request_opts → FactoryRouter.resolve/3 → %FactoryConfig{} → Factory.create_agent/2` rather than being threaded as positional args. [#97](https://github.com/sagents-ai/sagents/pull/97)

**5. Debug subscriptions.** `AgentServer.subscribe_debug/1` / `unsubscribe_debug/1` are removed in favor of `AgentServer.subscribe(agent_id, :debug)` / `unsubscribe(agent_id, :debug)`. The single-arg `subscribe(agent_id)` form is unchanged. [#94](https://github.com/sagents-ai/sagents/pull/94)

**6. FileSystem: `replace_file_lines` removed.** If your config, prompts, or evals reference it, either drop it (`replace_file_text` covers the same use cases for most agents) or re-add it as a project-local tool — the previous implementation lives in the [#110](https://github.com/sagents-ai/sagents/pull/110) diff. Configs passing `tools:` / `tool_descriptions:` to `Sagents.Middleware.FileSystem` must remove the `"replace_file_lines"` entry. [#110](https://github.com/sagents-ai/sagents/pull/110)

**7. Todo ids are integers.** Host code calling `Sagents.Todo.new/1`, `State.get_todo/2`, or `State.delete_todo/2` with string ids must switch to integers (`Todo.new/1` now validates `greater_than: 0`). Code that builds todos from incoming maps should migrate to `Sagents.Todo.list_from_maps/1`, which assigns positional defaults for missing/non-numeric ids and coerces stringified integers. Persisted snapshots with legacy base64 string ids rehydrate to positional ids automatically on load. [#116](https://github.com/sagents-ai/sagents/pull/116)

**8. Opt middleware into interrupt restoration (optional).** Custom middleware that produce restorable, data-only `interrupt_data` should implement `Sagents.Middleware.restorable_interrupt?/1` returning `true` for matching shapes. The default of `false` preserves the old safe demote-on-load behaviour with no code changes. Built-in `AskUserQuestion` and `HumanInTheLoop` already opt in; `SubAgent` deliberately does not. [#96](https://github.com/sagents-ai/sagents/pull/96)

### Added

- **Direct-delivery transport** — `Sagents.Publisher` / `Sagents.Subscriber` replace `Phoenix.PubSub` with monitored point-to-point delivery, an `:initial_subscribers` start option, and a Presence-based recovery loop for crash-restart and Horde migration. [#79](https://github.com/sagents-ai/sagents/pull/79)
- **Session/Factory lifecycle in the library** — `Sagents.Session` owns the session-start lifecycle (router consult, factory invocation, state seeding, supervisor wiring, subscribers) and is idempotent on resume. `Sagents.Factory` / `Sagents.FactoryRouter` behaviours, `Sagents.Routers.Single` for one-factory apps, and a typed `%FactoryConfig{}` for per-request data. [#97](https://github.com/sagents-ai/sagents/pull/97)
- **Restorable interrupts** — an agent that shut down (inactivity timeout, deploy, crash) with a pending `ask_user` question or HITL approval now boots back into `:interrupted` status with the original `interrupt_data` intact, rather than silently demoting to an error. New optional `Sagents.Middleware.restorable_interrupt?/1` callback, `set_interrupted/3` persistence callback, and cheap pre-deserialization `interrupted?/1` read. [#96](https://github.com/sagents-ai/sagents/pull/96)
- **`:halt` terminal interrupt** via the new `Sagents.Middleware.Haltable` — tools can hard-stop a workflow (e.g. a gating validation tool) without giving the LLM a chance to continue. Includes `AgentServer.dismiss_interrupt/1` for UIs to acknowledge a halt and a `[:sagents, :agent, :halt]` telemetry event. [#115](https://github.com/sagents-ai/sagents/pull/115)
- **`Sagents.Extract`** — structured data extraction that flows through the agent's full middleware stack. The submit tool is owned by the agent and selected via the `:until_tool` / `:until_tool_success` stop condition; `run/3` returns the tool's `processed_content` when present. [#108](https://github.com/sagents-ai/sagents/pull/108) [#129](https://github.com/sagents-ai/sagents/pull/129) [#128](https://github.com/sagents-ai/sagents/pull/128)
- **`Sagents.AgentResult`** — read helpers for pulling tool results, arguments, processed content, or final text out of `Agent.execute/3` return values. [#107](https://github.com/sagents-ai/sagents/pull/107)
- **`:until_tool` and `:until_tool_success` stop conditions** on `Sagents.Agent.execute/3` and `Sagents.SubAgent` — complete a run when a target tool is called (or, for `:until_tool_success`, returns a non-error result), enabling the validate-and-retry pattern. [#128](https://github.com/sagents-ai/sagents/pull/128)
- **`Sagents.Middleware.ProcessContext`** — propagates caller-process state (OpenTelemetry trace context, Sentry context, request-scoped Logger metadata, tenant scope) across the three process boundaries an agent invocation crosses, via `:keys` and `:propagators` configuration shapes. [#82](https://github.com/sagents-ai/sagents/pull/82)
- **`Sagents.StreamingSession`** — host-agnostic streaming helpers (`handle_tool_call_identified/2`, `handle_tool_execution_update/3`) returning *changes maps* the host merges itself, with multi-tool-safe delta semantics. [#104](https://github.com/sagents-ai/sagents/pull/104)
- **TodoList `:inline` mode** — each successful `write_todos` additionally persists a `todo_snapshot` synthetic display message into the transcript. [#101](https://github.com/sagents-ai/sagents/pull/101) [#102](https://github.com/sagents-ai/sagents/pull/102)
- **`AskUserQuestion` config pinning** — optional `allow_other` / `allow_cancel` init options force those values for every question instead of leaving them to the LLM. [#124](https://github.com/sagents-ai/sagents/pull/124)
- **SubAgent `:initial_messages`** for seeding per-call messages, and **`:include_task_list`** to opt out of the auto-generated task menu. [#100](https://github.com/sagents-ai/sagents/pull/100) [#78](https://github.com/sagents-ai/sagents/pull/78)
- **`Sagents.AgentServer.save_synthetic_message_from/2`** — lets middleware persist user-facing transcript entries through the same display-message pipeline LLM messages use. `AskUserQuestion` records the user's answer this way. [#88](https://github.com/sagents-ai/sagents/pull/88) [#89](https://github.com/sagents-ai/sagents/pull/89)
- **`Sagents.State.runtime`** virtual field for process-local values that must never be persisted, with `merge_runtime/2`. [#84](https://github.com/sagents-ai/sagents/pull/84)
- **`agent_id` on tool execution context** (`context.agent_id`) so tools can publish events without reaching into `state`. [#86](https://github.com/sagents-ai/sagents/pull/86)
- Tooling hardening: Credo, Dialyzer, `sobelow`, and `mix_audit` wired into `mix precommit` and CI. [#93](https://github.com/sagents-ai/sagents/pull/93) [#90](https://github.com/sagents-ai/sagents/pull/90) [#106](https://github.com/sagents-ai/sagents/pull/106)

### Changed

- **BREAKING:** Transport, SubAgent tool arguments, session/factory API, debug subscriptions, the `FileSystem` tool set, and `Sagents.Todo` ids all changed — see the Upgrading section above. [#79](https://github.com/sagents-ai/sagents/pull/79) [#78](https://github.com/sagents-ai/sagents/pull/78) [#97](https://github.com/sagents-ai/sagents/pull/97) [#94](https://github.com/sagents-ai/sagents/pull/94) [#110](https://github.com/sagents-ai/sagents/pull/110) [#116](https://github.com/sagents-ai/sagents/pull/116)
- The generated persistence templates denormalize the tool-call linking id into a dedicated indexed `tool_call_id` column, switching the hot tool-execution queries from a JSONB `fragment(...)` to indexed equality. New generations are clean; existing host apps absorb this by regenerating as described above. [#127](https://github.com/sagents-ai/sagents/pull/127)
- `Sagents.Middleware` documents the full interrupt-data catalog (`:ask_user_question`, `:halt`, `:subagent_hitl`, HITL action-request map, `:multiple_interrupts`) and the "halt wins" policy. [#115](https://github.com/sagents-ai/sagents/pull/115)
- Upgraded to Elixir 1.20 and bumped the `langchain` dependency floor to `>= 0.8.11`. [#122](https://github.com/sagents-ai/sagents/pull/122) [#106](https://github.com/sagents-ai/sagents/pull/106)

For the per-RC `Added` / `Changed` / `Fixed` detail behind this summary — including bug fixes resolved within the RC cycle — see the archived [`v0.8.0-rc.13` changelog](https://github.com/sagents-ai/sagents/blob/v0.8.0-rc.13/CHANGELOG.md).

---

Changelog entries for `v0.1.0` through `v0.7.0` have been removed to give the `v0.8.0` line a clean slate. The full detailed history remains available in git — see the [`v0.8.0-rc.13` changelog](https://github.com/sagents-ai/sagents/blob/v0.8.0-rc.13/CHANGELOG.md), which retains every entry back to the initial release.
