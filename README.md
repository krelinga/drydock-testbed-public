# drydock-testbed-public

A public fixture for [Drydock](https://github.com/krelinga/drydock). It exists
because GitHub's interaction limits only apply to public repositories.

## The question

A repository's interaction limit (*Settings → Moderation options →
Interaction limits*) can restrict who may comment, open issues and open pull
requests. Does *Limit to repository collaborators* also refuse:

1. **Drydock's GitHub App bot**, acting through a workspace's broker token, and
2. **`github-actions[bot]`**, acting through a workflow's `GITHUB_TOKEN`?

Neither is a collaborator in the usual sense, and GitHub's documentation does
not say. This repository answers the question by measuring it.

## What the probe does

`probe.sh` runs inside a Drydock workspace of this repository, so its `gh` and
`git` act as the App bot. It dispatches `.github/workflows/probe.yml` to act as
`github-actions[bot]`.

1. **Preflight.** Checks that it is in a clone of this repository, that `gh`
   works, and that `probe.yml` is on `main`. It also tries to read the limit
   itself. The bot's token is not expected to be able to, so Claude reads it
   with an administrator's token instead.
2. **Pause.** You make sure the limit is **off**, Claude confirms through the
   API, and you type `off`.
3. **Baseline (limit off), the positive control.** The App bot opens an issue,
   comments on it, pushes a branch, opens a draft pull request, and comments on
   it. Then `github-actions[bot]` opens an issue and comments on both. All of
   these must succeed, or the probe stops: with the limit on, a refusal means
   nothing unless the same action worked with it off.
4. **Pause.** You turn the limit **on** (*Limit to repository collaborators*),
   Claude confirms, and you type `on`.
5. **Limited (limit on).** The same actions again, with the comments going to
   the baseline's issue and pull request.
6. **Results.** A table: actor × action, limit off → limit on, with GitHub's
   error text for any refusal.
7. **Pause, then cleanup.** You turn the limit **off**, Claude confirms, and you
   type `off`. The probe then closes its issues and pull requests and deletes
   its branches. If a run is interrupted, `./probe.sh cleanup <id>` does the
   same for the id it printed.

## How to read the result

| `limit on` column | Meaning |
|---|---|
| `allowed` | The limit does not apply to that actor for that action. |
| `refused: …` | The limit applies. The text is GitHub's reason, which should name the limit. |
| `skipped: …` | An earlier step was refused, so there was nothing to act on (for example, no pushed branch means no pull request). |

A refusal for a reason other than the limit (a missing permission, say) would
already have shown up in the baseline, which is why the baseline must pass
first.

## Running it

1. Merge the pull request that adds the probe. The workflow must be on `main`
   before it can be dispatched.
2. In Drydock, create a workspace of `krelinga/drydock-testbed-public` and start
   it.
3. In the workspace's terminal, from the clone, run `./probe.sh` and follow the
   pauses.
