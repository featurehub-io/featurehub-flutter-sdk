# Changelog

## 1.0.0

- First release: `LocalYamlValueInterceptor` and `LocalYamlFeatureStore`,
  feature values from a local YAML file for the FeatureHub OpenFeature
  providers, reading the same files as the TypeScript SDK's
  `featurehub-yaml-interceptor`. Features loaded from the file have version 0,
  so FeatureHub's own features replace them.
- `LocalYamlFeatureStore` ignores the file (with a warning) once FeatureHub has
  sent its features, rather than removing those that are not in it.
  The same goes for a read-only provider once its shared store has loaded its own.
- The warning about a file that cannot be read has only the kind of error and its
  line, as the parser's message can quote the file.
  The parser no longer prints its own warnings either.
