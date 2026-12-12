# Companion release versioning

Use unpadded `YYYY.M.D-alpha` for alpha releases, `YYYY.M.D-rc.N` for release
candidates, and `YYYY.M.D` for stable releases. Use the actual UTC release date.
Git tags include `v`. Docker tags and chart versions omit it. Numbered alphas,
beta releases and hotfix suffixes are unsupported.

Publish at most one alpha and one stable release per UTC day. For multiple
release candidates on the same day, increment N without moving existing tags.
N is a nonnegative integer without leading zeroes. A retry reuses the original
tag and commit, even after midnight.

## Build metadata

`.sure-version` is generated build metadata, ignored by Git. The Docker workflow
writes it into the build context before packaging. Rails, Sentry and backups
continue reading that immutable file inside the image. Source checkouts without
it use `0.0.0-dev.<commit_sha>` (or `0.0.0-dev.unknown` when unavailable). Local
Docker builds can generate the file explicitly to label their image. Otherwise,
they are development builds.

Manual builds selecting a canonical tag retain its version. They publish only
the selected commit's SHA image tag when requested.
Untagged Docker builds use the original workflow run's UTC date (`YYYY.M.D-alpha`,
or `YYYY.M.D-nightly` for schedules). Retries retain that date. Untagged builds
keep SHA tags without promoting `stable` or `latest`.
Scheduled builds additionally publish floating `nightly` and unpadded
`YYYY.M.D-nightly` Docker tags (for example, `2027.1.1-nightly`), using that same
original UTC run date on retries. Existing images and tags are not deleted, and
no retention or cleanup policy is changed.

Desktop and mobile release builds derive their versions from the release tag.
Android keeps the full version name. iOS uses the numeric date.
Standalone mobile branch builds retain their explicit pubspec version. Release
chart packages are stamped from the release tag. Chart-only releases select an
existing immutable image via the `app_version` dispatch input (or an explicit
Chart.yaml appVersion for chart-tag pushes). The checked-in chart uses development
defaults. No version write-back commits or channel-state files are needed.

## Releasing

1. Generate the alpha release tag with `tag="v$(date -u +%Y.%-m.%-d)-alpha"`.
   Replace `-alpha` with `-rc.N` for a release candidate or omit it for stable.
2. Push only that canonical tag at the intended release commit. Reuse it on retries,
   even after midnight. No source date edit or legacy alias bump is needed.
3. Verify the versioned Docker image, the canonical Helm package, and the single
   GitHub Release with its mobile and desktop assets. All artifacts must identify
   the selected canonical version and commit.

## Release channels

| Tag suffix | Floating Docker tag | Render deployment | GitHub prerelease |
| --- | --- | --- | --- |
| `-alpha` | `latest` | Demo | Yes |
| `-rc.N` | None | Demo | Yes |
| None | `stable` | Stable | No |

The workflow uses the tag to select the deployment and prerelease status.
A release candidate publishes only its versioned image. Companion's separate
`publish-ECR.yml` workflow builds images for `v*` tags and updates the `sure`
image tag in the Companion staging deployment.

## Historical compatibility aliases

Companion publishes canonical CalVer releases without creating legacy Git,
Docker or Helm aliases. The `publish.yml` workflow ignores legacy `v0.*` tag
pushes. Keep historical tags, images, chart packages and releases for pinned
installations and rollback. Rails continues accepting legacy release versions
in release-highlight history.
