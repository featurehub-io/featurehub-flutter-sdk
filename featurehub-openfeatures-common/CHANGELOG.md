featurehub_openfeatures_common 1.0.0
====================================
This package replaces `featurehub_client_sdk` (whose history follows) as the common basis of the FeatureHub
OpenFeature providers for Dart.

* A server-evaluated key is for one user, and this is now enforced wherever the context is sent: once a user is known, a
  context with another user key (or going to or from none) throws an `AnotherUserException` (an
  `InvalidContextException`) from `FeatureHubConnection.setContext` and `start`, and from `ClientContext.build()`.
  Nothing is requested and the context stays as it was. Close the connection and create a new one for another user
* While a changed context's features are awaited, a single feature or a delete changes nothing: the features held are
  those from before the change, and the new full set replaces them. When streaming, no `Last-Event-ID` is kept until a
  connection has sent a full set
* A poll for a context that has changed since is cancelled, so the new context's is made at once: it used to wait for the
  old one's answer, for as long as that took
* `ClientFeatureRepository.shutdown()` closes every interceptor, though one of them fails to close, which is logged
* A `RawFeatureUpdate` has the `contextHeader` it arrived for, as the context may have changed by the time a store is told
* `decodeFeatureStates`, for stores, skips entries that are not valid features, and throws if none of them is
* A cancelled `ProviderStateTracker` reports nothing more, even if `cancel()` is not awaited
* No log, error or event message has a URL's query, user and password, or an API key: they can hold the user's context
  and tokens. Only a URL's scheme, host and port are given. `safeError` gives an error as text that is safe to log. Of
  the features received, only their number, or their keys and versions, are logged
* While anything waits for features, passive polling asks again after a failed request, at most once an interval
  (FeatureHub's own, if it gives one), and closing the connection ends the wait. With an interval of 0 initialisation,
  a flag being resolved and `setContext` stop waiting once the request has failed
* A store that is already attached to another repository throws from `attach`, and a provider only closes the stores that
  attached to it
* A streaming host that is not a valid URL is logged and fails the connection, rather than being an uncaught error
* A `FeatureHubConnection` made with the `repository` of another replaces it, and closes it if it is still open. With a
  server-evaluated key it is for the same one user: another user is refused, also while there is no connection. Its
  first request has the context the user has now, and the features held are not taken for those of a context that
  changed in between. Nothing the closed one still brings is used, nor any update of
  its that catch and release mode held back. `ClientFeatureRepository.sourceContext` is the context of the features
  held, and `FeatureHubRestClient` and `FeatureSnapshotClient` have a `close()`
* A connection that replaces one that had stopped for good starts afresh: `connectionFailed` and `environmentStale` are
  false again, `Failed` becomes `NotReady`, and its features make a repository that was `Stale` `Ready`. Its first
  request has the user's context as it is now, with any change made since the other stopped. `ProviderStateTracker` then
  calls `onReady`. A listener is not told of the old connection once another listener has replaced it
* What a transport of your own tells the repository while it is being made counts for the new connection, and for nothing
  if it cannot be made. A context changed through a connection that has been replaced goes to the new one, and starting it
  starts the new one
* A connection that is replaced does not close its transport if the new one uses the same one. Features that catch and
  release mode still held back when their connection is replaced no longer leave readiness `Ready`: it is `Stale` until
  the new connection's arrive. If a store has brought features since a connection was rejected, its replacement makes
  readiness `Stale`, not `NotReady`
* If the request for a context failed, and a store or the connection before has given that context's features,
  `setContext` with the same context asks for them again. Those held stay in use meanwhile
* A `FeatureHubReceiver` ignores what it is given once a connection with another transport has replaced its own, such as
  what a transport that was still starting then brings
* A source whose name ends in `-store` is a store (`isFeatureStoreSource`), one of your own included. Any other stands
  for FeatureHub: its full set is the source's answer, and a shared store keeps it
* `FeatureHubConnection.start` called again makes one more request if a client-evaluated key's only request (a poll
  interval of 0) failed and none has succeeded since. So does initialising a provider again
* A renamed feature keeps its key when a store's copy of it is older, not only when it has the same version
* A store's old copies of features that have since been renamed no longer remove one of them from the repository, when
  one's old key is another's new one
* If a `ClientContext` change handler builds the context again, the other handlers are only told of the newer one
* A transport of your own that fails to start is told the context again when `setContext` is next called with it
* A host name with a `%` in it is refused as not valid: it is most likely a mistyped password. That includes one written
  in a way that only browsers take for a host, such as `http:/host`, or `//host` when polling. A relative URL may have
  another URL in its query
* A quote in the query of a URL, in an error, no longer ends what is left out of logs
* Closing a connection again, once another uses the same transport of your own, no longer stops that one
* A `TimeoutException` whose message is not safe to log stays a `TimeoutException`
* `startAndWait` with another context, on a connection that has already started, changes the context rather than ignoring
  it. A connection started without a context has the one already built
* A host that is not a valid URL, one without its `https://` say, is kept out of logs and errors with the API key and
  context added to it, as a valid one's are
* `FeatureHubConnection.openFor` gives a repository's open connection
* No error quotes a `Content-Type`, or an answer that is not in FeatureHub's format
* Reading a flag, or a wait that timed out, leaves nothing in memory until the connection closes
* Every request to FeatureHub Edge carries `sdk_version=2` (`edgeSdkVersion`), the protocol generation, and the SDK's
  query parameters come in a fixed order so equal requests have equal URLs for a cache in front of Edge: polling sends
  `apiKey`, `contextSha`, `sdk_version`; streaming sends `contextSha` (the context's sha256, or `0`) then
  `sdk_version`, and in browsers `xfeaturehub` last. A host's own query parameters come first, and are not repeated
* Streaming keeps the last event id and sends it as `Last-Event-ID` when it reconnects (not for a new context), so
  Edge may hold a quiet connection and end it with a `bye`. A `bye` now resets the count of failed attempts, as it ends
  a connection cleanly; but a connection that ends within 10 seconds of its request is a failure whatever it sent (a
  cache replaying a closed stream), backed off and counted towards `maxAttempts`, and three in a row are logged as a
  warning. In browsers the listener then closes the `EventSource` and reconnects itself, backing off
* `FeatureHubFeatureUpdater` changes a feature's value or lock through Edge (`PUT <host>/features/<apiKey>/<key>`), for
  tests and test tools: `update(key, FeatureUpdate.value(...) / .clear() / .lock(...))` returns a `FeatureUpdateResult`
  (`applied`, `unchanged`, `invalid`, `forbidden`, `notFound`, `notPossible`, `unavailable` with its `Retry-After`, or
  `failed`) and never throws for a status or network error. Both providers export it
* `FeatureHubConnection` streams by default for a server-evaluated key too (it no longer requires a `mode`). It holds
  features for one context at a time: `contextChangePending` (and `contextChangeStartedAt`) say a context change has
  not delivered the new context's features yet, and `setContext` for that same context waits for them again. The
  resolution helpers gain `ResolutionReason.stale`, `FeatureHubResolution.asStale` and `contextPendingResolution`. Once
  the source has stopped for good, `contextUnavailable` says the context is not the one whose features are held
  (`contextUnavailableResolution`)
* Polling takes the server's interval from each environment's `pollInterval` in a 200 or 236 body (the smallest of at
  least 5 seconds; with none, the configured interval applies again), and no longer reads `Cache-Control` `max-age`.
  `FeatureHubRestClient.maxAge` is `serverPollInterval`
* Extra headers named `x-featurehub`, `If-None-Match` or `Last-Event-ID`, in any case, are never sent: those are the
  SDK's own. A context whose header is empty has `contextSha` `0`
* Readiness is broadcast only when it changes (the first Ready, Stale -> Ready after a context change), not on every
  full set; changed features have their own events. A connection failure or a stale environment is broadcast after the
  readiness change it causes, and `FeatureHubConnection` exposes `connectionFailed`, `environmentStale` and their
  streams
* Rollout strategies are evaluated by rollout-strategies 2.0.0, which `sdk_version=2` requires (protocol 1.4.0).
  SEMANTIC_VERSION attributes are SemVer 2.0.0 (an optional `v`, a missing minor or patch is 0, pre-releases ordered by
  precedence; a context value that is not a version never matches); NOT_EQUALS means none of the values is equal, and
  INCLUDES / EXCLUDES match the values as node-semver ranges (`^1.2.0`, `~1.2`, `>=1.0.0 <2.0.0`, `1.x || >=3.0.0`,
  `1.2.3 - 2.3.4`). NUMBER attributes compare as doubles (`2.50` equals `2.5`), and INCLUDES, EXCLUDES, STARTS_WITH,
  ENDS_WITH and REGEX never match a number. BOOLEAN accepts only a boolean or `"true"` / `"false"` in any case. A list
  in the context drops the elements that are not of the attribute's type, and NOT_EQUALS / EXCLUDES match only if
  every element does (no value is excluded), where they matched if any one did
* `fhubWhenActive` has no special meaning: a strategy attribute with that name is matched against the context like any
  other, and a context key of that name passes through with its case, though the Edge API lists it among the well-known
  names
* Date-times are UTC to the second: a context date-time is sent as `YYYY-MM-DDTHH:MM:SSZ`; DATE and DATETIME accept
  only ISO-8601 (`2021-05-05 10:00:00Z` and numbers are not date-times), read one without an offset as UTC, never local
  time, and DATETIME compares its values to the second too
* A polling response to a request sent before the context changed is dropped, so it is never taken as the new
  context's features. Once closed, the streaming listeners and polling make no more requests: a context change, a
  `retry()` or a passive refresh no longer opens a new connection
* `shutdownFeatures()` resets catch and release, so the next environment's first features are not held back and nothing
  caught from the previous one is released into it. A feature removed (missing from a full set, or deleted) keeps its
  holder, which no longer exists and hears of the removal, and of the feature coming back
* A removed feature's holder has no `type` and can be copied, and `featureUpdateStream` also emits when only a
  feature's rollout strategies change its value for the context
* The streaming listeners leave the API key out of what they log
* A full set from FeatureHub (or your own server) replaces a feature that was deleted and made again with the same key,
  whatever their versions; of two with the same key in one set, the highest version is taken. `notify` takes `replace`, for a store that is the only source of features
* In catch and release mode a context change's features are applied at once, and discard the updates held back for the
  previous context. `featureUpdateStream` also emits when a feature is locked or unlocked
* A rollout strategy attribute with a type or conditional this SDK does not know never matches, rather than losing the
  whole feature, and is passed on unchanged (`decodeFeatureState`)
* A date or date-time that is not real (`2020-02-30`, `24:00`, `+99:99`) is not a date-time, rather than another date
* After a streaming event that cannot be read, the next connection asks for every feature (`dart:io`)
* `FeatureHubConnection.setContext` for a context whose request failed asks for it again (unless `askAgain` is false),
  and `startAndWait` limits starting and the wait for features together. The snapshot client forgets its `ETag` when the
  context changes
* Two quick context changes on a server-evaluated streaming key no longer leave the first one's stream open (`dart:io`)
* A late deletion of a feature that has been made again with the same key leaves the new one. A deletion is matched by id,
  or by key if either has none
* A different lock, or different rollout strategies, at the same version are applied, and reported as a change
* A renamed feature moves to its new key, by a single update as by a full set, though FeatureHub gives it no new
  version. Its old key then has no value, and a deletion finds it by its id under either key.
  A store's copy from before a rename, or a change of type, does not undo it (`withoutOutdated`)
* The first features after a change of context replace all those of the last one, even at a lower version
* A rejection (a 4xx) of a request for an earlier context no longer stops polling for the new one. Each change of
  context counts (`ClientContext.changes`): after a change and one back, the first request is still for an earlier one
* `FeatureHubTransportTarget.receiver`: a transport of your own can say which context its features are for, so that late
  ones are ignored. One that is sent the context should notify through it
* `x-featurehub`, `If-None-Match` and `Last-Event-ID` set as default headers of your own `Dio` are not sent
* `sameFeature` and `sameStrategies` compare features as the repository does
* `FeatureHubConnection.start` for a context other than the one an earlier `setContext` fetched features for is a context
  change: those features are not presented as the new context's
* Changing the context at the moment the last one's features arrive no longer takes them for the new context's, if the
  source then stops for good
* `FeatureHubConnection.setContext` stops waiting once the connection is closed, and asked again for the same context
  before any features have arrived, waits for them. Overtaken by another context change, it no longer throws the error of
  its own request (a transport of your own), but waits for the newest context's features
* `FeatureHubRestClient.request`, with a server-evaluated key, waits for the newest context's features if the context
  changes meanwhile, and for at most `requestTimeout`, or 10 seconds without one. Readiness is `Stale` until they arrive
* When polling, quick context changes make one request for the last context, not one each, and share a first poll or a
  refresh that has yet to be sent
* Every request's URL is exactly the one the other SDKs send, so a CDN shares its responses with them. A FeatureHub host
  may end in `/` or `/features`, and its own path and query string are sent as given, escapes included. A `*` in an API
  key is sent as it is when polling, not as `%2A`, and a browser's `xfeaturehub` has a space as `%20`, not `+`.
  `FeatureSnapshotClient` sends the context sorted by name, encoded in the same way
* An invalid address among an `IP_ADDRESS` strategy's values no longer stops `EQUALS` and `INCLUDES` matching the others
* `ProviderStateTracker` reports a flag whose value, strategy or lock changes without a new version, except for a new
  context's features. `ClientFeatureRepository` adds `evaluateState` and `contextsReceived`
* `SharedFeatureStore`, a store whose features processes share, and `FeatureStoreTarget.readOnly`: a server can get
  its features from such a store alone
* `FeatureStoreTarget` gains `sendsContext` and `contextHeader` (the context the provider starts with), and
  `FeatureStoreTarget.contextKey`, so a store can keep each context's features apart
* `FeatureHubConnection` (and `FeatureHubTransportTarget`) take a `readTimeout` for streaming connections (`dart:io`);
  one of 5 minutes or less is warned about, as Edge may send nothing for that long
* `FeatureHubConfig` is renamed `FeatureHubRestClient`, and the transports are split out (`lib/src/transport/`):
  `FeatureHubSseTransport` and `FeatureHubPollingTransport` (FeatureHub, with a host and API key) and
  `FeatureSnapshotTransport` (your own server, with a `featuresUrl` and no API key), sharing `PollingTransport`.
  `isClientEvaluatedKeys` is a top-level function. `FeatureHubUpdateMode` is `streaming`, `passivePolling` and
  `activePolling` (previously `streaming`, `passive` and `polling`)
* Readiness has a `Stale` state: features are held and resolved, but may not be current. A context change goes
  `Ready` to `Stale` (`ClientFeatureRepository.contextChanging`) until the new context's features arrive; a failure
  after features, or a stale environment (`236`, `edge.stale`), goes to `Stale` for good. `Failed` is only reached
  before any features, and is final. A permanent failure is its own event, `connectionFailed`
  (`connectionFailedStream`), which the providers (with `environmentStale`) use to report STALE.
  `shutdownFeatures` goes `Ready`, `Stale`, `NotReady`
* `notify(SSEResultState.features, ...)` ignores anything that is not a list (before, null emptied the repository and
  made it ready, and other values threw); features without an id, key, version or type are skipped. A deletion only
  needs the key, and `FeatureDeleted` carries the `key` and `id` rather than a `FeatureState`
* The `x-featurehub` header (and context signature) encodes keys as well as values, as JavaScript's
  `encodeURIComponent` does (a space is `%20`, not `+`), and leaves out attributes with no values
* A server-evaluated API key (without `*`) has no default mode: `FeatureHubConnection` (and the providers) require
  one, unless a transport is given
* A `config` event with an `edge.stale` key is stale whatever its value (`featureHubConfigIsStale`); a config event
  that is not a JSON object is ignored rather than throwing. `decodeFeatureHubEventData` decodes an event's data
* FeatureHub polling checks the body (`FeatureHubRestClient.featuresFromEnvironments`): a body that is not an array
  of environments, or an environment whose `features` is not an array, is an error (retried by the next poll) rather
  than a full set; a null environment, and `features` that is null, are none
* NUMBER strategy attributes use strict numbers instead of JavaScript's `parseInt` / `parseFloat`: a string must be
  exactly an integer or a decimal (an optional sign, digits, an optional fraction). A supplied value that is not a
  number (`"12abc"`, `"1e3"`, `"0x10"`, `" 3"`, `"Infinity"`) never matches, whatever the conditional (before,
  `"12abc"` was 12 and anything unparseable made `NOT_EQUALS` true), and strategy values that are not numbers are
  ignored
* A `bye` (a lost connection being re-established) no longer changes the repository's readiness: it stays ready
  with the last features, and nothing is broadcast. Previously it became not ready until the features arrived again
* A poll interval of 0 polls once and never again (a context change still fetches); before, active polling polled
  in a tight loop and passive polling on every resolution. Any other interval must be at least 5 seconds (an
  `ArgumentError`, also from `PollingTransport`; `validatePollInterval` checks one), and a FeatureHub
  `Cache-Control: max-age` below that is raised to it
* Streaming: consecutive failed attempts are counted until FeatureHub sends an event that shows the connection
  works (`featureHubEventShowsConnectionWorks`: `ack`, `features`, `feature`, `delete_feature`, `config`), not just
  until a connection opens, so a server or proxy that drops every connection still backs off and uses up
  `maxAttempts`. The browser listener's own reconnections wait at least 100ms
* Streaming: the default reconnect policy retries every status but a 4xx (`featureHubShouldRetryStatus`): a 5xx, or
  an invalid 1xx or 3xx, is retried with the 5xx backoff; every 4xx, 429 included, stops for good. Whenever the event
  source stops for good (also a status a custom policy does not retry, or running out of `maxAttempts`) the
  repository is notified of a failure, not a `bye`, so the provider goes stale after features (or fails to
  initialize before them) rather than waiting for a reconnection that never comes
* `FeatureHubConnection`'s `mode` defaults to `activePolling` with a `featuresUrl` (as the providers do), and to
  `streaming` otherwise
* `FeatureHubRestClient.loadFeatureSnapshot` and `FeatureHubRestClient.featuresSha` are removed: a transport reading
  snapshots decodes them with `FeatureSnapshot.from` and notifies the features as a full set
* `environmentIdFromApiKey` accepts a null key (giving the placeholder id)
* Requires Dart 3.12.2 or later
* Removed analytics: `logAnalyticsEvent`, the `analyticsEvent` stream, `AnalyticsEvent` and the Google Analytics
  listener (`GoogleAnalyticsListener`, `GoogleAnalyticsApiClient`, `insertGoogleAnalyticsEvValue`)
* Support for client-evaluated API keys (containing `*`): rollout strategies are evaluated locally, matching the
  TypeScript SDK (murmur3 percentage rollouts, string, number, date, date-time, semantic version, IP address and
  boolean matchers). `ClientFeatureRepository.evaluate(key, context:)` evaluates for any `StrategyContext`, and the
  feature holders apply strategies for the repository's `clientContext`. For these keys the context is never sent
  to FeatureHub and a context change does not reconnect
* `EvaluatedFeature.strategyId` is the strategy that matched locally for client-evaluated keys, and the strategy the
  server applied (`FeatureState.v`) for server-evaluated keys. A feature update that changes only the applied
  strategy (same version and value, e.g. after a context change) is now picked up
* New `ClientFeatureRepository.featuresChangedStream`, which emits whenever feature changes are applied: updates,
  updates applied by `release()` in catch and release mode, and deletions. (`newFeatureStateAvailableStream` still
  announces caught updates as waiting, and still does not emit on `release()` or deletion)
* Catch and release mode: features arriving after a reconnection make the repository ready again (they are still
  held until `release()`); previously it stayed not ready
* Catch and release mode takes effect only once the initial features (or a failure) have arrived, so it can be
  switched on when the repository is created: the initial features are applied and the initial readiness (or failure)
  is broadcast as normal. Previously a single feature update arriving first was held back, and an initial `bye` or
  `failure` was not broadcast
* `ClientContext` implements `StrategyContext`; `MapStrategyContext` evaluates against a map of attributes
* `FeatureHubRestClient` rejects a mix of client- and server-evaluated keys, and `request` takes `force`
* The OpenFeature flag metadata includes the feature's properties (`FeatureState.fp`), alongside `featureVersion`
  and `featureType`
* `FeatureHubConnection` takes a `featuresUrl` instead of a `host` and `apiKey`: it polls (or passively refreshes)
  your own server's features API through the new `FeatureSnapshotClient`, sending the context as query parameters
  (unless `sendContext` is false) and the last `ETag` as `If-None-Match`. With none of these it fetches nothing and
  the repository is filled by feature stores. `FeatureStoreTarget.host` and `apiKey` are then null, and it has
  `featuresUrl` and `connectsToFeatureHub`
* `ClientContext.attributes` gives the context's attributes
* `headers` on `FeatureHubConnection` (and `FeatureHubRestClient`, the SSE listener and `FeatureSnapshotClient`) are sent
  with every request, and `dio` / `httpClient` replace the HTTP clients, e.g. for a proxy. Browsers' `EventSource`
  cannot send headers, which is logged
* Your own transports: `FeatureHubTransport` is documented as a public contract, `transportFactory` creates one with a
  `FeatureHubTransportTarget` (the repository, the connection's settings, and the context to fetch for), and
  `FeatureHubUpdateMode` moves with it to `featurehub_transport.dart` (still exported)
* Streaming reconnects with `defaultReconnectPolicy` unless given one: 3s after a network error, 30s after a 5xx,
  doubling with each consecutive failure up to 5 minutes (previously a constant delay); every value is configurable
* In browsers, a connection error (the `EventSource` giving up, which hides whether it was a 4xx or 5xx) is final:
  the listener reports a failure and stops. Previously it retried
* `ProviderStateTracker` reports stale only for a permanent stop after features (`onStale(StaleCause)`: the
  environment going stale, or the source failing for good), once, and the providers keep resolving from the last
  features; a lost connection (`bye`) is no longer reported, and nothing is reported as recovered. A failure before
  any features is still an initialization error
* A `Cache-Control: max-age` on a FeatureHub polling response replaces the poll interval, shorter or longer (as the
  TypeScript SDK does); previously it could only lengthen it
* Polling now polls at every interval: each poll was timed from the previous response rather than its request, so
  the next one was taken as still fresh and skipped, and polling happened every other interval
* The repository builds no snapshots and computes no SHA of its features: serving snapshots belongs to the server
  SDK (its `FeatureSnapshotStore`), as does the features' SHA (`featuresSha`). `FeatureSnapshot` is what the
  snapshot client reads; its `sha` is the server's, null if it sent none, and never computed.
  `ClientFeatureRepository.evaluate` takes `interceptors: false` (to leave the value interceptors out), as the
  snapshot store evaluates
* A percentage rollout strategy matched locally resolves with the reason `SPLIT` (as the Go SDK does); other
  matches stay `TARGETING_MATCH`, including strategies the server applied
* A feature with no value set resolves to the code default with the reason `DISABLED` (as the Go SDK does), rather
  than `DEFAULT`; a matched strategy with no value keeps its id as the variant
* A stale FeatureHub environment (`236` when polling, `edge.stale` when streaming) is reported with
  `ClientFeatureRepository.markEnvironmentStale` (`environmentStale`, `environmentStaleStream`): readiness becomes
  `Stale`, and the providers report STALE for good. Your own
  server's features API is not required to send `236`
* The well-known context keys are taken from the Edge API's `StrategyAttributeWellKnownNames` (device, country,
  platform, userkey, session, version); `email` is no longer treated as one, so it keeps the case it is given
* `FeatureHubRestClient`: a 4xx response (FeatureHub rejecting the API key) marks the repository failed and the connection
  dead, so no further requests are made and polling stops, as streaming does. Previously only 400 and 404 were checked,
  and only when errors were returned as responses: by default the request threw and the repository was never marked
  failed. `request` no longer throws for a 4xx; other errors (network, 5xx, timeouts) are still thrown
* The browser SSE listener uses the native `EventSource` through `package:web` (replacing `dart:html`). It also
  fixes two bugs: `failure` events were never handled (it listened for `failed`), and the first context callback
  threw because it closed a connection that did not exist yet
* Optional HTTP `connectTimeout` and `requestTimeout` for `FeatureHubRestClient` (dio), the SSE listeners and
  `FeatureHubConnection`. In browsers `EventSource` connections are controlled by the browser, so only the request
  timeout (how long the stream may take to open) applies to streaming
* Raw feature updates for stores (the TypeScript SDK's `RawUpdateFeatureListener`, as a Dart stream):
  `ClientFeatureRepository.rawFeatureUpdates` publishes every features, feature and delete notification with its
  source (`notify` takes a `source`, defaulting to FeatureHub), including while catching. `FeatureStore` and
  `FeatureStoreTarget` define stores, which the providers attach before connecting
* Value interceptors that see the feature (the TypeScript SDK's `FeatureValueInterceptor`): `ValueInterceptor`,
  registered with `ClientFeatureRepository.addValueInterceptor` (and removed with `removeValueInterceptor`), is given
  the key and the feature's state and may supply typed values; `ValueMatch.value` is now an `Object?`. Interceptors
  are closed when the repository shuts down. The feature holders' `booleanValue`, `numberValue` and `jsonValue` now
  convert intercepted strings rather than failing
* OpenFeature support shared by the providers: `FeatureHubConnection` (streaming, active polling or passive polling, with
  readiness and server-evaluated context changes), `mapEvaluationContext`, `resolveFromEvaluation` and
  `ProviderStateTracker`
* Catch and release mode starts only after FeatureHub's own first features: features loaded from a store no longer
  count, so FeatureHub's first features replace them rather than being held back
* A full set of features removes features missing from it (e.g. loaded from a store, or deleted while disconnected);
  in catch and release mode they are removed on `release()`
* Catch and release mode: deleting a feature also discards any update for it being held back, so `release()` no
  longer brings it back
* An update with the same version and value now replaces a feature that has a different id or type (e.g. one loaded
  from a local file)
* The `dart:io` SSE listener: quick successive context changes (server-evaluated keys) no longer leave an earlier
  context's connection open
* Passive mode: after a failed request, no further request is made until the poll interval has passed, rather than
  one per evaluation during an outage
* Documented that a server-evaluated key serves a single user: where the context switches, a client-evaluated key
  must be used

featurehub_client_sdk history
=============================

1.5.0
=====
* Requires Dart 3.10 or later; upgraded to dio 5, openapi_dart_common 5, rxdart 0.28 and the 1.4.0
  featurehub_sse_client
* Reconnection is now handled by featurehub_sse_client rather than by the SDK (dart:io only; browsers use the
  native EventSource, which already reconnects). `EventSourceRepositoryListener` takes an optional
  `reconnectPolicy` to configure it. By default the connection is retried after 3s when lost, after 30s on a
  5xx, and stops on a 4xx.
  * while reconnecting the repository is marked not ready (`bye`)
  * a `failure` event or a stale edge closes the connection
  * if the event source gives up, a 4xx is reported to the repository as `failure`, anything else as `bye`
  * the initial connection is also retried, rather than raising an unhandled error
  * a client context change now drops the connection and reconnects with the new context header (previously
    it attempted to reopen the existing connection with the old header)
* `EventSourceRepositoryListener.closed` is now implemented on dart:io
* `SSEResultState.config` and `SSEResultState.error` are ignored by the repository
* adopted `package:lints` recommended rules and fixed all analyzer issues

1.4.0
=====
* Support for Fastly with GET requests and SSE requests
* Support for server side control of polling intervals
* Support for polling intervals (previous a check always called the server)
* Support for expired environments
* Deprecated jaeger interceptor

1.3.1
=====
* More robust reconnection in the face of disconnection

1.3.0
=====
* Introduce FeatureHubConfig
* Documentation updates
* Examples updates

1.2.0
=====
* null safe version

1.1.4
=====
* documentation updates

1.1.3
=====
* allow the release process for catch & release to turn the catch flag off once released. Ensure turning
  release off also releases caught flags.

1.1.2
=====
* Updated documentation

1.1.1
=====
* Update documentation
* Update for rollout support
* Update for w3c correlation context


1.0.1
=====
* Update to support the GET API and add documentation for the GET and Test APIs.
 
1.0.0
=====
* initial release of API. Dart IO support, with all platform support.
