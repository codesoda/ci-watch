# ci-watch

A [Claude Code](https://docs.claude.com/en/docs/claude-code) skill that waits for a
PR's GitHub CI checks to finish and returns a slim pass/fail summary — **one
background call** instead of polling `gh pr checks` by hand.

## What it does

`watch.sh` runs a single long-lived poll loop that blocks until every check on one or
more PRs has settled, then prints a one-line verdict per PR plus a compact per-check
breakdown. Full JSON and failing-job logs are written to a temp file so logs never
pollute stdout. As a Claude Code skill it's meant to be launched in the background,
so you can keep working while CI runs.

## Usage

```bash
# current branch's PR
bash watch.sh

# explicit PR number / URL / branch (numbers use the cwd repo unless --repo given)
bash watch.sh 1234
bash watch.sh https://github.com/owner/name/pull/1234

# watch several at once — one call, one combined summary
bash watch.sh 1234 1240 --repo owner/name
```

Requires an authenticated [`gh`](https://cli.github.com/) and [`jq`](https://jqlang.github.io/jq/).

See [`SKILL.md`](./SKILL.md) for the full skill definition: arguments, options/env
vars, output format, exit codes, and behaviour notes.

## Install as a Claude Code skill

Symlink this repo into your skills directory:

```bash
ln -s "$PWD" ~/.skills/.agents/skills/ci-watch
```
