# Benchmarks

How this package does on multi-step agent work, measured inside a production
iOS assistant app (private) against the app's own hand-written agent loop, on
the same requests with the same model. The short answer: **the same quality
band as the hand-written loop, within run-to-run variance, not better; every
request was answered; it cost more per run.**

The app, its prompt, its tools, its requests and its users are not
published. [Examples/AgentBenchmark](../Examples/AgentBenchmark) is a
runnable stand-in with invented scenarios of the same kinds (see
[Reproduce](#reproduce)).

## What was measured

- **Date:** 2026-10-22. **Package:** 0.2.0. **Model:** `gpt-6-luna` on every
  path. **Environment:** iOS 27 Simulator, Xcode 27.1 RC.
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

  (b) and (c) run under Apple's Foundation Models server-model protocol: a
  `LanguageModelSession` drives the tool loop and the model is a
  `LanguageModel`.

The app also has a 16-request connector set and a 39-request everyday set;
this page reports the hard set only.

## Quality

Pass rate per run, out of 19 (passes in brackets):

| Path | Runs | Per run | Mean |
|---|---|---|---|
| (a) hand-written Chat Completions loop | 3 | 0.789 (15), 0.947 (18), 0.947 (18) | 0.895 |
| (b) generic Foundation Models adapter, same client | 6 | 0.947 (18), 0.895 (17), 0.842 (16), 0.947 (18), 0.895 (17), 0.895 (17) | 0.904 |
| (c) this package | 2 | 0.947 (18), 0.842 (16) | 0.895 |

The three paths overlap: the best run of each is 18 of 19, and the spread
within one path (up to 3 requests) is larger than the gap between the means.
This package is in the same quality band as the others, not better.

**Every request was answered.** No request on this package was refused by
the API: strict function schemas, `allowed_tools` and encrypted reasoning
replay were all accepted live. Version 0.1.0 could not run tool turns on
GPT-6 at all.

## Cost

| Path | Per hard-set run | Basis |
|---|---|---|
| (c) this package | $0.031–0.034 | reported per step through `OpenAIPricing` |
| (a) hand-written loop | ~$0.018 | estimate from token counts; the loop reports no actual cost |
| (b) generic adapter | ~$0.023 | estimate from token counts |

All three use the same catalogue price for the model. The package figure is
what its pricing hook reported for every step; the other two are estimates,
so the comparison is indicative, not exact.

Why this package costs more is a **hypothesis, not measured**: each tool
round sends back the step's reasoning items, and Responses requests carry
larger inputs than the hand-written loop's. The knobs that trade it:

- **Reasoning effort:** a lower `reasoning:` on the model, or
  `OpenAIRequestMetadata.reasoningEffort` per request, means fewer reasoning
  tokens to produce and to replay.
- **Reasoning summaries** stay off unless you opt in with
  `OpenAIRequestOptions(reasoningSummary:)`; leave them off when nobody reads
  them.
- **Prompt caching:** pass `OpenAIRequestMetadata.promptCacheKey` per
  conversation, and restrict tools with `.only(…)` rather than by removing
  them, so the instructions-and-tools prefix stays identical and cacheable.

## Caveats

- 2 to 6 runs per path. One request is 0.053 of the pass rate, and runs of
  the same path differ by 0.05 to 0.1, so differences under about 0.1 are
  noise.
- The cost figures have different bases (reported vs estimated), and the
  hand-written loop reports no actual cost.
- One model. Other models, efforts and prompts can rank the paths
  differently.
- The requests, prompt and tools are the app's; the published example only
  imitates their kinds.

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
scenario. It prints the pass rate per run and a table per category with
tokens, the package's reported cost, and median and p90 latency.

```sh
cd Examples/AgentBenchmark
swift run AgentBenchmark --list          # the scenarios; no network, no key
swift test                               # offline smoke tests; no key
export OPENAI_API_KEY=YOUR_API_KEY
swift run AgentBenchmark --runs 3        # real requests; costs money
```

Its scenarios are stand-ins for the private set, so its numbers will differ
from the tables above.
