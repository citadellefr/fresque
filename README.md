# Fresque

A real-time collaborative whiteboard: a Go package hosting boards on [trame](https://github.com/citadellefr/trame), and a Flutter package in `dart/`. MIT license.

- Tests: `GOWORK=off go test -race ./...`, and for Dart, with `flutter test` rather than `dart test`: `cd dart && TMPDIR=/data/tmp nix-shell ../../app/shell.nix --run 'flutter test test/geometry_test.dart'`.
- To build against a local trame, use an untracked `dart/pubspec_overrides.yaml`.
- Go and Dart share the board format: `z` becomes the node key (`fresque.Key`, `zKey`), and Dart's `maxImageBytes`, once in base64, must fit Go's default `MaxElementBytes`.
- Boards written by earlier versions must stay readable; unknown attributes are kept.
- Release: same trame tag in `go.mod` and `dart/pubspec.yaml`, set `version` there and tag `vX.Y.Z` (nothing is pushed without the owner), then bump server and app.
