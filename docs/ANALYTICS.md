# Exactly One analytics contract

Issue: #12

Exactly One instruments the smallest event set needed to understand onboarding, puzzle health, daily engagement, and later monetization. Analytics is observability only: tracking is synchronous, non-throwing at the game boundary, and must never block input, saving, progression, or offline play.

## Funnel

The launch funnel can be answered directly from these events:

1. `first_open`
2. `tutorial_started`
3. `tutorial_completed`
4. `level_completed` for the fifth tutorial level
5. later progression `level_completed` events

`first_open` is persisted locally and emitted once per install. Critical lifecycle events use explicit dedupe keys so scene callbacks or repeated calls cannot double-count the same logical event.

## Required event names

Gameplay and lifecycle:

- `first_open`
- `session_start`
- `session_end`
- `tutorial_started`
- `tutorial_completed`
- `level_started`
- `level_completed`
- `level_abandoned`
- `invalid_move`
- `undo`
- `reset`
- `hint`
- `daily_started`
- `daily_completed`
- `chapter_unlocked`
- `level_select_opened`
- `level_selected`

Commerce hooks are reserved now so the later commerce implementation does not invent an incompatible vocabulary:

- `reward_offer_shown`
- `reward_offer_accepted`
- `reward_completed`
- `iap_started`
- `iap_completed`
- `save_recovered` (at launch, the saved progress could not be read and was backed up instead of being deleted; `store = progress`)

The commerce events are not emitted until the corresponding reward/IAP flows exist.

## Common dimensions

Events include only dimensions useful for product decisions:

- `app_version`
- `build_version`
- `level_id` when applicable
- `level_version` when applicable
- `board_size` when applicable
- `chapter` when a level is attached
- `mode` (`progression` or `daily`) when applicable
- `duration_ms` as session-relative or level-relative elapsed time
- a small event-specific value such as `reason`, `day_key`, `hint_action`, or whether a level was restored

Raw board coordinates, free-form text, Game Center identity, device name, email, location, advertising identifiers, and replay contents are not analytics dimensions.

## Level health

A level can be diagnosed from the relationship between:

- starts
- completions
- abandons
- invalid moves
- hints
- resets
- undo usage
- solve duration

That is enough to identify suspicious difficulty spikes without recording every visual action or maintaining a server-authoritative session.

## Daily

Entering the daily mode emits `daily_started` alongside the level start. Solving it emits `daily_completed` alongside the level completion. The UTC day key is attached so daily retention can be grouped without storing personal time-zone or location information.

## Chapters

`chapter_unlocked` fires once per chapter, when its star gate is met: after a completion, or at launch for a player whose existing stars already qualify. It carries `chapter` and `total_stars`. Comparing it with `level_completed` on the last puzzle of the previous chapter shows how many players reach the gate and then have to replay for stars, which is the signal for retuning `requiredStars`.

`level_select_opened` and `level_selected` measure whether players actually go back for stars.

## Provider boundary

`ExactlyOneAnalyticsClient` is injectable and intentionally tiny. The app plugs in `ExactlyOnePipelineAnalyticsClient`, which forwards events to GameTimeKit's shared `AnalyticsPipeline` (`ExactlyOneAnalytics.pipeline`). The pipeline:

- adds the common fields (`game = exactly-one`, `schema`, `install_id`, `session_id`, `seq`, `ts`, `app_version`, `build`, `idiom`, `os_major`, `lang`, `platform`);
- keeps a copy in `Application Support/ExactlyOne/events.jsonl`;
- while **Share anonymous usage data** is on (the default; it is in Settings), sends events to the studio's single PostHog Cloud EU project with no SDK linked: random install id, no person profiles, no IP-derived location, no IDFA;
- records `first_open`, `session_start` and `session_end` itself (a session ends after 30 minutes away), so the bridge does not forward the game's own lifecycle events. Players who were already playing before this update are flagged as predating analytics, so they record no `first_open` and are not counted as new.

The PostHog project key comes from the `POSTHOG_API_KEY` build setting (empty in the repo) via `Info.plist` (`PostHogAPIKey`); with it empty nothing leaves the device. Capture runs keep the in-memory debug client.

App Store privacy answers: **Usage Data → Product Interaction**, used for **Analytics**, **not linked**, **not used for tracking**; `PrivacyInfo.xcprivacy` declares the same.

The adapter contract does not throw into gameplay. Any network failure is buffered inside the kit's PostHog client. Exactly One remains fully playable with a no-op analytics client.

## Debugging

`ExactlyOneDebugAnalyticsClient` keeps a bounded event buffer and prints events in debug builds. This gives deterministic local inspection while the provider remains replaceable.

## Tests

Automated coverage verifies:

- the required launch and commerce event vocabulary exists
- `first_open` persists and is not duplicated
- critical dedupe keys suppress duplicate lifecycle events
- level events receive level/version/size/mode/duration dimensions
- board coordinates are not automatically included in analytics
- the pipeline bridge forwards gameplay events and leaves `first_open` and sessions to the pipeline
