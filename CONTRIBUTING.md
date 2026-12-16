# Contributing to Kawi

Thank you for your interest in contributing to Kawi. Whether you are reporting a bug, suggesting an improvement, or opening a pull request, this guide helps you get started quickly.

## Ways to contribute

- **Report bugs:** Open an issue on [GitHub Issues](https://github.com/marceliodes/kawi/issues/new) with your OS, Kawi version (copyable from **Settings → About → Copy Debug Info**), expected behavior, and clear steps to reproduce.
- **Suggest features:** Open an issue describing the problem you want to solve and how you expect it to work.
- **Submit pull requests:** Fix bugs, improve documentation, or implement features following the workflow below.

## Branch and pull request workflow

1. Fork the repository and create your branch from `dev`:

   ```bash
   git checkout dev
   git pull origin dev
   git checkout -b fix/short-description
   ```

2. Keep each pull request focused on a single bug fix, feature, or documentation change.
3. Open your pull request targeting **`dev`** (not `main`; `main` tracks tagged releases).
4. Include a short summary of what changed and how you tested it.

## Code style and local checks

Run these checks before you push:

```bash
dart format .
flutter analyze --no-pub --no-fatal-infos
flutter test
```

- **Dart & Flutter:** Rely on `dart format` and `flutter analyze` rather than manual style debates. Add or update widget/unit tests when changing behavior.
- **C/C++ plugins (`plugins/`, `native/`):** Match the formatting and conventions of the surrounding file.

## Commit messages

We prefer single-scope [Conventional Commits](https://www.conventionalcommits.org/) such as:

- `feat(reader): add keyboard shortcut for chapter jump`
- `fix(tts): prevent audio overlap on rapid seek`
- `docs: clarify Linux build prerequisites`

If you are unsure about commit formatting, do not worry—maintainers can squash-and-merge your pull request cleanly.

## Architecture map

New to the codebase? Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for a one-page overview of `lib/`, `plugins/`, and where to start looking.

## License

By contributing to Kawi, you agree that your contributions will be licensed under the [GNU Affero General Public License v3.0 (GNU AGPLv3)](LICENSE).
