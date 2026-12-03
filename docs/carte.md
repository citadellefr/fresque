# Carte de fresque

## But et place
Tableau blanc collaboratif : paquet Go `fresque` (format de tableau servi par le hub de **trame**) et client Flutter
dans `dart/`. Dépend de trame (`go.mod` : `v0.6.0`, `dart/pubspec.yaml` : `ref: v0.6.0`).
Dépendants : **server** (`go.mod`, `v0.1.1`) et **app** (`pubspec.yaml`, `ref: v0.6.0`, uniquement `features/office/`).

## Où est X ?
- Hub et options Go : `fresque.go` ; tableau, clés `z`, fichier : `board.go`
- Session Dart (sur `DocSession` de trame), présence et brouillon de trait : `dart/lib/src/session.dart`
- Tableau côté client (éléments lus du document, ordre d'empilement, changements) : `dart/lib/src/board.dart`
- Contrôleur (outil, sélection, suivi d'un pair) : `dart/lib/src/controller.dart`
- Éléments, formes, géométrie : `dart/lib/src/element.dart`, `shapes.dart`, `geometry.dart`
- Vue, rendu, export PNG et PDF : `dart/lib/src/board_view.dart`, `render.dart`, `pdf.dart`
- Presse-papiers, images : `dart/lib/src/clipboard.dart`, `images.dart`
- Protocole et format de fichier : `README.md` § Protocol et § File format
- Faux de session pour les tests Dart : `dart/test/fakes.dart`

## Construire et tester vite
Go (fresque est hors du go.work de Citadelle) :
- `GOWORK=off go vet ./...` ; un test : `GOWORK=off go test -run Board .`
Dart (`flutter test`, pas `dart test` ; flutter n'est pas dans le PATH) :
- analyse : `cd dart && TMPDIR=/data/tmp nix-shell ../../app/shell.nix --run 'flutter analyze'`
- un fichier : `cd dart && TMPDIR=/data/tmp nix-shell ../../app/shell.nix --run 'flutter test test/geometry_test.dart'` (~35 s, nix-shell compris)
- voie rapide (environnement sourcé, ~5 s) : voir `app/docs/carte.md`, « Construire et tester vite » ; `dart/` utilise le même `../../app/shell.nix`.
- contre un trame local : `dart/pubspec_overrides.yaml` non suivi (`dependency_overrides`).

## Publier
Rien n'est poussé sans l'humain. 1. Si trame change, son tag dans `go.mod` et `dart/pubspec.yaml`.
2. Entrée en tête de `CHANGELOG.md` et `dart/CHANGELOG.md`. 3. `version:` de `dart/pubspec.yaml`.
4. Commit puis `git tag vX.Y.Z`. 5. server (`go.mod`) et app (`pubspec.yaml`) montent ensuite leur version.
