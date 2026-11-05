# PR activity digest over a time window

Procedure for "summarize the activity in open PRs from the last N days"
requests on `eth-cscs/cscs-reframe-tests`. The base list of open PRs
comes from the `pr-list` command (`list_prs.sh`); this covers the
per-PR activity extraction and the digest format.

## Queries

Compute the window once, then run three queries per PR — the streams
are stored separately and never overlap (a review never appears in the
issue-comments feed, so querying only comments misses review activity):

```bash
SINCE=$(date -u -d 'N days ago' +%Y-%m-%dT%H:%M:%SZ)
REPO=eth-cscs/cscs-reframe-tests

# commits
gh api "repos/$REPO/pulls/$PR/commits" --paginate --jq \
  ".[] | select(.commit.committer.date >= \"$SINCE\") | \"  \(.commit.committer.date) \(.author.login // \"unknown\"): \(.commit.message | split(\"\n\")[0])\""

# conversation comments
gh api "repos/$REPO/issues/$PR/comments" --paginate --jq \
  ".[] | select(.created_at >= \"$SINCE\") | \"  \(.created_at) \(.user.login): \(.body | gsub(\"\n\"; \" \") | .[0:150])\""

# reviews
gh api "repos/$REPO/pulls/$PR/reviews" --paginate --jq \
  ".[] | select(.submitted_at >= \"$SINCE\") | \"  \(.submitted_at) \(.user.login) [\(.state)]: \(.body // \"\" | gsub(\"\n\"; \" \") | .[0:150])\""
```

For any review in a blocking state (`CHANGES_REQUESTED`), fetch the
review threads — the review body is only the reviewer's one-line
summary; the concrete ask, including `suggestion` blocks, lives in the
thread comments:

```bash
gh api graphql \
  -f query='query($owner:String!,$name:String!,$num:Int!){repository(owner:$owner,name:$name){pullRequest(number:$num){reviewThreads(first:50){totalCount,nodes{isResolved,comments(first:5){nodes{author{login},body,diffHunk}}}}}}}' \
  -f owner=eth-cscs -f name=cscs-reframe-tests -F num=$PR \
  --jq '.data.repository.pullRequest.reviewThreads'
```

CI state per PR comes from the rollup:

```bash
gh pr view $PR --repo $REPO --json statusCheckRollup \
  --jq '.statusCheckRollup[] | "  \(.name // .context): \(.conclusion // .state)"'
```

Do not query `repos/<repo>/commits/<branch>/check-runs` with the head
branch name: heads of fork PRs don't resolve in the upstream repo and
the call fails with 422 "No commit found for SHA". If per-check dates
are needed, resolve the SHA first with `gh pr view --json headRefOid`.

## jq pitfalls

- Put the jq program before any `-f`/`--arg` value flags in `gh`
  invocations; `gh pr view --json commits --jq --arg since ...` fails
  with opaque errors ("function not defined: n/0", "unexpected token
  \"|\""). Interpolate the `SINCE` timestamp into the jq string instead
  of passing it as `--arg`.
- Process `gh api graphql` output with gh's built-in `--jq`, not a
  piped standalone `jq` — the host may not have `jq` installed.
- In the commits feed `.author.login` can be null (web-UI merges and
  same-author pushes); fall back with `// "unknown"` so those entries
  keep showing.

## Presentation

Group by actionability, newest activity first within groups:

1. **Blocking** — PRs with unresolved blocking review threads; state
   the concrete ask (the suggestion or requested fix), not just
   "changes requested".
2. **Active in the window** — commits/comments/CI within the window,
   each with the open question that keeps it open (e.g. a reported
   failure not yet addressed by a commit).
3. **Stale** — no activity in the window; give the last-touch date and
   a nudge action.

End with a one-line tally: open count, dominant theme, number of
blocking items.
