#!/usr/bin/env bash
# Needs mikefarah yq v4 (preinstalled on GitHub runners), not the Python yq.
# Completes a bot PR that bumped the JOSM git tag (NNNNN-tested) and commit:
# pins the Ivy jar JOSM asks for, regenerates the offline Maven sources and
# rewrites REVISION.XML.
set -euo pipefail

: "${GENERATOR_REPO:?}"
: "${GENERATOR_SHA:?}"
MANIFEST="${MANIFEST:-org.openstreetmap.josm.yaml}"
ROOT="$(pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 1. Tag and commit pinned by the bot versus REVISION.XML
JOSM_SRC='.modules[] | select(.name == "josm") | .sources[] | select(tag == "!!map") | select(.type == "git")'
TAG="$(yq "$JOSM_SRC | .tag" "$MANIFEST")"
COMMIT="$(yq "$JOSM_SRC | .commit" "$MANIFEST")"
[[ "$TAG" =~ ^([0-9]+)-tested$ ]] || { echo "Cannot read revision from tag '${TAG}' in $MANIFEST" >&2; exit 1; }
REV="${BASH_REMATCH[1]}"
[[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || { echo "Cannot read commit from $MANIFEST" >&2; exit 1; }
CURRENT="$(sed -nE 's#.*<commit revision="([0-9]+)".*#\1#p' REVISION.XML)"
if [[ "$REV" == "$CURRENT" ]]; then
  echo "Already at r${REV}"
  exit 0
fi

# 2. The tag must point at the pinned commit
git clone --quiet --filter=blob:none --no-checkout "$(yq "$JOSM_SRC | .url" "$MANIFEST")" "$WORK/josm"
TAGGED="$(git -C "$WORK/josm" rev-parse "refs/tags/${TAG}^{commit}")"
[[ "$TAGGED" == "$COMMIT" ]] || { echo "Tag ${TAG} is ${TAGGED}, the manifest pins ${COMMIT}" >&2; exit 1; }
COMMIT_DATE="$(git -C "$WORK/josm" log -1 --format=%ai "$COMMIT")"
git -C "$WORK/josm" checkout --quiet "$COMMIT"

# 3. Generator at the pinned commit
git clone --quiet "$GENERATOR_REPO" "$WORK/generator"
git -C "$WORK/generator" checkout --quiet "$GENERATOR_SHA"

# 4. Build on the runner with a fresh Ivy home
(cd "$WORK/josm" && ant -Divy.default.ivy.user.dir="$WORK/ivy-home" -DnoErrorProne=true clean dist)

# 5. Generate the offline sources
python3 "$WORK/generator/maven/flatpak-maven-generator.py" --from ivy "$WORK/ivy-home/cache" \
  --verify --dest-prefix offline-repo --output "$ROOT/generated-maven-sources.json"

# 5b. Ivy jar: JOSM's build.xml defines the version, the manifest pins URL and sha256.
# The build above already downloaded the jar, so hash that one.
IVY_VER="$(sed -nE 's#.*<property name="ivy\.version" value="([^"]+)".*#\1#p' "$WORK/josm/build.xml" | head -n1)"
IVY_JAR="$WORK/josm/tools/ivy/ivy-${IVY_VER}.jar"
[[ -n "$IVY_VER" && -f "$IVY_JAR" ]] || { echo "Cannot find the Ivy jar for version '${IVY_VER}'" >&2; exit 1; }
IVY_SHA="$(sha256sum "$IVY_JAR" | cut -d' ' -f1)"
sed -i -E "s#(url: https://josm\.openstreetmap\.de/repository/public/org/apache/ivy/ivy/)[^/]+/ivy-[^/]+\.jar#\1${IVY_VER}/ivy-${IVY_VER}.jar#" "$MANIFEST"
sed -i -E "/\/ivy-[^/]*\.jar\$/{n;s/(sha256: )[0-9a-f]{64}/\1${IVY_SHA}/}" "$MANIFEST"
IVY_PINNED="$(yq '.modules[] | select(.name == "josm") | .sources[] | select(tag == "!!map") | select(.dest == "tools/ivy") | .url + " " + .sha256' "$MANIFEST")"
[[ "$IVY_PINNED" == *"/ivy-${IVY_VER}.jar ${IVY_SHA}" ]] || { echo "Failed to pin Ivy ${IVY_VER} in $MANIFEST" >&2; exit 1; }

# 6. Rewrite REVISION.XML
printf '<info><entry><commit revision="%s"><date>%s</date></commit></entry></info>\n' "$REV" "$COMMIT_DATE" > REVISION.XML

# 7. Commit and push to the PR branch
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add "$MANIFEST" generated-maven-sources.json REVISION.XML
if git diff --cached --quiet; then
  echo "Nothing to commit"
  exit 0
fi
git commit -m "Complete update to JOSM r${REV}"
git push origin "HEAD:$(git rev-parse --abbrev-ref HEAD)"
