# Changelog

## v1.0.0

Initial release.

- Nightly borrowers.db build via the plugin cronjob hook, served over
  the REST API with If-Modified-Since support
- Batch transaction upload endpoint with per-transaction results and
  digest-based duplicate protection
- Version/probe endpoint for the desktop app's plugin detection
