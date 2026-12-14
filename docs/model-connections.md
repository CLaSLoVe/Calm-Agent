# Model and decision connections

The main model generates tool calls and task interfaces. The decision service only scores bounded questions and selects from allowed choices; it does not execute tools.

## Main-model compatibility

For the official OpenAI connection, Orvlet selects a model, processing tier and reasoning effort per Responses request. Old profile overrides for these three fields no longer control requests. The saved connection, credential reference and unrelated options are preserved. Custom providers and explicitly pinned URLs retain their own settings.

| Work | Model | Processing | Reasoning |
| --- | --- | --- | --- |
| Draft completion, prediction ranking, reading suggestions and quick language edits | GPT-6 Luna | Fast | none |
| Foreground tasks, interactive cards, tools, document reading and follow-ups | GPT-6.2 Sol | Ultrafast | low |
| Background task memory extraction and compression | GPT-6.2 Sol | Standard | low |

A quick language edit is the initial translation or rewrite of up to 1,000 characters typed or selected by the user. Full web pages and subsequent discussion use the foreground model. Decisions has a separate API and uses Luna without Responses processing or reasoning fields. Dictation and local prediction keep their own paths.

## Tests and acceptance

Live macOS checks request `gpt-6.2-sol` with `service_tier=default` (Standard), including foreground work and retries. A Codex CLI check explicitly selects the same model and standard configuration. The CLI omits the accelerated service tier field for Standard. Checks leave saved user preferences untouched. The Debug transport rejects third-party model endpoints before sending, since their billing tier cannot be verified. The local HTTP fixture can still exercise every provider format without a paid request. Rebuild older Debug apps before using them for live acceptance.

## Models settings

Settings → Models offers **GPT** and **Custom**.

- GPT shows a secure OpenAI API key field. One connection test checks the foreground model and Decisions. Both use the same credential reference. [Fast](https://developers.openai.com/api/docs/guides/fast-mode) and [Ultrafast](https://developers.openai.com/api/docs/guides/ultrafast-mode) have higher rates than Standard.
- Custom shows the main model's base URL, model ID and key, followed by the Jev key. Protocol, authentication and custom Jev endpoint/model settings remain under Advanced.
- Advanced model settings accept a context window in tokens. Orvlet defaults to a local budget of 128,000 and estimates the assembled request, including tool schemas and output headroom. For a smaller local model, enter its supported window. The provider applies its own tokenizer and limits.
- Switching modes preserves saved connections, each provider's credentials and the last selected connection. Unsubmitted key edits are retained per credential account. An empty key field keeps the saved key. Third-party GPT gateways remain Custom connections.

## Decisions

The selected mode chooses the decision provider. Switching saves each provider's endpoint, model and credential reference separately.

| Provider | Default base | Model | Request path |
| --- | --- | --- | --- |
| Jev | `https://api.typesafe.ai/v1` | `jev-latest` | `/systemone` |
| OpenAI Decisions | `https://api.openai.com/v1` | `gpt-6-luna` | `/decisions` |

OpenAI uses named predicate/choice questions, structured JSON evidence, and an answers array. The adapter validates probabilities, names, duplicate entries and complete choice distributions before passing results to the existing routing thresholds. Refusals provide no actionable decision. A service failure retains the existing main-model/local fallback.

GPT mode shares the active official OpenAI profile's key by reference; it never copies the secret into settings. Existing independent credential slots remain in local storage. Changing a destination invalidates an incompatible shared reference. Switching back to Custom restores Jev and its original credential slot.

Routing, reading review, card grouping, connection checks and anonymous task ranking all use the selected provider. Background requests keep the existing eligibility/privacy checks and require the selected provider's official HTTPS host. No documents, credential values, or new categories of task context are added.

References: [OpenAI reasoning guide](https://developers.openai.com/api/docs/guides/reasoning), [Decisions guide](https://developers.openai.com/api/docs/guides/decisions), [Decisions wire reference](https://developers.openai.com/api/reference/resources/decisions/methods/create).

## Verification

Local HTTP fixtures cover both decision protocols, choice routing, credential-preserving migration, mode round trips, refusals and malformed responses. The complete Models pages are rendered offscreen at production size in both appearances. Tests do not use real credentials or live providers. Run `scripts/check.py model-api state-machines` against a freshly built Debug app.

Latest verification: `.local/checks/20261125-112243/summary.json` — 212 checks passed (80 model/API and 132 state-machine checks), including error-chat persistence, retry deduplication, independent resource recovery, and offscreen views.
