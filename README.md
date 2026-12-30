# docker-workflows

Shared GitHub Actions building blocks that keep my Docker image repos up to date.

| Shared piece | What it does in the repository that calls it |
| --- | --- |
| [`dependabot-auto-merge.yml`](.github/workflows/dependabot-auto-merge.yml) | Merges Dependabot's base-image updates once they have waited and the required check passes. Everything else waits for a review. |
| [`dependabot-stale.yml`](.github/workflows/dependabot-stale.yml) | Keeps one issue open while any Dependabot PR has been open too long, and closes it when none are left. |
| [`upstream-release`](upstream-release/action.yml) | For an image that repackages another project's image: picks the newest release of it that has waited. |

The first two are [reusable workflows](https://docs.github.com/en/actions/how-tos/reuse-automations/reuse-workflows),
the third is a [composite action](https://docs.github.com/en/actions/tutorials/create-actions/create-a-composite-action).
Image builds, smoke tests, `dependabot.yml`, triggers and schedules stay in each image repository.

**Callers follow `main`.** Merging here changes every image repository at once, with a write token
there. That is why nothing in this repository merges by itself, and why `main` needs
[protection](#protecting-this-repository).

## The wait

No image update is adopted on the day it appears, so that somebody has time to notice a bad one. How long
is decided here and nowhere else: callers leave the number out and get the default.

To change it, open one PR here that edits these defaults. CI fails until they agree.

| File | Input | What waits |
| --- | --- | --- |
| `dependabot-auto-merge.yml` | `docker-soak-days` | a Dependabot PR for a base image, from its commit |
| `upstream-release/action.yml` | `soak-days` | a release of an upstream image, from its publication |
| `dependabot-stale.yml` | `stale-days` | nothing; it reports a PR that is still open after the wait |

Dependabot has a cooldown of its own, but it
[cannot apply one to GHCR images](https://github.com/dependabot/dependabot-core/blob/main/docker/README.md),
because GHCR shows no publication date. If that changes, the two waits add up.

Two things do not wait. Ubuntu's own package updates go in with the next build check of each image, and
`upstream-release` takes the fix for a published security advisory at once.

## Caller files

Copy these exactly. The `permissions` block is required: a called workflow can lower the caller's token
but not raise it, and Dependabot's runs start read-only.

`.github/workflows/dependabot-auto-merge.yml`, with the image that the Dockerfile pins and a cron time
before the image's own build check:

```yaml
name: dependabot-auto-merge

on:
  pull_request:
  # Releases base-image updates once they have waited.
  schedule:
    - cron: '11 5 * * *'
  workflow_dispatch:

permissions: {}

jobs:
  dependabot:
    permissions:
      contents: write
      pull-requests: write
    uses: cookiesncache/docker-workflows/.github/workflows/dependabot-auto-merge.yml@main
    with:
      docker-soak-image: linuxserver/baseimage-ubuntu
```

`.github/workflows/dependabot-stale.yml`, with a cron time after the first one:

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
```

### An image that follows upstream's releases

docker-openclaw builds on whatever release `upstream-release` picks. The choice runs in a job of its own,
without the registry credential that the build job holds:

```yaml
jobs:
  upstream:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    outputs:
      digest: ${{ steps.pick.outputs.digest }}
      shipped-digest: ${{ steps.pick.outputs.shipped-digest }}
    steps:
      - id: pick
        uses: cookiesncache/docker-workflows/upstream-release@main
        with:
          image: ghcr.io/openclaw/openclaw
          releases-repo: openclaw/openclaw
          advisory-package: openclaw
          shipped-image: ghcr.io/cookiesncache/openclaw:latest
          digest-annotation: io.cookiesncache.openclaw.upstream.digest
          adopt: ${{ inputs.adopt || false }}

  build:
    needs: upstream
    # ... builds on ghcr.io/openclaw/openclaw@${{ needs.upstream.outputs.digest }}, and writes that
    # digest and its version back as annotations on the index it publishes.
```

The alternative is to pin upstream's digest in the Dockerfile and let Dependabot move it, like a base
image. That needs no release pages and ages the exact digest, but one PR that fails its check stops all
later updates until somebody deals with it, and it cannot hurry a security fix. It suits an upstream whose
image tag does not name a release.

## Inputs

`dependabot-auto-merge.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `docker-soak-days` | [the wait](#the-wait) | Whole days a base-image update is held, counted from Dependabot's commit. `0` merges as soon as the required check passes. |
| `docker-soak-image` | empty | The `ghcr.io` image, without the registry, that may be released after the wait. Required unless `docker-soak-days` is `0`. |
| `require-dependabot-actor` | `true` | Skip the run when a person caused the event, for example by pushing to Dependabot's branch. |

`dependabot-stale.yml`

| Input | Default | Meaning |
| --- | --- | --- |
| `stale-days` | [the wait](#the-wait) plus a margin | Whole days a Dependabot PR may stay open before it is reported. |

`upstream-release`: see [`action.yml`](upstream-release/action.yml). What it does when something is
missing or looks wrong is explained at the top of [`pick.sh`](upstream-release/pick.sh), and every case
has a test in [`test/run.sh`](upstream-release/test/run.sh).

## Adding another image repository

1. Make sure its CI runs on `pull_request`, and make that job a **required status check** on `main`.
   Without one, nothing stands between a new base image and `main`.
2. In **Settings → General**, turn on **Allow auto-merge** and **Allow squash merging**.
3. In **Settings → Actions → General**, allow this repository's workflows and actions if they are
   restricted.
4. Add its own `.github/dependabot.yml` with the `github-actions` and `docker` ecosystems.
5. Copy the two caller files, and set the image and the cron times. They also need:
   - the Dockerfile at the repository root, with the base pinned as
     `FROM ghcr.io/<image>:<tag>@sha256:<digest>` and nothing after it on that line;
   - a default branch called `main`.
6. Open the change as a PR. A run where every `dependabot / …` job is *skipped* means the wiring is
   right; "Startup failure" means a wrong permission or input name. After merging, start both workflows
   once by hand from the Actions tab.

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
- **Secrets.** None are needed. Those runs could read
  [Dependabot secrets only](https://docs.github.com/en/code-security/dependabot/troubleshooting-dependabot/troubleshooting-dependabot-on-github-actions#accessing-secrets),
  not Actions secrets.
- **Which version runs.** The caller file comes from the PR's merge commit, the shared workflow from
  `main` here. Dependabot does not propose updates for a reference to a branch, so it leaves `@main`
  alone.
- **Write token.** fetch-metadata runs in its own job with `pull-requests: read`. The jobs that can write
  use no third-party action and never check out the PR.

### Why security updates do not merge by themselves

There is no special path for them, on purpose. GitHub raises
[no Dependabot alerts for actions pinned to a SHA](https://docs.github.com/en/actions/reference/security/secure-use),
and none for Docker images, so in these repositories it would never fire. It would also need a personal
access token to look the alerts up. A fix for an action arrives as a routine update and waits for a
review; fixes in the base image arrive with the base-image update, which does merge by itself.

## The 60-day pause

GitHub [disables scheduled workflows](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
in a public repository after 60 days without repository activity.

- **Here: no effect.** Nothing in this repository has a schedule, so it can sit untouched.
- **In the image repositories: it applies as before.** The caller owns the schedule. A pause there stops
  the stuck-update alert and all of `dependabot-auto-merge`, because a disabled workflow does not run for
  its other triggers either. Assume that commits here do not count as activity there.
- **Why it is unlikely.** Base-image updates merge about weekly, and a stuck one is reported within days.
  If the daily runs disappear from a repository's Actions tab, re-enable each paused workflow there.

Separately, Dependabot itself
[pauses](https://docs.github.com/en/code-security/reference/supply-chain-security/troubleshoot-dependabot/dependabot-updates-stopped)
where one of its PRs has been open for more than 90 days and nobody has dealt with any. In this
repository that would stop new fetch-metadata versions from being proposed, so merge or close its PRs.
