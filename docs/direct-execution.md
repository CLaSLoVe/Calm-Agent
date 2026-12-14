# Task ownership and direct execution

Global natural-language requests resolve ownership through Jev. An accepted route (existing task, explicit archive restoration, or new independent task) is transferred to the executor without another ownership decision by the main model. Explicit task conversations already establish ownership. Invalid or stale routes, unavailable Jev, and uncertain references use a small ownership-only main-model fallback; ambiguity can ask the user rather than choose an arbitrary task.

Jev receives bounded, filtered task purposes, eligible titles and activity metadata. The same classification call can suggest which tool family to expose first. Family discovery uses a lower confidence threshold than ownership because the executor can still choose another method. The executor supplies and verifies the actual arguments. A command can only adopt a conversation that existed when it was submitted. Archived candidates are marked separately and can only be selected for explicit restoration. Active compatible activities remain the default for changed content.

The executor loads the resolved task's state, recent conversation and observed action IDs. It calls tools directly. Other capabilities are loaded on demand through `load_tools` in the same loop. New tasks, existing tools, browser work and native actions share that loop; there is no secondary simple-task engine or fallback to the old intent planner.

`control_task(invoke)` accepts partial input changes. Card buttons and model calls use `executeTaskCodeAction`: merge inputs with the execution-before state, run the registered handler, then commit input and output together under the task revision. Reading state is not a mutation. Changes to behavior still require real handler checks. Appearance changes use `manage_task(revise_view)` and preserve behavior.

The model decides when the goal is complete. A tool receipt establishes what happened in one step. An ordinary successful action leaves execution open. To close a goal the model explicitly marks its last verified action with `complete:true`, requests a final bound answer, or calls `finish`. An explicit `finish(verified)` uses the current receipt without issuing the action again. A question pauses execution. The executor waits for the entire batch and any outstanding presentation. An unknown write remains blocked against replay.

The executor can choose multiple steps without registering a plan as a tool. Every advertised function has an executable implementation and returns a tool message for the next model turn. Evidence from an intermediate delivery joins the request only after that operation succeeds. Where goal-level review is needed, it receives the confirmed steps together. Generated handlers, source permissions, write readback and attachment access checks still run at their own boundaries.

For a named public reading, `read_value` binds the source identity, value and unit to the standard card. `inspect_api` and acquisition share a recent response within the request, subject to its refresh interval. A calculation is only needed for derived outputs.

After a failed method, the executor can repair the specific step. Two failures on the same method open alternatives and prevent another identical approach. For data this can mean direct binding, another API or an observed webpage. Changing an error field alone does not reset the allowance. Alternative routes share the task owner, source qualifications and effect ledger. If the result still cannot be verified, the user sees a short explanation while the support trace keeps the failure category and field path.

The old fast-method classifier and intent-planning helpers are Debug-only historical fixtures. They are not called by the production loop or included as a production execution alternative. The frozen original experiment sources remain in `output/continuation-study-2026-11-13/`.

## Validation

The November 15 comparison and fixtures are in `output/direct-execution-study-2026-11-15/`. Raw runs are in `.local/direct-execution-2026-11-15/`. Do not replay a started live session into the same output directory.

- `scripts/continuation-study.py`: original eight continuation sessions, unchanged inputs and independent oracle; supports an explicit expected model and condition selection.
- `scripts/routing-study.py`: frozen multi-task catalogue, routing-only probes and full global-input execution probes; records binary/fixture hashes before starting.
- Continuation harness condition `direct-check`: offline direct execution, ownership, multi-step/native execution, runtime and lifecycle checks. It rejects provider calls.
- Continuation harness mode `state`: original 23 saved snapshots, four real local actions each.
- Mode `ui` exercises the actual WebKit document/bridge and is reported separately; local state checks never count as UI success.

Legacy suites that assert an `interpret_request` plan, Jev parameter-slot matching or goal-index planning describe the former architecture. Their fixtures remain available for historical reproduction; they are not evidence that the new production loop was exercised. Use the direct execution and provider-backed continuation/routing harnesses for this refactor.
