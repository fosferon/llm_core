# Changelog

All notable changes to this project will be documented in this file.

## 0.9.8 — 2026-12-07

### Fixed

- `LlmCore.LLM.Anthropic` ignored a per-call `:api_key`: `send/2` and `stream/2` always built the
  `x-api-key` header from the global `ANTHROPIC_API_KEY` lookup. A host sending a request to its own
  Anthropic-compatible endpoint with that endpoint's key got an authentication error when no global key
  was set, and, worse, had the global Anthropic key sent to that endpoint when one was. The per-call key
  now wins, as it already did in `LlmCore.LLM.OpenAI`; without one, the global lookup is used as before.
  No public API changes.

## 0.9.7 — 2026-11-15

### Fixed

- A configured `[memory] backend` (and the Hindsight settings derived from it) could silently revert to
  `:hindsight_rest` and the built-in defaults. `LlmCore.Memory.Config`,
  `LlmCore.Memory.Hindsight.Config` and `LlmCore.Executor.Control` keep their state in named ETS tables
  that were created by whichever process touched them first; when that process was short-lived (a
  `Task`, a mix task, a process that started the application by hand), the table and its contents were
  destroyed when it exited. The same could drop a running CLI port's registration, so a HALT missed it.
  The tables are now owned by a process started, with an heir, at the front of `LlmCore.Supervisor`,
  before the boot-time config reload. If the owner restarts, the heir keeps the tables and their rows
  and hands them back, so nothing has to be re-applied; if the owner and the heir die together, the
  tables are recreated and the memory configuration is re-applied from the last loaded config (live CLI
  port registrations are lost). While the supervisor runs, a caller that finds a table missing waits
  about two seconds for the owner instead of creating the table itself, and then raises
  `LlmCore.TableOwner.UnavailableError`. A table created before the application started is adopted with
  its rows when the owner starts (a write that lands while the owner is replacing it can be lost); a
  table of the same name that cannot be taken over (not public) makes the application fail to start with
  a clear error. Without the application running the tables are still created on demand, as before. No
  public API changes.
- `LlmCore.LLM.OpenAI` ignored `:response_format` and never filled `Response.structured`, so structured
  callers got nothing from OpenAI-compatible endpoints. `{:json_schema, schema}` (optionally with
  `name:` and `strict:`) is now sent as `response_format: %{type: "json_schema", json_schema: %{name,
  schema, strict}}` (`strict` defaults to `true`; the name to the schema's `title`, else
  `"structured_output"`), and `:json` as `%{type: "json_object"}`. A schema that is not a map (a module,
  say) cannot be sent; it is requested as `:json`, with a warning logged once. If the endpoint answers
  400 rejecting the format (the error's message or `param` names the response format, a JSON
  schema/object or structured output), the call is retried once with `json_object` and the schema in a
  system message, then once with the instruction in the prompt only; it never retries further, and any
  other error is returned at once. The reply is decoded into `Response.structured` (`nil` if it is not
  JSON), and `metadata.response_format_mode` records the mode that answered. Calls without
  `:response_format` are unchanged.
- `LlmCore.Structured.JsonMode.decode/1` (and so `LlmCore.Structured.process/2`) now accepts JSON
  wrapped in a Markdown code fence (` ```json ... ``` `). Content that is still invalid returns the same
  `{:invalid_json, _}` error as before, for the content as received.

## 0.9.6 — 2026-11-12

### Security

- `mix llm_core.config.show` no longer prints secret values, in any section or in `--json` output.
  Values under secret-named keys (`api_key(s)`, `apikey(s)`, `key(s)`, `token`, `secret(s)`, `password`,
  `passwd`, `credential(s)`, `auth`, `authorization`, `bearer`, as the whole key or its ending after `_`
  or `-`; `tokens` only as the whole key) are shown as `"[redacted]"`, whether written inline or
  interpolated from `${VAR}`; a secret-named key holding a table keeps its shape with every value inside
  redacted. Under any key, a `Bearer` token (16 or more token characters) and the password in a URL are
  scrubbed. Keys ending in `_env` are shown while their value is a variable name, and redacted
  otherwise. A table whose own name ends in one of these words is shown with its values redacted.
- `mix llm_core.config.set` no longer echoes a value set under a secret-named path. It prints
  `New value: "[redacted]"`, and other values are echoed as before, with any nested secrets redacted.
- `LlmCore.Memory.Hindsight.WriteBuffer` no longer keeps buffered API keys in its process state: they are
  held in a table private to the buffer process, and a buffered item carries only a reference. So the
  state that a crash report prints (including as a callback argument in its stacktrace) and that
  `:sys.get_status/1` and `:sys.get_state/1` return holds no key. `format_status/1` also replaces the last
  message (a buffering request carries a key) with `:redacted`, clears the `:sys` event log, and shows
  items restored or injected in an older shape without their key; it cannot fail. An unexpected call or
  cast is refused or dropped (logged by its shape only) instead of crashing the buffer. Residual: a raise
  inside code that receives a key as an argument (the buffering cast, whose message carries it, or the
  flush of the batch being sent) could still show that key in the crash report's stacktrace; neither
  path has a known trigger.
- `LlmCore.Config.Redact` is the shared helper (`secret_key?/1`, `config/1`, `path_value/2`).

### Fixed

- `mix llm_core.config.set` raised `BadMapError` on every run when it read its `--reload` option.
- `mix llm_core.config.show --section providers` raised `KeyError` for a CLI provider, which has no
  module. Such a provider is now listed by its kind.

## 0.9.5 — 2026-11-12

### Added

- `LlmCore.Credentials` and `config :llm_core, :key_resolver, {module, function, extra_args}`: a host
  application can supply its own credential resolver, so that provider keys need not live in the OS
  environment. The resolver is called with the name of the environment variable that would have held the
  key (`apply(module, function, [name | extra_args])`) and returns the value or `nil`, at use time and with
  nothing cached. The default, `{System, :get_env, []}`, is the previous behaviour, so nothing changes
  for applications that do not configure it. The resolver is also called while llm_core starts, before
  the host's own processes exist, so it must not depend on them.
  Every credential read goes through it: the native provider router, the configuration loader's
  `api_key_present` check, `LlmCore.LLM.OpenAI` and `LlmCore.LLM.Anthropic` (including `available?/0,1`),
  and the Hindsight memory client (its configuration, write buffer and asynchronous retain).
  `${VAR}` interpolation in configuration files still reads the OS environment, so a configured resolver
  never copies a credential into the loaded configuration.
- `LlmCore.LLM.Native.send/2` honours `resolve_tool:`, a one-argument tool executor that replaces the
  default (`LlmToolkit.CodeTools.resolve/2` run in `cwd`). A host can run the agent loop's tools its own
  way, for example in a sandbox or with a reduced environment.

## 0.9.4 — 2026-11-08

### Changed

- Requirements on our own pre-1.0 libraries accept one minor line:
  `llm_toolkit ~> 0.1.0` and `comm_bus ~> 0.2.0` (were `~> 0.1` and `~> 0.2`).
  Below 1.0 a minor release may break, so a new minor of either is taken by a
  deliberate bump here rather than resolved silently.
- `llm_toolkit` locked at 0.1.1.
- Third-party dependencies updated to their latest versions within the existing
  requirements, notably `req` 0.5.17 → 0.7.5 (with `finch` 0.24, `mint` 1.11),
  `ecto` 3.14.3, `ex_doc` 0.40.4.
- `req` is now required as `~> 0.7`, the line this release is tested against.
- Req 0.6.1 made response decompression opt-in. Every non-streaming request
  (provider sends, model and health probes, the Hindsight REST client) now sets
  `compressed: true`, so a gzip-encoded JSON reply is decompressed and decoded
  as it was under 0.9.3. Streaming requests do not ask for compression.
- The appliance and native probes pass their pool timeout as
  `finch: [pool_timeout: ...]`; the top-level form is deprecated in Req 0.7.

### Removed

- The unused dev-only `earmark` dependency, which is retired upstream. ExDoc
  uses `earmark_parser`, a separate package.

## 0.9.3 — 2026-11-06

### Added

- `LlmCore.Agent.Loop.run/3` accepts `:tool_timeout`. It is the caller's
  per-dispatch budget for recipe-backed tool calls. The default is `:infinity`
  (no deadline): when you pass no value, neither the agent loop nor ALF
  imposes one. A finite value is enforced around every sub-call and a timeout
  reports the configured budget, e.g. `Tool call timed out after 100ms`.
- CLI reads can be interrupted through `execution_id:`. The active port is
  registered while a call runs and cleared when it completes, so a HALT can
  look it up and stop the process. The identifier is any term, not only a
  string.

### Fixed

- Parallel tool dispatch is back. Tools whose resolver returns a dispatch
  recipe run through the async `LlmCore.Agent.Pipeline.ToolDispatch` pipeline
  again, so independent sub-calls overlap instead of running one at a time.
  The old workaround that stopped the shared pipeline, slept 10 ms and
  restarted it in sync mode is gone; it could kill another caller's in-flight
  call.
- Fan-out results are returned in the recipe's declared order even though
  workers finish out of order.
- Timeout results are stable and always carry the configured budget, including
  for a queued fan-out event whose remaining budget has already run out. They
  no longer report a one-millisecond-short value or `after 0ms`.
- If the dispatch pipeline cannot be started at all, the tool call now falls
  back to direct execution through the resolver and logs a warning, as 0.9.2
  did. A genuine timeout is never re-run through the fallback; it returns the
  typed timeout result.
- `LlmCore.Memory.Hindsight.WriteBuffer` now traps exits, so a graceful
  supervisor shutdown calls `terminate/2` and persists buffered retains to
  `hindsight_buffer.jsonl`. It also logs and ignores unexpected exit and
  mailbox messages instead of crashing.
- CLI streams register their control entry only when enumeration starts, so an
  un-enumerated stream leaves nothing behind and set/clear stay symmetric.
- `LlmCore.Agent.Registry` no longer falls back to a deleted provider module.

### Changed

- `model_resolution` keeps `:gc_default` as the implicit value in 0.9.x, and
  bundled providers that rely on the implicit value keep it. `:caller_default`
  is the preferred spelling and is accepted as input; it behaves identically,
  and configuring it explicitly reads back as `:caller_default`. The implicit
  value flips to `:caller_default` in 0.10.
- Bundled provider model defaults are real 0.9.2 model ids again, not
  placeholders, so a bundled provider never sends a fake id to a vendor. The
  bundled `droid` entry no longer ships a model: pass one per call or let the
  CLI decide. A provider configured with `model_resolution: :gc_default` and no
  `default_model` resolves to no model, and no `--model` argument is built.
- Site-specific bundled providers (for example the `appliance` entry) are
  deprecated. They are unchanged in 0.9.3, but will be removed from the bundled
  config in 0.10; define them in your own config layer.
- `prompt_transport = "stdin"` is deprecated. It is accepted for one more
  release, mapped to `"last"`, and logs a one-time warning. The provider is not
  dropped. Use `"last"` or `"flagged"`; `"stdin"` is removed in 0.10.
- Documentation now matches the code: the exact telemetry event list (no
  events were renamed in this release), required-key-only validation for
  map/list schemas, project-layer-only hot reload, the actual HALT wiring, the
  deprecated `"stdin"` transport, the no-deadline default for `:tool_timeout`,
  the preferred `:caller_default` spelling, and the current module layout in
  both architecture guides. A dangling sentence in the telemetry section was
  removed.
- When a finite `:tool_timeout` expires for one call in a fan-out, the whole
  tool step reports the timeout; partial results are not returned.

### Deprecated

- `:caller_default` is the preferred spelling for CLIs that use
  `default_model` when the caller passes no model. It is accepted now; the
  implicit value is still `:gc_default` and flips to `:caller_default` in 0.10.
- `prompt_transport = "stdin"` is accepted through 0.9.x, mapped to `"last"`,
  and removed in 0.10.
- Site-specific bundled providers are unchanged in 0.9.3 and will be removed
  from the bundled config in 0.10; define them in your own config layer.
- `DEVMAN_HOME` and `DEVMAN_CONFIG` are still read as fallbacks for backward
  compatibility, but each emits one `Logger` warning per VM. Use
  `LLM_CORE_HOME` and `LLM_CORE_PROJECT_CONFIG`; the old names will be removed
  in 0.10.

## 0.9.2 — 2026-10-31

### Fixed

- The bundled `codex_cli` provider passed `--full-auto` to `codex exec`, which
  Codex CLI 0.164 rejects (`unexpected argument '--full-auto'`, exit 2), so
  every unattended Codex dispatch failed before the prompt was sent. Unattended
  runs now select the sandbox explicitly (`-s workspace-write`) and pass
  `--skip-git-repo-check`, since a caller's working directory is often not
  a git checkout. The preflight no longer expects `--full-auto` in `--help`.
- `LlmCore.LLM.Appliance.classify_error/2` raised `FunctionClauseError` in
  `Access.get/3` when an OpenAI-compatible server answered with a string-valued
  error (`{"error": "…"}`), which is exactly how LM Studio reports a prompt that
  exceeds the loaded context length (HTTP 400). The formatter is now total over
  the `"error"` value: an object with `"message"` or a bare string becomes the
  message, anything else falls back to the status text. `build_response/2`
  likewise tolerates a non-object choice, message, `tool_calls` carrier or
  `usage` field instead of raising.
- `LlmCore.LLM.Appliance.decode_stream_chunk/1` treated any chunk carrying a
  `"finish_reason"` key as the end of the stream, including the
  `"finish_reason": null` that OpenAI-compatible servers put on every
  intermediate chunk; a role-only first delta therefore ended the stream before
  any content arrived. Only a non-null finish reason terminates the stream now.

## 0.9.1 — 2026-10-30

### Fixed

- A native cascade candidate that raises or exits no longer aborts the whole
  dispatch. `LlmCore.LLM.Native.walk_cascade/3` isolates the crash as a typed
  `{:crashed, %{provider:, exception:, kind:}}` reason, logs a warning naming
  the provider, and advances to the next candidate. If every candidate fails,
  the crash is preserved in the `{:cascade_exhausted, ...}` attempts list; a
  single-candidate crash surfaces through `build_send_result/2` as a structured
  `LlmCore.LLM.Error` (`type: :provider_error`) carrying the crash details
  instead of a generic inspect string.
- Appliance health and native model-availability probes now request
  `Connection: close` with a bounded `pool_timeout` and `retry: false`, so a
  probe that times out cannot leave a stale pooled HTTP/1 socket for the next
  request (which could crash with a `CaseClauseError` matching a stale
  `{:status, ref, 200}` tuple).

## 0.9.0 — 2026-10-15

### Added

- `LlmCore.Agent.Loop.run/3` accepts `:terminal_required` (with `:terminal_tool`):
  a response with no tool calls and prose is a **narrated stop**, never a
  completion. The model's prose is appended as an assistant message, a
  `:terminal_nudge` user message follows (default names the terminal tool), and
  the same iteration is retried without consuming the iteration budget.
  Narrated stops are budgeted per run by `:max_nonterminal_stops` (default 3),
  so narrate → nudge → tool call → narrate cannot reset it. Exhausting that
  budget, or the iteration budget before the terminal tool is called, returns
  the typed error `{:terminal_missing, %{iteration:, attempts:, last_content:,
  finish_reasons:, terminal_tool:, provider:, model:}}` (the iteration case
  adds `reason: :max_iterations`) so the caller decides how to degrade. A
  completion reached after retries carries
  `response.metadata.terminal_recovery_attempts`.
- `:terminal_content_key` — the terminal argument whose string value becomes
  `response.content`; the model's own prose, when present, survives under
  `response.metadata.terminal_prose`. A blank or missing argument leaves the
  content untouched.
- `LlmCore.Agent.Context` carries `terminal_required` and the
  `{:nonterminal_stop, response}` decision.
- `{:empty_stop, details}` gains `last_content` (the last narrated prose seen in
  the run, or `nil`), so a blank stop after a narrated stop does not lose it.

### Fixed

- A tool call that failed validation (unknown tool, invalid arguments) produced
  an error result whose assistant message did not list the call — an orphaned
  `role: :tool` message that providers reject on the next turn. The assistant
  message now lists exactly the calls that have a result.

### Changed

- Sibling tool calls in the same response as the terminal call are now
  validated and dispatched before the loop returns, and their transcript
  (assistant message plus tool results) is appended to the final messages.
  Previously they were silently dropped because `ParseToolCalls` decided
  `:done` at parse time; the decision now belongs to `LoopDecision`. A lone
  terminal call returns the same response and final messages as before and
  emits no `loop_iteration` event; its `on_iteration` context now carries the
  call under `terminal_tool_call` with `tool_calls: []` (previously
  `[terminal_call]`). Duplicate copies of the terminal call (a provider
  repeating it under distinct ids) are dropped and traced, never dispatched.
  `BudgetGuard` no longer counts a terminal response against the iteration
  ceiling.

### Notes

- Nudge messages pushed during recovery are ordinary `role: :user` entries in
  the returned `final_messages`; callers that persist or display the transcript
  should expect them.
- Under `terminal_required` the per-run LLM-call ceiling is
  `max_iterations + max_nonterminal_stops` plus blank-stop retries
  (`max_blank_stops` per iteration, pre-existing).
- `last_content` is the model's prose verbatim and unbounded by design — it is
  the payload a caller degrades to. Truncate before logging it.
- Under `terminal_required`, `attempts` and `finish_reasons` in
  `{:terminal_missing, details}` are both per run (narrated stops only);
  `{:empty_stop, details}` keeps its per-iteration blank-stop scope and now
  always carries `last_content` (`nil` when nothing was narrated) — a new key
  on that map even for callers that use no terminal options.
- Under `terminal_required`, iteration exhaustion is reported as
  `{:terminal_missing, %{reason: :max_iterations, …}}`, never as
  `:budget_exceeded` / `:max_iterations_reached`; branch on `reason`.
- `:terminal_required` must be a boolean; any other value raises
  `ArgumentError`. A blank `:terminal_nudge` falls back to the default.
- A `:terminal_content_key` whose value is present but not a string is logged
  at warning level and leaves the content unchanged.

## 0.8.1 — 2026-10-07

### Fixed

- A native cascade made of OpenAI-compatible providers (several `[providers.*]` entries
  that share `LlmCore.LLM.OpenAI` and differ only by `base_url` and key — e.g. DeepSeek,
  Z.ai and OpenRouter) collapsed to a single candidate, so failover to the later members
  never happened. Candidates are now de-duplicated by backend identity (module plus
  provider options) instead of by module alone: distinct backends stay distinct cascade
  members, in order, while two aliases for the very same backend still collapse to one.
  Cascades whose members use different modules were unaffected.

## 0.8.0 — 2026-10-07

### Changed

- **Breaking:** the native provider cascade is configuration, not code. The hardcoded
  default (`appliance -> zai -> anthropic`, default models including a retired
  Anthropic id, and a `"gpt" -> openai` model-routing pattern) is removed from code
  and from the bundled config.
- The `[native]` TOML section was dead config: nothing ever loaded it, so the
  hardcoded default always won unless a consumer set Elixir app env. It is now read
  from the merged config layers and reloads with them. **Any `[native]` block already
  present in a layer, previously ignored, now takes effect: review it before
  upgrading.** `config :llm_core, :native, ...` still takes precedence and replaces
  the whole section (keys are not merged).
- With no `[native]` cascade configured, the Native loop uses the single provider
  named by `[routing] default`. If that is unset or cannot run the native loop (CLI
  providers cannot), the call fails instead of choosing a provider. The error is an
  `LlmCore.LLM.Error` (`provider: :native`) whose `details` is
  `%{reason:, fallback:, skipped:}`: `reason` is `:no_routing_default`,
  `:fallback_unusable` (the default exists but is unusable) or `:cascade_unusable`
  (a configured cascade has no usable member); `skipped` lists
  `%{provider:, reason:}` with reason `:no_provider`, `:disabled`, `:not_native` or
  `:no_credentials`.
- Cascade members that are disabled, are CLI providers, or whose credential is
  missing (per the loader's `api_key_present`) are skipped, not attempted. A
  model-routing target that is unusable falls through to the cascade. An explicitly
  named provider (`llm_provider:`) is unchanged.
- When every cascade candidate fails, the error lists every attempt
  (`{:cascade_exhausted, %{last:, attempts:}}`, also in `Error.details`) instead of
  surfacing only the last provider's error. A single candidate still surfaces its raw
  error.
- The "local appliance wins if the requested model is loaded there" shortcut applies
  only when an Appliance provider is in the cascade or is the fallback; otherwise the
  appliance is no longer probed.
- `LlmCore.LLM.Native.capabilities/0` no longer advertises a hardcoded `models` list.

### Added

- `LlmCore.LLM.Native.Config` (reads `[native]`), `LlmCore.LLM.Native.Router.skipped/2`
  and `LlmCore.LLM.Native.Router.appliance_alias/2`.

### Migration

- Bump the dependency to `{:llm_core, "~> 0.8"}`.
- If you relied on the shipped cascade, configure it in your project or home layer:

      [native]
      cascade = ["<your local provider>", "<your cloud provider>"]

      [native.default_models]
      <provider> = "<model id>"

- Otherwise set `[routing] default` to a provider that can run the native loop.

## 0.7.0 — 2026-10-06

### Changed

- **Breaking:** the bundled base config (`priv/config/llm_core.toml`) no
  longer ships `[routing] default`, and no provider alias is hardcoded in
  library code. Resolution with no default in any layer returns
  `{:error, {:no_routing_default, %{task_type:, table_source:}}}` instead of
  silently routing to an arbitrary provider. `table_source` is `:provided`,
  `:store` or `:config_layers`.
- `RoutingTable.default` is `nil` when no config supplies one; code that
  pattern-matches `table.default.alias` must handle `nil`.
- `Loader.reload_routing/1` and the Router boot path build the fallback table
  from the merged config layers (`Loader.routing_from_layers/1`). A
  `routing.yml` that omits `default` keeps the layered default; its explicit
  task rules still win. The Router logs a warning when no default is found.
- `mix llm_core.config.validate` and `config.show` report a missing default
  instead of crashing or printing `nil`.

### Added

- `[:llm_core, :routing, :error]` telemetry event, emitted unconditionally
  (not subject to span sampling) on any routing failure, with metadata
  `%{reason, detail, task_type, caller_ref}`. `reason` is the error tag as an
  atom (`:unknown` for untagged errors). Pass an opaque `:caller_ref` (e.g. a
  job or execution id) via `Router.resolve/2`, `RoutingPipeline.route/2` or the
  send/stream opts to correlate.

### Migration

- Add `[routing]` / `default = "<your-alias>"` to `.llm_core/llm_core.toml` or
  `~/.llm_core/config/llm_core.toml`.
- A `routing.yml` in the project config dir still overrides TOML routing.
- `Router.resolve/1` is now `resolve/2` (arity-compatible); callers must handle
  `{:error, {:no_routing_default, _}}`.

## 0.6.3 — 2026-09-23

### Fixed

- `LlmCore.Agent.Loop` no longer accepts an empty stop response (no tool
  calls, blank content) as successful completion. Some
  OpenAI-compatible backends (observed on Ollama `gpt-oss:120b`)
  occasionally return HTTP success with
  `finish_reason: "stop"`, empty content, and no tool calls while a
  tool-driven task is still incomplete. Previously `ParseToolCalls`
  treated any no-tool response as final, so the loop returned a blank
  success and downstream consumers could only report empty content.
- Blank-stop responses are now retried under a separately bounded policy:
  `:max_blank_stops` (default 3) consecutive blanks per iteration, with an
  optional `:blank_stop_nudge` user message injected before each retry.
  Retries do not consume the iteration budget. Repeated blanks terminate
  with the typed error `{:empty_stop, %{iteration:, attempts:,
  finish_reasons:, provider:, model:}}`.
- A response that completes only after blank-stop retries is marked with
  `response.metadata.blank_stop_retries`.
- `LlmCore.LLM.Native` now preserves bounded terminal diagnostics:
  provider metadata (finish reason, request id) survives the success
  path, and the typed `{:empty_stop, details}` error carries its
  iteration/finish-reason context through as `Error.details` instead of
  collapsing to a generic inspect string.

## 0.6.1 — 2026-07-24

### Fixed
- `LlmCore.LLM.Appliance` no longer raises when the appliance returns a
  non-map response body. LM Studio sends a bare JSON string (e.g.
  `"Model unloaded."`) on idle model-unload; `classify_error/2` and
  `build_response/2` now handle binary, list, and `nil` bodies without
  crashing, and the bare-string body is preserved as the error message for
  diagnostics. Previously the error formatter raised `FunctionClauseError`
  on the body, which made the error unmatchable by downstream
  `{:error, _}` fallback chains.

## 0.6.0 — 2026-07-24

### Added
- `LlmCore.Memory.Backend` and the backend-neutral `LlmCore.Memory` facade.
- Configurable `hindsight_rest`, `foresight_http`, and optional
  `foresight_inprocess` memory backends. The two HTTP backends share the
  existing cache, circuit breaker, retry, and write-buffer implementation.

### Changed
- `LlmCore.Memory.Hindsight` is deprecated in favor of `LlmCore.Memory` and
  remains as a compatibility facade for one release.
- The default memory backend remains Hindsight REST, so existing consumers
  require no configuration or code changes.

## 0.5.0 — 2026-07-19

### Added
- `LlmCore.Agent.Loop.run/3` accepts a `:terminal_tool` option: a tool name
  that, when the model calls it, ends the loop **without dispatching** the
  call. This lets the model nominate a structured result as its final turn
  (for example, selecting reflect citations). The raw arguments are attached
  to `response.metadata.terminal_args`, and the full call object to
  `response.metadata.terminal_tool_call`. Corresponding fields
  (`terminal_tool`, `terminal_tool_call`, `terminal_args`) are carried on
  `LlmCore.Agent.Context` for downstream inspection.

## 0.4.4 — 2026-07-18

### Fixed
- Agentic tool-calling conversations now serialize correctly for both the
  OpenAI and Anthropic wire formats.
  `LlmCore.LLM.Messages.normalize_chat/1` preserves `tool_calls` on assistant
  messages and guarantees `function.arguments` is a JSON string as Chat
  Completions requires — including when a caller passes already-wire-shaped
  calls whose `arguments` is a decoded map. `valid_message?/1` validates the
  tool-call structure (a pure tool-call turn is accepted even when content is
  nil/absent) and filters malformed calls instead of crashing.
- `LlmCore.LLM.Anthropic.build_payload/1` now converts assistant `tool_calls`
  into Anthropic native `tool_use` content blocks, paired with the following
  `tool_result`, so multi-turn tool-calling conversations round-trip through
  the Anthropic API. Previously they were sent in OpenAI shape and rejected —
  surfacing via OpenRouter as the misleading "This model does not support
  assistant message prefill" 400, which failed every tool-invoking turn.

## 0.4.3 — 2026-07-17

### Fixed
- `LlmCore.LLM.Messages.normalize_chat/1` no longer drops `tool_calls` from
  assistant messages. The generic role/content clause matched an assistant
  message carrying `tool_calls` and kept only role+content, silently discarding
  the calls. On a tool-call continuation this sent the following `tool` result
  to the wire orphaned (a tool_result with no preceding tool_use), so providers
  rejected the whole conversation — via OpenRouter → Anthropic surfacing as the
  misleading "This model does not support assistant message prefill" 400, which
  failed every tool-invoking turn. Assistant `tool_calls` are now preserved and
  serialized to OpenAI wire shape (`[{id, type: "function", function: {name,
  arguments}}]`, arguments JSON-encoded). `valid_message?/1` also accepts an
  assistant message carrying `tool_calls` when its content is nil/absent, so a
  pure tool-call turn survives filtering.

## 0.4.0 — 2026-05-21

### Added
- JSONL event output extraction for CLI providers (`output_event_format`,
  `output_event_select`, `output_event_text_path`). When a CLI emits
  structured JSON events to stdout, LlmCore can now parse them line by
  line, select matching events, and concatenate text chunks into a
  response — with automatic fallback to raw stdout.
- Documented JSONL event extraction in the CLI Providers guide.

## 0.3.2 — 2026-05-14

### Fixed
- Proper fix for shared-module provider availability (e.g. `zai` backed by
  `LlmCore.LLM.OpenAI` with a custom `api_key_env`). Adds an optional
  `available?/1` callback to `LlmCore.LLM.Provider` that receives the
  TOML-resolved auth map, so the correct env var is checked instead of the
  module's hardcoded default. Providers that perform health checks (Ollama,
  Appliance) are unaffected — they keep using `available?/0`.

## 0.3.1 — 2026-05-11

### Fixed
- `LlmCore.Pipelines.RoutingPipeline` no longer returns false `:capability_mismatch`
  errors when multiple provider definitions share a backing module (e.g. `openai`
  and `zai` both backed by `LlmCore.LLM.OpenAI`, or multiple Ollama-backed
  personas). Capability lookup is now keyed by the resolved provider **alias**
  rather than the (non-unique) module.

### Changed
- **Breaking:** `LlmCore.Provider.Registry.lookup_by_module/1` has been replaced
  by `LlmCore.Provider.Registry.lookup_by_alias/1`. The previous function was
  fundamentally ambiguous whenever two definitions shared a module; the alias is
  the unique configuration key and is what callers actually want. The routing
  pipeline (the only in-tree consumer) has been updated accordingly.

## 0.3.0 — 2026-05-09

### Added
- Comprehensive documentation overhaul: README, architecture guide, configuration guide,
  new CLI Providers guide, new Agent Loop guide.
- `ex_doc` and `earmark` as dev dependencies for Hex documentation generation.
- Module grouping in ExDoc for organized API reference.
- Enhanced `@moduledoc` for `LlmCore`, `LlmCore.Router`, `LlmCore.Structured`,
  `LlmCore.Provider.Registry`, `LlmCore.CLIProvider.Registry`, `LlmCore.Config.Store`,
  `LlmCore.Config.Loader`, and `LlmCore.Agent`.

### Changed
- Updated Hex package description to better reflect the library's scope.
- README rewritten as a proper Hex landing page with real usage examples from
  production consumers.

## 0.2.0 — 2026-05-01

### Added
- `LlmCore.Memory.Hindsight` now accepts an optional `:api_key` keyword in `retain/3`, `retain_sync/3`, `recall/2`, `reflect/2`, `create_bank/2`, `delete_bank/2`, `list_banks/1`, and `bank_stats/2`. When provided, the key is sent as `Authorization: Bearer <key>` instead of the globally-configured env-var key. Callers that do not pass `:api_key` continue to use the global key with zero behavior change.

### Changed
- `LlmCore.Memory.Hindsight.WriteBuffer` now partitions buffered items by `api_key` on flush. Each distinct key (including `nil`, which falls back to the global key) results in a separate HTTP POST with the correct `Authorization` header. This enables tenant-aware batch retention where items from different subscribers are sent with their respective credentials.
- **Behavior change:** Removed the localhost auth-skip special case in `WriteBuffer`. Requests to `127.0.0.1:*` URLs now include the `Authorization` header whenever a key is available (global or per-call). This fixes a latent bug where local Hindsight servers requiring authentication (e.g. with a tenant extension) were sent unauthenticated requests.
