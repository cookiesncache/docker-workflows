# docker-workflows

Shared GitHub Actions workflows that keep my Docker image repos up to date.

| Workflow | What it does in the repository that calls it |
| --- | --- |
| [`dependabot-auto-merge.yml`](.github/workflows/dependabot-auto-merge.yml) | Merges Dependabot's base-image and security updates once the required check passes. Base images can be held for a soak first. Everything else waits for a review. |
| [`dependabot-stale.yml`](.github/workflows/dependabot-stale.yml) | Keeps one issue open while any Dependabot PR has been open too long, and closes it when none are left. |

Both are [reusable workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows).
Image builds, smoke tests, `dependabot.yml`, triggers and schedules stay in each image repository.

**Callers follow `main`.** Merging here changes every image repository at once, with a write token
there. That is why nothing in this repository merges by itself, and why `main` needs
[protection](#protecting-this-repository).

## Caller files

Copy these exactly. The `permissions` block is required: a called workflow can lower the caller's token
but not raise it, and Dependabot's runs start read-only.

### docker-cups

Base-image updates merge as soon as `pr-smoke` passes. Stuck updates are reported after 3 days.

`.github/workflows/dependabot-auto-merge.yml`

```yaml
name: dependabot-auto-merge

on: pull_request

permissions: {}

jobs:
  dependabot:
    permissions:
      contents: write
      pull-requests: write
    uses: cookiesncache/docker-workflows/.github/workflows/dependabot-auto-merge.yml@main
    with:
      docker-soak-days: 0
      require-dependabot-actor: false
    secrets:
      DEPENDABOT_ALERTS_TOKEN: ${{ secrets.DEPENDABOT_ALERTS_TOKEN }}
```

`.github/workflows/dependabot-stale.yml`

```yaml
name: dependabot-stale

on:
  schedule:
    - cron: '41 7 * * *'
  workflow_dispatch:

permissions: {}

jobs:
  dependabot:
    permissions:
      issues: write
      pull-requests: read
    uses: cookiesncache/docker-workflows/.github/workflows/dependabot-stale.yml@main
    with:
      stale-days: 3
```

The second file replaces the `stale-dependabot-prs` job in `upstream-watch.yml`: delete that job and the
comments about it, and keep the `watch` job (the CUPS release check) as it is. Close any open
"Dependabot PR #N has been open for more than 3 days" issue by hand; the new workflow does not know
about those.

### docker-openclaw

Base-image updates are held for 3 days. Stuck updates are reported after 5 days.

`.github/workflows/dependabot-auto-merge.yml`

```yaml
name: dependabot-auto-merge

on:
  pull_request:
  # Daily: releases base-image updates once they have soaked.
  schedule:
    - cron: '30 13 * * *'
  workflow_dispatch:

permissions: {}

jobs:
  dependabot:
    permissions:
      contents: write
      pull-requests: write
    uses: cookiesncache/docker-workflows/.github/workflows/dependabot-auto-merge.yml@main
    with:
      docker-soak-days: 3
      docker-soak-image: linuxserver/baseimage-ubuntu
    secrets:
      DEPENDABOT_ALERTS_TOKEN: ${{ secrets.DEPENDABOT_ALERTS_TOKEN }}
```

`.github/workflows/dependabot-stale.yml`

```yaml
name: dependabot-stale

on:
  schedule:
    # Daily, after dependabot-auto-merge's 13:30.
    - cron: '10 15 * * *'
  workflow_dispatch:

permissions: {}

jobs:
  dependabot:
    permissions:
      issues: write
      pull-requests: read
    uses: cookiesncache/docker-workflows/.github/workflows/dependabot-stale.yml@main
    with:
      stale-days: 5
```

Both files replace the ones of the same name. An issue the old workflow left open is picked up and
closed by the new one.

## Inputs

`dependabot-auto-merge.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `docker-soak-days` | required | Whole days a base-image update is held, counted from Dependabot's commit. `0` merges as soon as the required check passes. Keep it at 5 or less: with a day of schedule lag it must stay under Dependabot's weekly run. |
| `docker-soak-image` | empty | The `ghcr.io` image that may be released after a soak. Required when `docker-soak-days` is not `0`. |
| `require-dependabot-actor` | `true` | Skip the run when a person caused the event, for example by pushing to Dependabot's branch. docker-cups sets `false` because that is how it works today; removing the line makes it stricter. |

`dependabot-stale.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `stale-days` | required | Whole days a Dependabot PR may stay open before it is reported. Keep it above `docker-soak-days` + 1. |

## Adding another image repository

1. Make sure its CI runs on `pull_request`, and make that job a **required status check** on `main`.
   Without one, nothing stands between a new base image and `main`.
2. In **Settings → General**, turn on **Allow auto-merge** and **Allow squash merging**.
3. In **Settings → Actions → General**, allow this repository's workflows if actions are restricted.
4. Create a fine-grained token for that repository only, with read-only **Dependabot alerts** and
   **Metadata**. Store it under **Settings → Secrets and variables → Dependabot** as
   `DEPENDABOT_ALERTS_TOKEN`. An Actions secret of that name is invisible to Dependabot's runs.
5. Add its own `.github/dependabot.yml` with the `github-actions` and `docker` ecosystems.
6. Copy a pair of caller files: docker-cups' to merge at once, docker-openclaw's to soak. Set the days,
   the image and the cron times. A soak also needs:
   - the Dockerfile at the repository root, with the base pinned as
     `FROM ghcr.io/<image>:<tag>@sha256:<digest>` and nothing after it on that line;
   - a default branch called `main`.
7. Open the change as a PR. A run where every `dependabot / …` job is *skipped* means the wiring is
   right; "Startup failure" means a wrong permission, input or secret name. After merging, start
   `dependabot-stale` once by hand from the Actions tab.

## Protecting this repository

Whoever can change `main` here can run code with a write token in every image repository. Turn on, in
**Settings → Rules → Rulesets**:

**A branch ruleset** for the default branch, enforcement *Active*, **bypass list empty**:

- **Restrict deletions**
- **Block force pushes**
- **Require a pull request before merging**, with **0** required approvals. GitHub does not let you
  approve your own PR, so 1 would lock a sole maintainer out.
- **Require status checks to pass**: `lint`

**A tag ruleset** for all tags (`*` and `**/*`), *Active*, bypass list empty: **Restrict creations** and
**Restrict updates**. This one is easy to miss: if a tag and a branch share a name,
[the tag wins](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_iduses),
so a tag called `main` would replace the branch in every caller.

Elsewhere in **Settings**:

- **General**: leave **Allow auto-merge** off.
- **Actions → General**: set workflow permissions to **read**, and leave **Allow GitHub Actions to
  create and approve pull requests** off.
- **Collaborators**: give nobody else write access. With 0 approvals, anyone who can write can merge.

### Reviewing a fetch-metadata update

Dependabot proposes new versions of the pinned actions here every week. Nothing runs a proposed
fetch-metadata: the shared workflows have no trigger of their own. Merging the PR is what puts it to
work in the image repositories, so before merging, check that the new SHA is the one the release tag
points to and read the changes between the two versions.

## How it behaves when Dependabot is the trigger

- **Token.** Dependabot's runs get a read-only `GITHUB_TOKEN`, which the `permissions` key
  [can raise](https://docs.github.com/en/code-security/dependabot/troubleshooting-dependabot/troubleshooting-dependabot-on-github-actions#changing-github_token-permissions).
  The caller has to do it, because a called workflow
  [can only lower it](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations#supported-keywords-for-jobs-that-call-a-reusable-workflow).
- **Secret.** Those runs read
  [Dependabot secrets only](https://docs.github.com/en/code-security/dependabot/troubleshooting-dependabot/troubleshooting-dependabot-on-github-actions#accessing-secrets),
  under the same `secrets.NAME` syntax, and the caller passes the value on by name. `secrets: inherit`
  is documented for organizations and enterprises, and would hand over more than is needed. If the
  secret is missing or expired, the `metadata` job fails and the PR waits; base images are not affected.
- **Which version runs.** The caller file comes from the PR's merge commit, the shared workflow from
  `main` here. Dependabot does not propose updates for a reference to a branch, so it leaves `@main`
  alone.
- **Write token.** fetch-metadata runs in its own job with `pull-requests: read`. The jobs that can write
  use no third-party action and never check out the PR.
- **Security updates are rare in practice.** GitHub raises
  [no Dependabot alerts for actions pinned to a SHA](https://docs.github.com/en/actions/reference/security/secure-use),
  and none for Docker images. A fix for a SHA-pinned action therefore arrives as a routine update and
  waits for a review.

## The 60-day pause

GitHub [disables scheduled workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
in a public repository after 60 days without repository activity.

- **Here: no effect.** Nothing in this repository has a schedule, so it can sit untouched.
- **In the image repositories: it applies as before.** The caller owns the schedule. A pause there stops
  the stuck-update alert and, in docker-openclaw, all of `dependabot-auto-merge`, because a disabled
  workflow does not run for its other triggers either. docker-cups' auto-merge has no schedule and
  keeps running. Assume that commits here do not count as activity there.
- **Why it is unlikely.** Base-image updates merge about weekly, and a stuck one is reported within days.
  If the daily runs disappear from a repository's Actions tab, re-enable each paused workflow there.

Separately, Dependabot itself
[pauses](https://docs.github.com/en/code-security/reference/supply-chain-security/troubleshoot-dependabot/dependabot-updates-stopped)
where one of its PRs has been open for more than 90 days and nobody has dealt with any. In this
repository that would stop new fetch-metadata versions from being proposed, so merge or close its PRs.
