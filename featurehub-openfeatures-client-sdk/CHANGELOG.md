# Changelog

## 1.0.0

- First release: the FeatureHub provider for the OpenFeature Dart client SDK
  (Flutter and browsers), supporting server- and client-evaluated API keys,
  context reconciliation, streaming (native `EventSource` in browsers),
  polling and passive refresh, with optional HTTP connect and request timeouts.
- With a server-evaluated key a provider is for one user, and this is
  enforced: another user's context is an error (`invalidContext`), and no flags
  are served until the first user's is given again. Create a new provider for
  another user.
- A provider given a connection whose context is already built is for that user
  from the start, and does not take the features held for another context.
- A provider carries on with a connection that replaces its own, made with its
  `repository`.
- A poll interval of 0 polls once; any other must be at least 5 seconds.
- A `readTimeout` option for streaming connections (`dart:io` only).
- Shutting down closes the connection and every store and interceptor, once
  each, though one of them fails to close, which is logged.
- A provider that is stale, as its source stopped for good, reports `ready`
  again once another connection has replaced that one and its features arrive.
- A provider whose connection was rejected before any features goes on with
  another that replaces it: it reports `error`, no longer fatal, and `ready`
  once the features arrive.
- With a server-evaluated key, if a store has given the context's features and
  the request for them failed, giving the provider the same context again asks for
  them again. That goes for a transport of your own that fails to start too: the
  provider is then ready with the store's features, rather than in error.
- Initialisation succeeds with readiness Stale only when the source has
  stopped for good (READY, then STALE); Stale only because a context change is
  in progress is a timeout (ERROR, GENERAL).
- Shutting down closes the stores and interceptors, so a provider that has
  been shut down cannot be initialized again: it reports a fatal error.
- Stores are told whether the features are evaluated for a context, and the
  context the provider starts with, so a store keeps each context's features
  apart.
- If the context changes while the stores are attaching, the features they
  loaded for the one before it are not resolved for the new one: the provider
  waits for FeatureHub.
- The default mode is `passivePolling` (reading a flag refreshes features
  older than `pollInterval`, 30 seconds by default), for a client- or a
  server-evaluated key alike.
- A server-evaluated key has one active context. While a context change is in
  progress, flags resolve to the previous context's values with the reason
  `STALE`; once `waitForReady` has passed without the new context's features,
  to their defaults with `providerNotReady`, until the features arrive. Once
  FeatureHub has stopped for good, the last features serve only the context
  they belong to: any other context gets defaults with `providerNotReady`.
- Exports `FeatureHubFeatureUpdater` (with `FeatureUpdate` and `FeatureUpdateResult`), which changes features' values
  and locks through FeatureHub Edge, for tests.
- A `catchAndReleaseMode` option (and `release()`), which can be set when the
  provider is created.
- A `stores` option for feature stores, attached before connecting.
- An `interceptors` option for value interceptors, e.g. local YAML overrides.
- A failed initialization starts nothing for an invalid context, and closes the
  stores when FeatureHub does not become ready.
- Initialization reports an error, and closes the transport and stores, when a
  transport of your own throws as it starts, or the provider is shut down
  meanwhile.
- `waitForReady` covers starting too, so a server that accepts a request and
  never answers cannot hang initialization.
- Initialized again while still initializing, a provider opens no second
  connection. The last context given while initializing is the one used.
- When features do not arrive within `waitForReady`, initialization still
  fails, but the provider keeps trying and becomes ready when they do. With
  `passivePolling` it asks again when a flag is read.
- When a context change times out and its features arrive later, the provider
  reports `configurationChanged` for every flag.
- With a server-evaluated key (or `sendContext`), a context FeatureHub cannot
  represent makes every flag resolve to its default with `INVALID_CONTEXT`
  until a valid one is given, and a change in progress no longer ends that
  error. A provider initialized with one starts with the next valid context.
- Asking again for a context whose features are still awaited waits only for
  what is left of `waitForReady`.
- A `featuresUrl` option, instead of `host` and `apiKey`: the provider polls
  (or passively refreshes) the features from your own server's API, which by
  default evaluates them for the context sent as query parameters
  (`sendContext`), with `If-None-Match`/`304` handling. With none of these the
  features come from the `stores` alone.
- `headers` sent with every request, `dio` and `httpClient` options to
  replace the HTTP clients (e.g. for a proxy), and `transportFactory` for your
  own transport (WebSockets, another SSE client, ...).
- A stale environment (`236` or `edge.stale`) is reported as stale, for good;
  flags keep resolving from the last features.
- Streaming reconnects back off by default (doubling up to 5 minutes;
  `defaultReconnectPolicy`), and every value is configurable.
  In browsers, a connection error is final.
- A lost connection is no longer reported as stale. Any permanent stop after
  features have arrived (a rejection, a browser connection error, a stale
  environment) is reported as stale, for good, and flags keep resolving from
  the last features; a rejection before any features still fails
  initialization.
- `mode` is `streaming`, `activePolling` or `passivePolling` (previously
  `streaming`, `polling` or `passive`).
- A context change is not a reason to report stale: only a permanent failure
  (the repository's `connectionFailed`) or a stale environment are. The
  provider initializes if the source stopped for good with its first features
  (READY, then STALE).
- While waiting for features, passive polling asks again after a failed request.
- Only the stores that attached to the provider are closed with it.
- With a `pollInterval` of 0 nothing asks for the features again, so
  initialization fails as soon as its request has, rather than after
  `waitForReady`. A store can still make the provider ready.
- With a `pollInterval` of 0, a context change also ends as soon as its request
  fails: flags then give their defaults with `PROVIDER_NOT_READY`, not the earlier
  context's values. Setting the context again asks again.
