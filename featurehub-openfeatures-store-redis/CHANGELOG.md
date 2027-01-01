# Changelog

## 1.0.0

- First release: `RedisFeatureStore`, Redis storage for the FeatureHub
  OpenFeature server provider, compatible with the other FeatureHub SDKs.
- The SHA is computed by `featuresSha` in `featurehub_openfeatures_server_sdk`
  (the core SDK computes none).
- If Redis has never had any features, and FeatureHub's full set could not be
  written, each refresh writes it until that succeeds, or until this process
  has read features there. If Redis is then emptied, the next update from
  FeatureHub writes back what was read, not older versions.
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
  sent, in a full set or alone: neither gives the feature a new version, so
  Redis may still have it as it was. One that another process wrote is used, for
  a feature FeatureHub has not sent this process.
- Reconnects when a connection fails (`ReconnectingRedisCommands`).
  `RedisFeatureStore.lazy` connects when the store is attached, so Redis need
  not be reachable at the start; what FeatureHub sent meanwhile is written once
  it is.
- Can be attached again after closing, so a provider that was not ready in time
  and is initialized again still has its store.
- Remembers removals that could not be written, so a removed feature does not
  come back when another process writes.
- Features that cannot be read, or a set with nothing valid in it, change
  nothing, and are loaded once repaired, even with the same SHA. What is not
  valid beside features that are is skipped.
- If Redis cannot be read when the store attaches, that is logged and tried again
  (`attach` does not throw). The first read that succeeds then also removes the
  stored features FeatureHub's full set leaves out.
- What was last written, merged with other processes' changes, is what is written
  again if Redis loses it.
- A store attached to one provider refuses another.
- An invalid Redis URL is not repeated in the error, as it can have a password,
  also when only its database or its percent-encoding is wrong.
- A full set also removes a feature this process received but could not write, and
  another process stored since, and is written with the newer version of a
  feature this process holds, as the repository keeps it.
- If the first write of FeatureHub's features is given up, every operation tries
  it again until it succeeds, and keeps what another process adds meanwhile.
- A Redis server's error is a `RedisCommandException` with only its code, such as
  `WRONGPASS`, as the rest can repeat the password.
