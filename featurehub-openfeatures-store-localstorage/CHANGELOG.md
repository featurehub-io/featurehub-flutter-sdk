# Changelog

## 1.0.0

- First release: `LocalSessionStore`, browser storage for the FeatureHub
  OpenFeature client provider.
- With features from your own server, they are stored under its
  `featuresUrl`; with neither that nor FeatureHub, under
  `featurehub-features`.
- With a server-evaluated key (or a features server sent the context), each
  context's features are stored apart (the key ends `?contextSha=<sha>`),
  and a start loads only those of its own context.
- A deleted feature is removed by its id, so a renamed one is too, and one made
  again with its key is kept.
- An update is stored for the context it arrived for, even if the context has
  changed by the time the store is told of it.
- A single update is not stored until there is a full set to add it to.
- A stored set with nothing valid in it is ignored; one with some valid features
  loads those.
- A store attached to one provider refuses another.
