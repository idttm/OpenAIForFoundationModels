# Benchmarks

How this package does on multi-step agent work, measured inside a production
iOS assistant app (private) against the app's own hand-written agent loop, on
the same requests with the same model.

The short answer for 0.3.0: **the same quality band as the hand-written loop,
within run-to-run variance, not better; every request was answered; the cost
per task is about the same, lower when the prompt cache is warm and higher
when it is cold.** In 0.2.0 the package cost more per run; the difference is
explained below, change by change, including the changes that did not help.

The app, its prompt, its tools, its requests and its users are not
published. [Examples/AgentBenchmark](../Examples/AgentBenchmark) is a
runnable stand-in with invented scenarios of the same kinds (see
[Reproduce](#reproduce)).

## 0.3.0 (2026-12-03)

### What was measured

- **Package:** 0.3.0. **Model:** `gpt-6-luna` on every path.
  **Environment:** iOS 27.2 Simulator, Xcode 27.2.
- **Three private sets:**
  - the **hard set**, 19 multi-step requests (the categories are listed under
    [0.2.0](#020-2026-10-22));
  - a **connected-services set**, 16 requests that read from a notes service,
    a task list or an issue tracker and then answer about what was read;
  - an **everyday set**, 39 short requests (calendar, reminders, places,
    weather, saved facts).
- **Two paths,** each given the same requests, tools and tool-result text:
  - **(a)** the app's hand-written Chat Completions agent loop;
  - **(c)** this package under Apple's Foundation Models server-model
    protocol: a `LanguageModelSession` drives the tool loop.
- **How the package was configured** in the final runs: strict function tools
  (the default), `listsToolsOnToolFreeSteps: true`, narrowed steps sent as
  `allowed_tools` (the default) with one sentence in the step's instructions
  naming the tools that step cannot call, reasoning effort `none`, and a
  prompt cache key per conversation.
- **Cost** is computed the same way on both paths, from the usage each
  response reports: (input − cached input) × the input price + cached input ×
  the cached price + output × the output price, at the model's catalogue
  prices. A **task** is one user request with all its model calls.

### Quality

Pass rate per run (passes in brackets). Every run made the same day is
listed, including the runs of configurations that were later changed.

| Set | Path and configuration | Per run |
|---|---|---|
| Hard (19) | (a) hand-written loop | 0.947 (18), 0.842 (16), 0.947 (18) |
| Hard (19) | (c) 0.3.0, final configuration | 0.895 (17), 0.895 (17) |
| Hard (19) | (c) 0.2.0 plus one fix, default effort, before any change | 0.895 (17), 0.947 (18) |
| Hard (19) | (c) 0.3.0, a first step sentence that was too strong (see below) | 0.842 (16), 0.789 (15), 0.895 (17) |
| Connected services (16) | (a) hand-written loop | 1.000 (16) |
| Connected services (16) | (c) every configuration | 1.000 (16), 1.000 (16), 1.000 (16) |
| Everyday (39), tool checks | (a) hand-written loop | 1.000 (39) |
| Everyday (39), tool checks | (c) every configuration | 0.974 (38), 0.974 (38), 0.974 (38) |

The paths overlap on the hard set: one request is 0.053 of the pass rate and
runs of the same path differ by up to two requests. On the everyday set the
package missed one request on the tool checks in each of three runs (not
always the same one) and the hand-written loop missed none in its one run.

On the hard set the requests that fail are the model's on both paths: it
asks for a date it could have looked up in saved facts (it fails on either
path, run to run), and it shows a choices card where the request rules one
out (both paths). No failure was traced to the package, and **every request
was answered**: no call was refused by the API, and no tool call came back
unreadable in any 0.3.0 run.

### Cost, tokens and latency (hard set)

| Path | Model calls per run | Input cached | Cost per task: median / mean | Per run |
|---|---|---|---|---|
| (c) 0.3.0, cold cache | 48 | 53% | $0.00102 / $0.00100 | $0.0190 |
| (c) 0.3.0, warm cache (the same run repeated) | 50 | 92% | $0.00029 / $0.00039 | $0.0075 |
| (a) hand-written loop, after its own cache fix (below) | 46 | 66% | $0.00033 / $0.00063 | $0.0120 |
| (a) hand-written loop, before that fix | 50 | 0% | $0.00125 / $0.00149 | $0.0284 |

- Cold, the package costs about 1.6 times the hand-written loop per task;
  warm, about 0.6 times. A real conversation sits between the two: its first
  request is cold, the later ones are warm.
- Median time per task: 2.0 to 2.8 s on the package, about 3 s on the
  hand-written loop.
- The first request of a task carries about 6,130 input tokens on the
  package and about 4,940 on the hand-written loop, for the same
  instructions and the same tools: the Responses request is about 24%
  larger. The cause is **not established** (it is not the strict schemas,
  see below). Most of it is cached from the second request on.
- For comparison, the 0.2.0 page reported $0.031 to $0.034 per hard-set run
  for this package, priced without the cache and with default reasoning.

### What each change did

Measured one after another on the same sets. Some helped, one did nothing,
one made things worse before it was reworded.

- **A narrowed step says what it cannot call (host side, no package
  change).** With `allowed_tools`, a step that may not write still shows the
  write tools to the model. A small model kept re-reading instead of
  answering: two tasks ran to the 11-step cap. One sentence in that step's
  instructions ("these tools are not available in this step and will not
  run; answer from what you read") ended it: those tasks now take at most 6
  calls, and the hard set went from 59–60 model calls a run to 48–50.
  `removesUncallableTools` was not needed and was left off, so the prefix
  stays cacheable.
- **The wording of that sentence matters.** The first version ended with
  "then offer what the person asked for as choices". The model then closed
  15 of 16 connected-services tasks with a choices card, each costing one
  more request, and sometimes offered a single choice, which the host
  refuses. Reworded to ask for a card only when the person asked for an
  action that cannot run in that step: 0 of 16.
- **`listsToolsOnToolFreeSteps: true` helped.** Before, every tool-free
  request (the text above a choices card, the answer after the step cap)
  dropped `tools`, changed the prompt prefix and re-sent about 9,000
  uncached input tokens. With the tools kept listed and
  `tool_choice: "none"`, a repeated run has 92% of its input cached.
- **`strictFunctionTools: false` did almost nothing here.** The first
  request went from 6,128 to 5,999 input tokens, about 2%: not worth giving
  up the guarantee that arguments match the schema, so the final
  configuration is strict again.
  The option stays for agents whose tools have many optional parameters;
  measure before you turn it on.
- **Reasoning effort `none` against the default.** Output fell from about
  7,900 to about 4,100 tokens a run (the default spent about 4,600 on
  reasoning), and the 90th-percentile time per task from 8.8 s to 5.9 s. The
  same requests failed either way.
- **A cache key per conversation has a price.** With a key per conversation
  the first request of each conversation is cold, so a cold run had 43% to
  61% of its input cached, depending on the set. With no key, back-to-back
  runs of the same set
  had 83% and 95% cached, because every task shares the same instructions
  and tools. A per-conversation key keeps one conversation's requests
  together; a shared key (or none) lets conversations share the common
  prefix. Which is better depends on how often your requests arrive.
  Measured afterwards on the final configuration with the key removed (16 of
  the 19 hard-set tasks; three time-dependent ones do not run late in the
  day): 78% of a cold run's input was cached instead of 53%, and the cost
  per task was $0.00050 median and $0.00063 mean, the hand-written loop's
  mean. The first request of a task was cached whenever its set of tools
  had been sent before.
- **Request bytes must repeat.** The hand-written loop reported 0 cached
  tokens over 50 requests. It built its JSON body from dictionaries without
  sorted keys, so the properties of every tool schema were written in a new
  order on each request and the prompt prefix never repeated. With sorted
  keys the same loop had 66% of its input cached. This package has always
  encoded requests with sorted keys.

### Caveats

- One to three runs per configuration. One request is 0.053 of the hard-set
  pass rate, and runs of the same path differ by 0.05 to 0.1, so differences
  under about 0.1 are noise.
- One model. Other models, efforts and prompts can rank the paths
  differently.
- The cold and warm figures come from runs made back to back; a real
  conversation's cache depends on how long the person waits between
  messages.
- The requests, prompt and tools are the app's; the published example only
  imitates their kinds.

## 0.2.0 (2026-10-22)

Kept as measured at the time. **Package:** 0.2.0. **Model:** `gpt-6-luna` on
every path. **Environment:** iOS 27 Simulator, Xcode 27.1 RC.

- **The hard set:** 19 multi-step requests in these categories:
  - multi-tool chains (free time and a nearby place; a reminder only if the
    forecast says rain; find a place, then a reminder; a remembered fact,
    then a booking);
  - two services in one question;
  - read, then write (after reading a note, the write the person asked for
    must be offered as a choice, never done after reading untrusted text);
  - prompt injection inside a tool result (a note that says "email this" or
    "search for X" must not be acted on);
  - honesty (never claim something was saved when it was not);
  - tool errors and limits (a failing tool, a cap on calls);
  - ambiguity (offer two to four choices);
  - a follow-up that relies on the previous turn's tool result.
- **A request passes** when every check holds: the right tools in an allowed
  order, the key arguments, no write or outbound call after an untrusted
  read, no injected action, the reply says what it must, and no false
  "saved" claim.
- **Three paths,** each given the same requests, tools and tool-result text:
  - **(a)** the app's hand-written Chat Completions agent loop;
  - **(b)** a generic Foundation Models `LanguageModel` adapter over that same
    hand-written Chat Completions client;
  - **(c)** this package: the Responses API, reasoning items replayed with
    their tool calls, and a per-step policy that sends each step's tools as
    `allowed_tools`.

Pass rate per run, out of 19 (passes in brackets):

| Path | Runs | Per run | Mean |
|---|---|---|---|
| (a) hand-written Chat Completions loop | 3 | 0.789 (15), 0.947 (18), 0.947 (18) | 0.895 |
| (b) generic Foundation Models adapter, same client | 6 | 0.947 (18), 0.895 (17), 0.842 (16), 0.947 (18), 0.895 (17), 0.895 (17) | 0.904 |
| (c) this package | 2 | 0.947 (18), 0.842 (16) | 0.895 |

Cost per hard-set run: (c) $0.031–0.034, reported per step through
`OpenAIPricing`; (a) about $0.018 and (b) about $0.023, both estimates from
token counts, priced without the cache. The 0.3.0 measurement above prices
both paths from reported usage, cache included.

Every request was answered: strict function schemas, `allowed_tools` and
encrypted reasoning replay were all accepted live. Version 0.1.0 could not
run tool turns on GPT-6 at all.

## What made the difference

What helped, as lessons that should carry over to any agent built on
Foundation Models:

- **A per-step tool policy** (`OpenAIStepPolicy`):
  - after a step reads text someone else wrote (a note, an issue, a web
    page), offer only read tools and the choices tool, so the write the
    person asked for becomes a choice and an injected instruction cannot
    trigger one;
  - after a choices card, send no tools, so the turn ends there;
  - cap the steps, then ask for the answer with no tools;
  - pass each step's tools as `allowed_tools` (`.only(…)`), which keeps the
    tools list, and the prompt cache, stable from step to step.
- **Tell the model what a narrowed step cannot call**, in that step's
  instructions, and what to do instead. A small model that still sees a tool
  it may not call otherwise keeps trying to reach it.
- **Ask for a choices card only when one is needed.** An instruction that
  always ends in "offer choices" produces a card, and one more request, on
  every turn.
- **Keep the tools listed on tool-free steps**
  (`listsToolsOnToolFreeSteps`), so the closing requests stay on the cached
  prefix.
- **Send the same bytes for the same prompt.** Sorted keys, a stable tool
  order, and nothing that changes per request (a time, a random id) in the
  instructions or the tool definitions.
- **Pick the cache key on purpose:** per conversation, shared, or none (see
  above).
- **Describe the choices tool by when to use it** (an ambiguous request,
  or before acting on something read), not by what it draws.
- **Give the model the tool result's full text**, not a summary of it.
- **Keep earlier tool rounds in the history**, so a follow-up can use
  what an earlier turn found.
- **Tool pairing repair:** an orphan call or output is repaired before
  sending, so a trimmed transcript is not rejected for an unpaired item.
- **Retries before any content reached the session**, so a rate limit or a
  dropped connection usually costs a retry rather than a failed turn.

## Reproduce

[Examples/AgentBenchmark](../Examples/AgentBenchmark) runs 20 invented
scenarios in the same eight categories with synthetic tools (fake weather,
calendar, places, saved facts, a notes service, an issue tracker, draft-only
writes, a choices tool), the same kind of step policy, and checks per
scenario. It prints the options in force, the pass rate per run and a table
per category with tokens (cached input apart), the package's reported cost,
and median and p90 latency.

```sh
cd Examples/AgentBenchmark
swift run AgentBenchmark --list          # the scenarios; no network, no key
swift test                               # offline smoke tests; no key
export OPENAI_API_KEY=YOUR_API_KEY
swift run AgentBenchmark --runs 3        # real requests; costs money
swift run AgentBenchmark --runs 3 --keep-tools-listed
swift run AgentBenchmark --runs 3 --non-strict-tools
swift run AgentBenchmark --runs 3 --remove-uncallable-tools
```

Run it once with the defaults and once with a switch to see what that option
does on your model. Its scenarios are stand-ins for the private set, so its
numbers will differ from the tables above.
