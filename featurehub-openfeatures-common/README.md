[![Build](https://github.com/featurehub-io/featurehub-flutter-sdk/actions/workflows/openfeatures.yml/badge.svg)](https://github.com/featurehub-io/featurehub-flutter-sdk/actions/workflows/openfeatures.yml) [![pub points](https://badges.bar/featurehub_openfeatures_common/pub%20points)](https://pub.dev/packages/featurehub_openfeatures_common/score)


# FeatureHub common libraries for Dart

The common libraries underpinning the FeatureHub OpenFeature providers for Dart:

- [`featurehub_openfeatures_server_sdk`](../featurehub-openfeatures-server-sdk):
  servers and command line applications
- [`featurehub_openfeatures_client_sdk`](../featurehub-openfeatures-client-sdk):
  Flutter (Android, iOS) and browser applications

Applications should normally use one of those providers. This package holds
what they share:

- the feature repository, which holds features and their states and raises
  events when they change;
- rollout strategy evaluation for **client-evaluated API keys** (containing
  `*`), a port of the TypeScript SDK's evaluation checked against it
  (`ClientFeatureRepository.evaluate`, `ApplyFeature`): percentage rollouts
  use the same murmur3 hashing, so a user lands in the same bucket on every
  FeatureHub platform;
- the polling and SSE transports (`FeatureHubConnection`); SSE uses
  [`featurehub_sse_client`](https://pub.dev/packages/featurehub_sse_client)
  on `dart:io` and the native `EventSource` in browsers;
- OpenFeature context mapping and resolution rules shared by both providers;
- raw feature updates and the `FeatureStore` interface, for stores that keep
  a copy of the features (see below).

This package replaces `featurehub_client_sdk`, which is no longer
developed; see [Migrating from `featurehub_client_sdk`](#migrating-from-featurehub_client_sdk).
Its repository API (`ClientFeatureRepository` and the classes around it)
is still available here, and is documented from
[Getting started](#getting-started).

## Migrating from `featurehub_client_sdk`

`featurehub_client_sdk` 1.5.0 was a single package for Flutter, the web and
servers. It is replaced by an OpenFeature provider for each kind of
application, on top of this package:

| You used `featurehub_client_sdk` in | Use instead |
|---|---|
| a Flutter app or a browser | [`featurehub_openfeatures_client_sdk`](../featurehub-openfeatures-client-sdk) |
| a server or command line application | [`featurehub_openfeatures_server_sdk`](../featurehub-openfeatures-server-sdk) |

The providers connect, poll or stream, and track readiness for you, so most
applications replace their setup code with a provider and read flags
through the OpenFeature client. The repository is still there
(`provider.repository`) for code that reads features from it directly.

To keep using the repository API without OpenFeature, depend on this
package and change the imports from
`package:featurehub_client_sdk/featurehub.dart` to
`package:featurehub_openfeatures_common/featurehub.dart`. Then:

| `featurehub_client_sdk` 1.5.0 | Now |
|---|---|
| `FeatureHubConfig(host, apiKeys, repository)` | `FeatureHubRestClient(host, apiKeys, repository)`, or a `FeatureHubConnection` (see [Transports](#transports)) |
| `FeatureHubSimpleApi` | `FeatureHubRestClient` (`FeatureHubSimpleApi` remains, deprecated) |
| `EventSourceRepositoryListener(url, apiKey, repository)` | unchanged, or a `FeatureHubConnection` with `FeatureHubUpdateMode.streaming` |
| `ClientFeatureRepository`, `ClientContext`, `FeatureStateHolder` | unchanged |
| `GoogleAnalyticsListener` and the analytics events | removed: use an OpenFeature hook to record evaluations |

Behaviour that changed:

- **Client-evaluated API keys** (containing `*`) are supported: the rollout
  strategies are evaluated on the device or server, and the context is never
  sent to FeatureHub.
- **Readiness** has a `Stale` state, and `Failed` is only reported before
  any features arrive (see [Failure](#failure)).
- **Polling** follows the interval FeatureHub asks for (its `pollInterval`),
  not the `Cache-Control` header, and a rejected API key (any 4xx) stops
  further requests.

## Feature stores

`ClientFeatureRepository.rawFeatureUpdates` publishes every feature change
as it arrives, before catch and release handling, with its source: a
`FeaturesReceived`, `FeatureReceived` or `FeatureDeleted`. A `FeatureStore`
uses it to keep a copy of the features. The providers attach their `stores`
before connecting to FeatureHub; a store loads what it holds into the
repository with `notify(..., source: ...)` and ignores updates from its own
source. The name of a store of your own must end in `-store`
(`my-cache-store`, say): features from any other source count as FeatureHub's.
If you use a store without a provider, attach it before you start the
connection to FeatureHub: the repository does not repeat what it has already
received. This is the Dart equivalent of the TypeScript SDK's
`RawUpdateFeatureListener`.

Without a FeatureHub connection, `FeatureStoreTarget.host` and `apiKey`
are null. If the features come from your own server, `featuresUrl` is set
instead. These stores are available:

- [`featurehub_openfeatures_store_localstorage`](../featurehub-openfeatures-store-localstorage):
  browser storage, for the client provider in web applications;
- [`featurehub_openfeatures_store_redis`](../featurehub-openfeatures-store-redis):
  Redis, shared between server processes and with other FeatureHub SDKs.

## Value interceptors

A `ValueInterceptor` supplies feature values in place of FeatureHub's, for
example local overrides during development. Its `matched(key, featureState)`
is given the feature as FeatureHub delivered it, so it can return a value of
the feature's type (a bool, num or String, JSON as a string). Register one
with `repository.addValueInterceptor(...)`, or give it to a provider's
`interceptors`; the first registered interceptor that matches supplies the
value, overriding locked features unless `allowLockOverride: false`.
[`featurehub_openfeatures_yaml_interceptor`](../featurehub-openfeatures-yaml-interceptor)
reads overrides from a local YAML file.

## Client-evaluated API keys

With a client-evaluated key, FeatureHub sends each feature's rollout
strategies, and they are applied locally: for the repository's
`clientContext` when reading features through `ClientFeatureRepository`, or
for any context with `evaluate`:

```dart
final result = repository.evaluate(
  'colour',
  context: MapStrategyContext({'userkey': 'user-1', 'country': 'new_zealand'}),
);
print('${result.value} (strategy ${result.strategyId})');
```

The context is then never sent to FeatureHub, and a context change needs no
new request. Client-evaluated keys expose every strategy, so use them only in
trusted environments such as servers.

**A server-evaluated key means one user, one connection and one context.
Never, ever use one connection for more than one user**: for another user,
close it and create a new one, with a new repository. Server-evaluated keys
are intended for apps, browsers and batch processes. A server handling many
users needs a client-evaluated key.

This is enforced. The first context says who the user is, and `setContext`
(or `repository.clientContext.build()`) with another user key then throws an
`AnotherUserException`: nothing is requested, and the context stays as it
was. A context with no user key is an anonymous user's, so someone who signs
in or out needs a new connection too.

The context may change when that one user's own attributes do. Change it
with the connection's `setContext`, and await that before reading features:

```dart
final readiness = await connection.setContext(
  mapEvaluationContext({'targetingKey': 'user-1', 'plan': 'premium'}),
  const Duration(seconds: 10),
);
```

It completes once the new context's features have arrived, whether polling or
streaming, with `Ready`. It also completes, with `Stale`, after the time limit
you give it, or if the source stops for good or the connection is closed;
features that arrive after the time limit are still used. If you change the
context again before then, both calls wait for the newest context's features,
each up to its own limit. Until they arrive,
or if the request fails, reading the repository gives the values from before
the change (`contextChangePending` is true): that same user's own.

`repository.clientContext.build()` on its own can't be awaited, and doesn't
make readiness `Stale`, so don't use it to change a connection's context.

### Replacing a connection

To change how the features are fetched, from streaming to polling say, make
another `FeatureHubConnection` with the same `repository`, and `start` it. It
replaces the one before, which is closed if it was still open, and nothing
that one still brings is used. In catch and release mode, updates that were
held back and not yet released are dropped: the new connection fetches the
current features. With a server-evaluated key it is for the same one user, and
fetches the features for the context they have now. An OpenFeature provider
carries on with a connection made for its own `repository`, and closes it when
it is shut down.

If the connection it replaces had stopped for good (FeatureHub rejected the
key, or the environment went stale), the new one starts afresh:
`connectionFailed` and `environmentStale` are false again, and requests are
made as usual. The features held stay in use, with readiness `Stale` (or
`NotReady` if there were none) until the next full set of features makes it
`Ready`: the new connection's, or one a store reads, such as another process's
from Redis. A plan changed while nothing could be fetched is in its first request,
and an OpenFeature provider that had reported stale reports ready. One whose
connection was rejected before any features is fatal: it reports an ordinary
error once that connection is replaced, and ready when the features arrive. Only
closing a connection, or failing to make another, changes none of this.

Only that makes a new connection. Once a connection is closed, reading a
feature, calling `refreshIfStale` or changing the context connects to nothing:
the repository keeps the features it has, and a changed context is sent by the
next connection. An OpenFeature provider that has been shut down can't be used
again: create a new one.

## Serving features from your own server

A server can pass its features on to its own clients, for example a web
application whose API gives the browser its features rather than the browser
connecting to FeatureHub. Building those snapshots is the server SDK's job:
attach a `FeatureSnapshotStore` to the server provider, and answer each
request from it (see the server SDK's README). This package only reads them.

Each API key can give different features, so a server may serve its clients
features from one key and use another for its own flags: one connection (or
provider) per key, each with its own repository. The server SDK's README
shows how, under "Several connections, with different API keys".

On the client, give the provider a `featuresUrl` instead of a host and API
key. A `FeatureHubConnection` with one (and no API key) uses the
`FeatureSnapshotTransport`, which polls actively or passively through a
`FeatureSnapshotClient`. It sends the context as query
parameters and the last `ETag` as `If-None-Match`, and loads each snapshot
as a full set of features.

To read a snapshot yourself, for example in a transport of your own (see
`transportFactory`), `FeatureSnapshot.from` takes what the server returned:
the snapshot, its JSON as a map or a string, or just a list of features.
Give its features to the repository as a full set:

```dart
final response = await http.get(Uri.parse('https://my.app/api/features'));
final snapshot = FeatureSnapshot.from(response.body);
repository.notify(SSEResultState.features, snapshot.features);
```

Read detailed documentation on FeatureHub [here](https://docs.featurehub.io)

Visit Demo FeatureHub Admin Console [here](https://demo.featurehub.io)

https://user-images.githubusercontent.com/9538697/135741127-d813595c-28a4-4d5b-81f2-f754e02d584e.mov


## Headers and proxies

Every provider and `FeatureHubConnection` takes:

- `headers`, sent with every request: FeatureHub polling, FeatureHub
  streaming, and your own server's features API. Use them for an API gateway,
  extra authentication, or tracing. In browsers, streaming uses the native
  `EventSource`, which cannot send headers, so use polling (or your own
  transport) if they must be sent.
- `dio`, the `Dio` that makes the polling requests;
- `httpClient`, the `http.Client` that makes the streaming connections
  (`dart:io` only).

Give your own clients to go through a proxy. On `dart:io`, for example:

```dart
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:http/io_client.dart';

HttpClient proxied() => HttpClient()
  ..findProxy = ((uri) => 'PROXY proxy.example.com:3128')
  ..addProxyCredentials(
    'proxy.example.com',
    3128,
    'corp',
    HttpClientBasicCredentials('user', 'secret'),
  );

FeatureHubProvider(
  host: 'https://edge.example.com',
  apiKey: apiKey,
  headers: {'x-gateway-key': 'abc123'},
  dio: Dio()
    ..httpClientAdapter = IOHttpClientAdapter(createHttpClient: proxied),
  httpClient: IOClient(proxied()),
);
```

Proxy credentials belong on the `HttpClient`, as above, because headers go
to the server rather than to the proxy. `connectTimeout` only applies to
clients the SDK creates, so set it on your own clients if you need it.

The SDK keeps API keys, URLs' queries and users' contexts out of its own logs.
What your own clients log is up to you: an interceptor that logs requests
(Dio's `LogInterceptor`, say), or an `http.Client` that does, can write the
full URL, which has the API key, the headers, which have the user's context
and any of your own, and the features. Leave them out of what it logs. The same
goes for what an error reporter records of your clients, such as the request
held by a `DioException` your interceptor is given.

## Transports

A `FeatureHubConnection` fills its repository through one of three built-in
transports, chosen by what it is given (or through your own; see below):

| Given | Transport | Modes |
|---|---|---|
| a `host` and an `apiKey` | `FeatureHubSseTransport`, streaming from FeatureHub Edge | `streaming` |
| a `host` and an `apiKey` | `FeatureHubPollingTransport`, polling FeatureHub Edge through a `FeatureHubRestClient` | `activePolling`, `passivePolling` |
| a `featuresUrl`, and no `apiKey` | `FeatureSnapshotTransport`, polling your own server through a `FeatureSnapshotClient` | `activePolling`, `passivePolling` |

`activePolling` polls every `pollInterval`; `passivePolling` fetches only
when a flag is read and the features are older than `pollInterval`. Both
polling transports share their scheduling (`PollingTransport`). A
`pollInterval` of 0 polls once, at start-up, and never again (a context
change still fetches); any other interval must be at least 5 seconds, and a
FeatureHub `Cache-Control: max-age` (read only from a `200` or `236`) below
that is raised to it. `validatePollInterval` checks an interval.

## Writing your own transport

The SDK specifications are in
[featurehub-sdk-docs](https://github.com/featurehub-io/featurehub-sdk-docs/tree/1.0-initial-log) (tag `1.0-initial-log`).
[`featurehub-protocol.yaml`](https://github.com/featurehub-io/featurehub-sdk-docs/blob/1.0-initial-log/specs/featurehub-protocol.yaml)
is a machine-readable specification of the FeatureHub protocol as the SDKs
use it: the feature encoding and SHA, polling scheduling, the repository,
the transport contract, provider wiring and FeatureHub Edge's polling and
streaming, with test vectors, for implementing them in other languages.
[`feature-snapshot-protocol.yaml`](https://github.com/featurehub-io/featurehub-sdk-docs/blob/1.0-initial-log/specs/feature-snapshot-protocol.yaml)
specifies the separate snapshot protocol, built on it: your own server
re-serving features to its clients, and the snapshot client.
[`openfeature-resolution.yaml`](https://github.com/featurehub-io/featurehub-sdk-docs/blob/1.0-initial-log/specs/openfeature-resolution.yaml)
specifies how the providers resolve a flag, so other-language providers give
the same results: the order of checks, type conversion, reasons, variants,
error codes and flag metadata.
[`feature-store.yaml`](https://github.com/featurehub-io/featurehub-sdk-docs/blob/1.0-initial-log/specs/feature-store.yaml) specifies feature stores:
the store contract, how store features are treated, the local storage, Redis
and YAML formats (shared with the other SDKs), and how stores pair with
value interceptors.
[`rollout-strategies.yaml`](https://github.com/featurehub-io/featurehub-sdk-docs/blob/1.0-initial-log/specs/rollout-strategies.yaml) specifies
rollout strategy evaluation (percentage rollouts and every matcher), with the
golden fixture generated from the TypeScript SDK as its conformance suite.
NUMBER, SEMANTIC_VERSION and BOOLEAN attributes, and lists in the context,
are the deliberate differences:

- A number in the context or a strategy must be exactly an integer or a
  decimal (`12`, `-5`, `2.5`), so `"12abc"`, `"1e3"` and `"0x10"` are not
  numbers and never match, where the TypeScript SDK reads them as 12, 1000
  and 0. Numbers compare as doubles (`2.50` equals `2.5`), and the string
  conditionals (INCLUDES, EXCLUDES, STARTS_WITH, ENDS_WITH, REGEX) never match
  a number.
- A semantic version is SemVer 2.0.0, with an optional leading `v` and a
  missing minor or patch read as 0 (`2.0` is `2.0.0`); pre-releases are
  ordered by SemVer precedence (`1.2.3-beta` is before `1.2.3`). NOT_EQUALS
  means none of the values is equal, and INCLUDES / EXCLUDES treat the values
  as npm (node-semver) ranges: `^1.2.0`, `~1.2`, `>=1.0.0 <2.0.0`,
  `1.x || >=3.0.0`, `1.2.3 - 2.3.4`. A context value that is not a version
  never matches.
- A boolean is `true` or `false`, or the strings `"true"` / `"false"` in any
  case; anything else (`"yes"`, `"1"`) is not a boolean and never matches,
  where the TypeScript SDK reads it as false.
- When the context gives a list (`roles: ['admin', 'viewer']`), elements that
  are not of the attribute's type are ignored. NOT_EQUALS and EXCLUDES match
  only if no element is excluded, so `roles EXCLUDES admin` does not match
  `['admin', 'viewer']`; the other conditionals need any one element.

A transport is what fetches the features: the built-in ones stream or poll
FeatureHub, or poll your own server. To use something else, such as
WebSockets, another SSE client or a message queue, write a
`FeatureHubTransport` and give the provider (or `FeatureHubConnection`) a
`transportFactory`. It is called with a `FeatureHubTransportTarget`, which
holds:

- the `repository` to fill;
- the settings the provider was given: `host`, `apiKey`, `featuresUrl`,
  `mode`, `pollInterval`, `headers`, `reconnectPolicy`, the timeouts, and any
  `dio` and `httpClient`;
- `sendsContext`, and the context to fetch for, as `contextAttributes`
  (`{'userkey': ['fred'], ...}`) or `contextHeader` (FeatureHub's
  `x-featurehub` form);
- `receiver(forContext: contextHeader)`, which takes what one context's
  request or connection brings, and ignores it once the context has changed, or
  another connection has replaced this one.

A transport implements four methods:

| Method | What it must do |
|---|---|
| `start()` | Start fetching. Initialization waits, up to `waitForReady`, for the first full set of features. If this throws, initialization fails (`GENERAL`) and the transport is closed. |
| `contextChanged()` | If `sendsContext`, fetch the features for the new context and notify them as a full set; the provider waits for that. If this throws, it is called again when the application asks for that context again. Otherwise do nothing. |
| `refreshIfStale()` | Passive mode: fetch if the features are older than `pollInterval`. Called as flags are resolved. Otherwise do nothing. |
| `close()` | Stop, and release any connections. It may be called more than once, and again after a `start()` that was still running. |

It gives what it receives to the repository with `notify`. A transport that is
sent the context (`sendsContext`) should call `notify`, and
`markEnvironmentStale`, on a `receiver` for each request or connection instead,
made with the `contextHeader` it sent. Features fetched for one context can
arrive after it has changed; given to the repository directly, they would be
taken for the new context's. If you call the repository's `notify`, leave
`source` out, or give a name that does not end in `-store`, which is a store's.

| Call | When |
|---|---|
| `notify(SSEResultState.features, features)` | The full set of features (a `List<FeatureState>`, or their JSON). The first makes the provider ready; features missing from a later set are removed. Anything that is not a list is ignored (logged), changing nothing; a feature without an id, key, version or type is skipped, and counts as not in the set. |
| `notify(SSEResultState.feature, feature)` | One feature added or updated (an invalid one is skipped). |
| `notify(SSEResultState.deleteFeature, feature)` | One feature deleted: only its `key` is needed. |
| `notify(SSEResultState.bye, null)` | The connection was lost and is being re-established. The repository's readiness does not change and the provider reports nothing (not `stale`); features arrive again on reconnection. |
| `notify(SSEResultState.failure, null)` | The connection has failed for good (for example an invalid key). Stop trying. The repository's `connectionFailed` becomes true. Before any features readiness is `Failed` and the provider fails to initialize; after them readiness is `Stale`, and the provider reports `stale` and keeps resolving from the last features, unless another connection [replaces this one](#replacing-a-connection). |

FeatureHub's event stream sends exactly these, as event names (`features`,
`feature`, `delete_feature`, `bye`, `failure`) with JSON data, so a
transport relaying them can pass each one on with
`notify(SSEResultStateExtension.fromJson(name), jsonDecode(data))` (or
`decodeFeatureHubEventData(data)`). A `config` event whose data has an
`edge.stale` key, whatever its value (`featureHubConfigIsStale(data)`), means
the environment will not change again: call `markEnvironmentStale()` and
stop. Other `config` events are ignored. `FeatureSnapshot.from` reads the snapshots your own
server serves.

A WebSocket transport, whose server sends `{"event": ..., "data": ...}`
messages, with the `contextHeader` each is for, and is sent the context when it
changes, looks like this (it is
also a test, in `test/openfeature/custom_transport_test.dart`):

```dart
class WebSocketTransport implements FeatureHubTransport {
  final FeatureHubTransportTarget target;
  WebSocket? _socket;

  WebSocketTransport(this.target);

  @override
  Future<void> start() async {
    final socket = await WebSocket.connect(
      target.featuresUrl!,
      headers: target.headers,
    );
    _socket = socket;
    socket.listen(
      (message) {
        final json = jsonDecode(message as String) as Map<String, dynamic>;
        // ignored if the context has changed since it was sent
        target
            .receiver(forContext: json['contextHeader'] as String?)
            .notify(
              SSEResultStateExtension.fromJson(json['event']),
              json['data'],
            );
      },
      onDone: () => target.repository.notify(SSEResultState.bye, null),
    );
    _sendContext();
  }

  void _sendContext() => _socket?.add(
    jsonEncode({
      'context': target.contextAttributes,
      'contextHeader': target.contextHeader,
    }),
  );

  @override
  Future<void> contextChanged() async => _sendContext();

  @override
  Future<void> refreshIfStale() async {}

  @override
  Future<void> close() async => _socket?.close();
}

FeatureHubProvider(
  featuresUrl: 'wss://my.app/features',
  transportFactory: WebSocketTransport.new,
);
```

Whether the context is sent depends on the API key. With a client-evaluated
key it never is, and the strategies are evaluated locally. With a
server-evaluated key it always is. Without a key (only a `featuresUrl`, or
nothing), `sendContext` decides: it defaults to true for the client provider
and false for the server provider. A production transport would also
reconnect after a lost connection, for example using `reconnectPolicy`.

## Getting started

Add dependency:

```yaml
dependencies:
  featurehub_openfeatures_common: ^1.0.0
```

Add import package:
```dart
import 'package:featurehub_openfeatures_common/featurehub.dart';
```

Follow these 3 steps to connecting to FeatureHub:

### 1. Locate your API Key 
Find and copy your _Server evaluated API Key_ from the FeatureHub Admin Console on the API Keys page -
you will use this in your code to configure feature updates for your environments.
It should look similar to this: ```default/806d0fe8-2842-4d17-9e1f-1c33eedc5f31/tnZHPUIKV9GPM4u0koKPk1yZ3aqZgKNI7b6CT76q```.
A _Server evaluated API key_ is designed for insecure clients, e.g. Browser or Mobile, and evaluates one user per client; a _Client evaluated API key_ (containing `*`) evaluates the strategies locally (see [Client-evaluated API keys](#client-evaluated-api-keys)). More on this [here](https://docs.featurehub.io/#_client_and_server_api_keys)

### 2. Connect to the FeatureHub server:

Create FeatureHub Repository that holds feature states by providing your FeatureHub server url and API Key from the previous step:

```dart
repository = ClientFeatureRepository();

fhConfig = FeatureHubRestClient(
'http://localhost:8903',
[
'default/806d0fe8-2842-4d17-9e1f-1c33eedc5f31/tnZHPUIKV9GPM4u0koKPk1yZ3aqZgKNI7b6CT76q'
],
repository!);
```

### 3. Get features state from your code:

```dart
class Sample extends StatelessWidget {
  const Sample({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
            appBar: AppBar(
              title: Text('My app'),
            ),
            body: StreamBuilder<FeatureStateHolder>(
                    stream: repository!
                            .feature('CONTAINER_COLOUR_FEATURE')
                            .featureUpdateStream,
                    builder: (context, snapshot) {
                      if (!snapshot.hasData) return SizedBox.shrink();
                      return Container(
                              color: snapshot.data?.booleanValue == true
                                      ? Colors.red
                                      : Colors.green,
                              child: Text('Hello world!'));
                    }));
  }
}
```


### 4. Make the call to get latest feature states from the FeatureHub server: 

```dart
fhConfig!.request();
```

`request` is an async method and it will return its content directly to the Repository.
A rejection (a 4xx) is sent to the repository as a failure, which sets `connectionFailed` (and readiness `Failed`
before any features, `Stale` after them).

If the request has no data or an api key doesn't exist, that is not considered an error because they may just
not yet be available and you don't want your application to fail.

## Feature state methods

* Get a raw feature value through "Get" methods
    - `getFlag('FEATURE_KEY')` returns a boolean feature value or _null_ if the feature does not exist
    - `getNumber('FEATURE_KEY')` | `getString('FEATURE_KEY')` | `getJson('FEATURE_KEY')` returns the value of the feature or _null_ if the feature value is empty or does not exist
    - `exists('FEATURE_KEY')` returns _true_ if feature key exists, otherwise _false_
    - `feature('FEATURE_KEY')` | `getFeatureState('FEATURE_KEY')` returns `FeatureStateHolder` if feature key exists or _null_ if the feature value is not set or does not exist





## Advanced usage with Rollout Strategies

FeatureHub supports _server side_ evaluation of complex rollout strategies
that are applied to individual feature values in a specific environment. This includes support of preset rules, e.g. per **_user key_**, **_country_**, **_device type_**, **_platform type_** as well as **_percentage splits_** rules and custom rules that you can create according to your application needs.

For more details on rollout strategies, targeting rules and feature experiments see the [core documentation](https://docs.featurehub.io/#_rollout_strategies_and_targeting_rules).



#### Coding for Rollout strategies
There are several preset strategies rules we track specifically: `user key`, `country`, `device` and `platform`. However, if those do not satisfy your requirements you also have an ability to attach a custom rule. Custom rules can be created as following types: `string`, `number`, `boolean`, `date`, `date-time`, `semantic-version`, `ip-address`

FeatureHub SDK will match your users according to those rules, so you need to provide attributes to match on in the SDK:

**Sending preset attributes:**

Provide the following attribute to support `userKey` rule:

```dart
    repository.clientContext.userKey('ideally-unique-id').build(); 
```

to support `country` rule:

```dart
    repository.clientContext.country(StrategyAttributeCountryName.NewZealand).build(); 
```

to support `device` rule:

```dart
    repository.clientContext.device(StrategyAttributeDeviceName.Browser).build(); 
```

to support `platform` rule:

```dart
    repository.clientContext.platform(StrategyAttributePlatformName.Android).build(); 
```

to support `semantic-version` rule:

```dart
    repository.clientContext.version('1.2.0').build(); 
```

or if you are using multiple rules, you can combine attributes as follows:

```dart
    repository.clientContext.userKey('ideally-unique-id')
      .country(StrategyAttributeCountryName.NewZealand)
      .device(StrategyAttributeDeviceName.Browser)
      .platform(StrategyAttributePlatformName.Android)
      .version('1.2.0')
      .build(); 
```

**Sending custom attributes:**

To add a custom key/value pair, use `attr(key, value)`

```dart
    repository.clientContext.attr('first-language', 'russian').build();
```

Or with array of values (only applicable to custom rules):

```dart
   repository.clientContext.attrs('languages', ['russian', 'english', 'german']).build();
```

You can also use `repository.clientContext.clear()` to empty your context.

In all cases, call `build()` and then `await fhConfig!.request(force: true)`, which sends the new attributes to the server
and completes once the features for them have arrived. If you change the attributes again meanwhile, it waits for the
newest ones' features. It throws if the request fails, or after `requestTimeout` (10 seconds if you set none; features
that arrive after those 10 seconds are still used). Without `force`, no request is made while the features held are
still fresh. Until the new features arrive, or if the request fails, readiness is `Stale` and reading a feature gives
its value from before the change. With a `FeatureHubConnection`, use its `setContext` instead (see
[Client-evaluated API keys](#client-evaluated-api-keys)).


**Coding for percentage splits:**
For percentage rollout you are only required to provide the `userKey` or `sessionKey`.

```dart
    repository.clientContext.userKey('ideally-unique-id').build();
```
or

```dart
    repository.clientContext.sessionKey('session-id').build();
```

For more details on percentage splits and feature experiments see [Percentage Split Rule](https://docs.featurehub.io/#_percentage_split_rule).

## Updating features via SSE (server-sent events)

In the examples above the mechanism to retrieve feature states from the FeatureHub server is based on the `GET` request. However, there is also an option to update the FeatureHub repository using SSE protocol. The advantage of SSE method is that it provides real time updates for features by keeping a link open to the FeatureHub
Edge Server. However, as you can imagine this is an expensive operation to do on a battery and we do not recommend it
for Mobile except for short periods. Please consider carefully if you decide to use this method.

Because these two update methods are interchangeable, you can include them in the same application. You
could swap between *GET* when your app swaps to the background and *EventSource* when your app swaps to the foreground 
if immediate updates are important.

## Failure

The repository's readiness says whether it holds features, and whether they are current:

```dart
enum Readyness {
  NotReady, // no features are held
  Ready,    // features are held and are current
  Stale,    // features are held and keep being resolved, but may not be current
  Failed,   // the connection failed before any features were received
}
```

`Stale` means there are features to use. The first response can hold features and also say that no more will come, and
readiness is then `Stale` straight away, so code waiting for the first features should go on for `Stale` as well as for
`Ready`.

Readiness is `Stale` while a context change is in progress (server-evaluated keys: until the new context's
features arrive; those held are the same user's from before the change, as a server-evaluated key is only ever for
one user), and for good once the source has stopped: the connection failed after features
(`connectionFailed`, `connectionFailedStream`) or the environment went stale (`environmentStale`,
`environmentStaleStream`). A full set of features makes it `Ready` again, unless the source has stopped. `Failed`, and
`Stale` once the source has stopped, end only when [another connection replaces that one](#replacing-a-connection). Readiness
never goes straight from `Ready` to `NotReady` (`shutdownFeatures` goes `Ready`, `Stale`, `NotReady`), and nothing
makes it `Failed` once features have arrived. A lost connection being re-established (a `bye`) changes nothing.
    
## FeatureHub Test API

The FeatureHub Test API is available in this SDK, but it is not broken out into a separate class. The purpose of the
test API is to allow you to update features primarily when writing automated integration tests. 

We provide a method to do this
using the `FeatureServiceApi.setFeatureState` method. Use of the API is based on the rights of your API Key. 
Generally you should only give write access to service accounts in test environments.

When specifying the key, the Edge service will get the latest value of the feature and compare your changes against
it, compare them to your permissions and act accordingly.  

You need to pass in an instance of a FeatureStateUpdate, which takes three values, all of which are optional:

- `lock` - boolean type. If true it will attempt to lock, false - attempts to unlock. No value will not make any change.
- `value` - this is `dynamic` kind of value and is passed when you wish to _set_ a value. Do not pass it if you wish to unset the value.
For a flag this means setting it to false (if null), but for the others it will make it null (not passing it). 
- `updateValue` - set this to true if you wish to make the value field null. Otherwise, there is no way to distinguish
between not setting a value, and setting it to null.

We don't provide a wrapper class for this because most of the code comes directly from the `featurehub_client_api` and
you need to include that and its dependencies in your project to use this capability.

Sample code might look like this:

```dart
final _api = FeatureServiceApiDelegate(ApiClient(basePath: hostURL));
_api.setFeatureState(apiKey, featureKey, FeatureStateUpdate()..lock = false ..value = 'TEST'); 
```   
