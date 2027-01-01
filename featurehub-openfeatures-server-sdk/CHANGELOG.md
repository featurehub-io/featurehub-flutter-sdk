# Changelog

## 1.0.0

- First release: the FeatureHub provider for the OpenFeature Dart server SDK,
  supporting client- and server-evaluated API keys, streaming, polling and
  passive refresh, with optional HTTP connect and request timeouts.
- With a server-evaluated key a provider is for one user, and this is
  enforced: a resolution for another user returns its default value with
  `INVALID_CONTEXT`. Use a client-evaluated key for many users.
- The host, API key, mode and poll interval can come from
  `FEATUREHUB_EDGE_URL`, `FEATUREHUB_CLIENT_API_KEY` (preferred) or
  `FEATUREHUB_SERVER_API_KEY`, `FEATUREHUB_CONNECT_TYPE` (`active`, `passive`
  or `streaming`) and `FEATUREHUB_CONNECT_INTERVAL` (a duration such as `30s`).
  The provider streams unless there is a mode or a poll interval. A poll
  interval of 0 polls once; any other must be at least 5 seconds. Polling
  takes its request timeout from `FEATUREHUB_POLLING_REQ_TIMEOUT`; streaming
  its connect and read timeouts from `FEATUREHUB_SSE_CONNECT_TIMEOUT` and
  `FEATUREHUB_SSE_READ_TIMEOUT`, and, without a `reconnectPolicy`, its delays
  from `FEATUREHUB_SSE_INITIAL_RETRY_DELAY`, `FEATUREHUB_SSE_MAX_RETRY_DELAY`
  and `FEATUREHUB_SSE_BACKOFF_MULTIPLIER`. Every duration is one number and a
  unit (`ms`, `s`, `m`, `h`); an invalid value is an `ArgumentError`.
- With a server-evaluated key, each context has a request and a full
  `waitForReady` of its own, which its resolutions share: a context that
  FeatureHub never answers for does not use up the time of the next. A
  resolution whose context the application has changed since ends at once: it
  never has the newer one's value, nor changes the context back.
- Shutting down closes the connection and every store and interceptor, once
  each, though one of them fails to close, which is logged.
- A `readTimeout` option for streaming connections.
- A provider that is stale, as its source stopped for good, reports `PROVIDER_READY`
  again once another connection has replaced that one and its features arrive.
- A provider whose connection was rejected before any features goes on with
  another that replaces it: it reports `PROVIDER_ERROR`, no longer fatal, and `PROVIDER_READY`
  once the features arrive.
- With a server-evaluated key, a flag read with a changed context before any
  features have come asks for that context's features and waits for them, up to
  `waitForReady`, rather than returning the default at once.
- Initialisation succeeds with readiness Stale only when the source has
  stopped for good (READY, then STALE); Stale only because a context change is
  in progress is a timeout (ERROR, GENERAL).
- Shutting down closes the stores and interceptors, so a provider that has
  been shut down cannot be initialized again: it reports a fatal error.
- The example has `/health/liveness`, stops cleanly on `SIGTERM` as well as
  Ctrl-C, and is built into an image by the repository's `Dockerfile`.
- Without a mode or a poll interval, the provider streams, for a client- or a
  server-evaluated key alike.
- A server-evaluated key has one active context. A resolution with a new
  context, and every resolution after it, waits for the new context's
  features; none is answered from the previous context's. If they do not
  arrive within `waitForReady`, the resolution returns its default with
  `PROVIDER_NOT_READY`, and the next waits again. Once FeatureHub has stopped
  for good, the last features serve only the context they belong to: any
  other context gets its default with `PROVIDER_NOT_READY`.
- Exports `FeatureHubFeatureUpdater` (with `FeatureUpdate` and `FeatureUpdateResult`), which changes features' values
  and locks through FeatureHub Edge, for tests.
- A `catchAndReleaseMode` option (and `release()`), which can be set when the
  provider is created.
- A `stores` option for feature stores, attached before connecting.
- `FeatureHubProvider.readOnly`: features from a store that processes share
  (a `SharedFeatureStore`, such as Redis), with no FeatureHub connection.
- An `interceptors` option for value interceptors, e.g. local YAML overrides.
- A failed initialization starts nothing for an invalid context, and closes the
  stores when FeatureHub does not become ready.
- Initialization reports an error, and closes the transport and stores, when a
  transport of your own throws as it starts, or the provider is shut down
  meanwhile.
- `waitForReady` covers starting too, so a server that accepts a request and
  never answers cannot hang initialization; and with `passivePolling` a
  resolution waits no longer than that for a refresh, then uses the features
  held.
- Initialized again while still initializing, a provider opens no second
  connection.
- When features do not arrive within `waitForReady`, initialization still
  fails, but the provider keeps trying and becomes ready when they do.
- A transport of your own that fails to refresh leaves the features held in
  use.
- `FeatureSnapshotStore`, a feature store that serves the provider's features
  to your own server's clients (`featureSnapshot`, `etagFor`): evaluated for
  each request's context, without value interceptors, or with no context, as
  your code chooses with `includeStrategies` (by default evaluated as for an
  empty context; with `includeStrategies: true` as delivered, strategies
  included, for clients that evaluate locally). Each snapshot's sha covers its
  features, its form and its context, and its ETag is that sha in quotes. It
  refuses to attach to a server-evaluated key, or a source with `sendContext`. The example serves `GET /features` from one.
- The snapshot store also takes a single feature that was renamed, or has other
  strategies, at the version it holds.
- Another store's copy of a feature from before a rename, or a change of type,
  does not undo it in the snapshots.
- `featuresSha`, the SHA of features' ids and versions that every FeatureHub
  SDK computes (the Redis store's), and `snapshotSha`.
- A `featuresUrl` option, instead of a host and API key: the provider polls
  (or passively refreshes) the features from another server's API, by default
  without a context, evaluating their strategies locally for each request
  (`sendContext: true` has the server evaluate them). With none of these the
  features come from the `stores` alone.
- `headers` sent with every request, `dio` and `httpClient` options to
  replace the HTTP clients (e.g. for a proxy), and `transportFactory` for your
  own transport (WebSockets, another SSE client, ...).
- A stale environment (`236` or `edge.stale`) is reported as stale, for good;
  flags keep resolving from the last features.
- Streaming reconnects back off by default (doubling up to 5 minutes;
  `defaultReconnectPolicy`), and every value is configurable.
- A lost connection is no longer reported as stale. Any permanent stop after
  features have arrived (a rejection, a stale environment) is reported as
  stale, for good, and flags keep resolving from the last features; a
  rejection before any features still fails initialization.
- `mode` is `streaming`, `activePolling` or `passivePolling` (previously
  `streaming`, `polling` or `passive`).
- A context change is not a reason to report stale: only a permanent failure
  (the repository's `connectionFailed`) or a stale environment are. The
  provider initializes if the source stopped for good with its first features
  (READY, then STALE).
- A resolution waiting for a changed context's features asks for them again after
  a failed request (passive polling), and stops waiting when the provider shuts
  down, or, with an interval of 0, once the request has failed.
- Only the stores that attached to the provider are closed with it.
- A `FeatureSnapshotStore` attached to one repository refuses another.
- With a `pollInterval` of 0 nothing asks for the features again, so
  initialization fails as soon as its request has, rather than after
  `waitForReady`. A store can still make the provider ready.
- With a server-evaluated key, a provider that failed to initialize and is
  initialized again is still for the same one user: another user's context, or
  one with no user key, is refused with `INVALID_CONTEXT`.
- A provider given a connection whose context is already built is for that user
  from the start. If they are anonymous, a context with attributes and no user
  key is their new one.
- A provider carries on with a connection that replaces its own, made with its
  `repository`.
- With passive polling, a resolution that changes the context makes one request:
  the features for the context before it are not refreshed first.
- Initializing a running provider again, also a stale one, keeps its connection
  and features, and makes no request (with a poll interval of 0, one more if none
  of its connection's has succeeded).
