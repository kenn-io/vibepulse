# Agent instructions

- Pull requests must have a user-facing benefit or improve the developer
  experience, and the body must say which one.

## Documentation

Follow [Kit's OKF profile](https://github.com/kenn-io/kit/blob/main/docs/adopting-docs.md).
Include `type`, `title`, `description` and `generated` on new guides. Update
`generated.at` for substantive edits. Formatting alone needs no timestamp
change. README, AGENTS and CLAUDE files are exempt.

Stage new files, then run `scripts/check-docs.sh` with Go 1.27.5. It checks
tracked Markdown in the working tree against HEAD. To enable it without Xcode,
add `scripts/check-docs.sh || exit 1` to your shell pre-commit hook.
To check the whole branch, run
`scripts/check-docs.sh "$(git merge-base origin/main HEAD)"`.
