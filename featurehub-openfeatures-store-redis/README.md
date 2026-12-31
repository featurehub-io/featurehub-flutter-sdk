# FeatureHub Redis store

Redis storage for the FeatureHub OpenFeature server provider
([`featurehub_openfeatures_server_sdk`](../featurehub-openfeatures-server-sdk)),
built on the [`redis`](https://pub.dev/packages/redis) package. It is the Dart
equivalent of the TypeScript SDK's `featurehub-store-redis`.

In a deployment with several instances (containers, serverless functions,
horizontally scaled services), each instance normally keeps its own copy of
the features. With `RedisFeatureStore` they share one copy in Redis:

- updates from FeatureHub reach every instance soon after any one of them
  receives them;
- a new instance starts with the stored features;
- while Redis is available, instances keep receiving updates even if their
  own connection to FeatureHub fails.

The keys and data are the same as every other FeatureHub SDK's Redis store,
so services written in different languages can share them.

## Usage

```dart
final store = await RedisFeatureStore.fromUrl('redis://localhost:6379');

await OpenFeatureAPI().setProviderAndWait(
  FeatureHubProvider(stores: [store]),
);
```

Connect with `RedisFeatureStore.fromUrl`
(`redis://[[username]:password@]host[:port][/database]`, or `rediss://` for
TLS), `RedisFeatureStore.connect(host:, port:, secure:, username:,
password:, database:)`, or give `RedisFeatureStore` your own
`RedisCommands`. The store closes its connection when the provider shuts
down or fails to initialize. If you initialize that provider again the store
connects again; your own `RedisCommands` must then open a new connection after
`close()` (`ReconnectingRedisCommands` does).

`fromUrl` and `connect` throw if Redis cannot be reached. To start whether or
not it can be, use `RedisFeatureStore.lazy(url)`: it connects when the provider
attaches the store, and an unreachable Redis is logged and tried again.

A provider attaches the store before it connects to FeatureHub. If you use the
store without a provider, do the same: call `attach` and wait for it before you
start the connection. A store attached later has missed the features FeatureHub
has already sent. It can then bring back the old key of a renamed feature, and
does not fill an empty Redis until FeatureHub next has a change.

If Redis fails later, the store logs it and the provider carries on with the
features it has. The connection is opened again when it is next needed.

The store keeps the password and the features out of its own logs. If you give
it your own `RedisCommands`, what that logs is up to you: the commands it sends
can have the Redis password (`AUTH`) and the features' values, and an error
from Redis can repeat them.

**Only client-evaluated API keys** are supported: features FeatureHub has
evaluated for one context must not be shared with others, so with a
server-evaluated key the store logs an error and does nothing. Redis
Cluster is not supported, as the `redis` package has no cluster client.

## Read-only: features from Redis alone

A process can get its features from Redis without connecting to FeatureHub:
one that is short-lived or one of many, that may not reach FeatureHub, or
whose Redis user may only read.

```dart
await OpenFeatureAPI().setProviderAndWait(
  FeatureHubProvider.readOnly(
    apiKey: 'default/a1b2c3/key*secret',
    store: RedisFeatureStore.lazy('redis://localhost:6379'),
  ),
);
```

**Something else must keep Redis up to date**: at least one process with a
FeatureHub connection and this store (not read-only), for the same
environment, with the same `prefix` and the same Redis. It can use any
FeatureHub SDK.

- The API key must be client-evaluated. It only names the environment, and is
  sent nowhere. It can come from `FEATUREHUB_CLIENT_API_KEY`; no other
  FeatureHub environment variable is read.
- Redis is read at the start and then every `refreshInterval`, 5 seconds by
  default in this mode: that is how long a change can take to arrive.
- Nothing is ever written. The Redis user needs only `GET` and `MGET`, with
  `AUTH` and `SELECT` if you use them.
- If there are no features within the provider's `waitForReady`,
  initialization fails, but the provider keeps looking and becomes ready
  when they appear.
- If Redis fails, or loses the features, the provider keeps those it has.

## Options

| Option | Default | |
|---|---|---|
| `prefix` | `featurehub` | prefix of the Redis keys |
| `backoff` | 500ms | wait before retrying a write another process interrupted |
| `retryUpdateCount` | 10 | attempts before a write is abandoned |
| `refreshInterval` | 5 minutes, or 5 seconds when read-only | how often to check Redis for features other processes wrote (`refresh()` checks at once) |

## How it works

Features are stored as a JSON array under `<prefix>_<environment id>`, with
a SHA-256 of their sorted `id:version`s under `<prefix>_<environment id>_sha`.

- **On start** the stored features, if any, are loaded into the provider,
  unless FeatureHub has already sent its own.
- **On an update from FeatureHub** the store writes it, unless Redis already
  has it or has newer versions. Writes use optimistic locking
  (`WATCH`/`MULTI`/`EXEC`): if another process wrote first, the two sets are
  merged so that a newer version of a feature is never replaced by an older
  one, and the write is retried. If Redis has lost the features, all those
  this process has are written again.
- **Removing features:** a feature deleted in FeatureHub is removed from
  Redis, even if another process wrote first. When a full set from
  FeatureHub leaves out a feature that this process last saw in Redis, the
  feature is removed. A feature that another process added since is kept.
  A removal that could not be written is remembered: the next write makes
  it, and until then the feature does not come back.
- **Every `refreshInterval`** the store compares the SHA with the one it last
  saw, and loads the features if another process has changed them. Features
  from FeatureHub that have not been written yet, or could not be, are kept.
  This only reads, with one exception: if Redis has never had any features,
  because FeatureHub's first full set could not be written, it writes them.

## Testing

The tests use an in-memory Redis. To also run them against a real Redis:

```
docker run -d --rm -p 16379:6379 redis:7.2-alpine
FEATUREHUB_TEST_REDIS=localhost:16379 dart test
```
