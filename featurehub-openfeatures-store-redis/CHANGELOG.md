# Changelog

## 1.0.0

- First release: `RedisFeatureStore`, Redis storage for the FeatureHub
  OpenFeature server provider, compatible with the other FeatureHub SDKs.
- The SHA is computed by `featuresSha` in `featurehub_openfeatures_server_sdk`
  (the core SDK computes none).
- Refuses to attach to a provider without an API key, since the Redis keys
  are named by the environment.
- Removes deleted features from Redis, even if another process wrote first,
  and features missing from a full set that the process last saw there
  (unlike the TypeScript store, which can keep them).
- Never replaces features from FeatureHub with older stored ones, and loads
  those another process wrote even when its own write merged them in.
- Writes every feature again, not only the updated one, when Redis has lost
  them.
- Read-only mode, with `FeatureHubProvider.readOnly`: features come from Redis
  alone, read every 5 seconds by default and never written.
- A refresh does not undo a rename (or a change of type) that FeatureHub has
  sent: neither gives the feature a new version, so Redis may still have it as
  it was.
- Reconnects when a connection fails (`ReconnectingRedisCommands`).
  `RedisFeatureStore.lazy` connects when the store is attached, so Redis need
  not be reachable at the start; what FeatureHub sent meanwhile is written once
  it is.
- Can be attached again after closing, so a provider that was not ready in time
  and is initialized again still has its store.
- Remembers removals that could not be written, so a removed feature does not
  come back when another process writes.
