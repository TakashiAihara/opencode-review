#!/usr/bin/env bash
# Runs the "Post the review" step of review.yml against a fake gh and checks what it would post.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

yq '.jobs.review.steps[] | select(.name == "Post the review") | .run' "$root/.github/workflows/review.yml" > "$work/step.sh"
[ "$(cat "$work/step.sh")" != null ] && [ -s "$work/step.sh" ] || { echo "no 'Post the review' step in review.yml"; exit 1; }

mkdir "$work/bin"
cat > "$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
# Records each call with its argument boundaries, keeps what a POST sends, and answers a GET
# from existing.json through the caller's own --jq.
{ printf '%s\t' "$@"; printf '\n'; } >> "$FAKE/calls"
method=GET input= filter= args="$*"
while [ $# -gt 0 ]; do
  case "$1" in
    -X|--method) method=$2; shift 2 ;;
    --input) input=$2; shift 2 ;;
    --jq|-q) filter=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [ "$method" = POST ]; then
  n=$(($(cat "$FAKE/posts") + 1)); echo "$n" > "$FAKE/posts"
  if [ -z "$input" ] || [ "$input" = - ]; then cat > "$FAKE/payload.$n.json"; else cp "$input" "$FAKE/payload.$n.json"; fi
  rc=$(sed -n "${n}p" "$FAKE/post_rc")
  exit "${rc:-0}"
fi
case "$args" in *pulls/7/reviews*) src="$FAKE/reviews.json" ;; *) src="$FAKE/existing.json" ;; esac
if [ -n "$filter" ]; then jq -r "$filter" "$src"; else cat "$src"; fi
EOF
chmod +x "$work/bin/gh"

# Line 2 of src/a.txt is an added line that reads like a file header; lines 5-10 sit between
# the hunks, and gone.txt has no line on the new side.
cat > "$work/pr.diff" <<'EOF'
diff --git a/src/a.txt b/src/a.txt
index 1111111..2222222 100644
--- a/src/a.txt
+++ b/src/a.txt
@@ -1,3 +1,4 @@
 one
+++ b/src/trap.txt
 two
 three
@@ -10,3 +11,3 @@
-old ten
 ten
+eleven
 twelve
diff --git a/gone.txt b/gone.txt
deleted file mode 100644
--- a/gone.txt
+++ /dev/null
@@ -1,2 +0,0 @@
-x
-y
EOF

fails=0
ok() { echo "ok - $1"; }
ng() { echo "NOT OK - $1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else ng "$1"; fi; }

# run_step <reply text> [existing review comments as JSON] [exit code of each POST, one per line]
#          [existing reviews as JSON]
run_step() {
  export FAKE="$work/fake"
  rm -rf "$FAKE"; mkdir "$FAKE"
  echo 0 > "$FAKE/posts"; : > "$FAKE/calls"
  printf '%s' "$1" > "$work/reply.txt"
  printf '%s' "${2:-[]}" > "$FAKE/existing.json"
  printf '%s' "${3:-}" > "$FAKE/post_rc"
  printf '%s' "${4:-[]}" > "$FAKE/reviews.json"
  : > "$work/summary.md"
  rc=0
  PATH="$work/bin:$PATH" GH_TOKEN=t REPO=o/r PR=7 HEAD_SHA=abc123def MODEL=prov/model-x \
    REPLY="$work/reply.txt" DIFF="$work/pr.diff" GITHUB_STEP_SUMMARY="$work/summary.md" \
    bash -eo pipefail "$work/step.sh" > "$work/step.out" 2>&1 || rc=$?
  posts=$(cat "$FAKE/posts")
}
payload() { jq -e "$2" "$FAKE/payload.$1.json" > /dev/null; }

existing='[{"path":"src/a.txt","line":2,"body":"old <!-- opencode-review prov/model-x -->"},
  {"path":"src/a.txt","line":13,"body":"from another model <!-- opencode-review other/model -->"},
  {"path":"src/a.txt","line":4,"body":"outdated <!-- opencode-review prov/model-x -->","position":null},
  {"path":"src/a.txt","line":null,"body":"outdated <!-- opencode-review prov/model-x -->"}]'

run_step 'ここまで見ました。
```json
{"findings": [
  {"path": "src/a.txt", "line": 13, "body": "B13 body"},
  {"path": "src/a.txt", "line": 7, "body": "B7 body"},
  {"path": "src/a.txt", "line": 14, "body": "B14 body"},
  {"path": "gone.txt", "line": 1, "body": "BGONE body"},
  {"path": "src/a.txt", "line": 2, "body": "B2 body"}
]}
```' "$existing"
check "findings: exits 0" '[ "$rc" = 0 ]'
check "findings: one review posted" '[ "$posts" = 1 ]'
check "findings: existing comments are read from the PR" 'grep -q "repos/o/r/pulls/7/comments" "$FAKE/calls"'
check "findings: the review goes to the PR" 'grep -q "repos/o/r/pulls/7/reviews" "$FAKE/calls"'
check "findings: review is a comment on the event head" 'payload 1 ".commit_id == \"abc123def\" and .event == \"COMMENT\""'
check "findings: the one line in the diff becomes the one inline comment" \
  'payload 1 "(.comments | length) == 1 and .comments[0].path == \"src/a.txt\" and .comments[0].line == 13 and .comments[0].side == \"RIGHT\""'
check "findings: the inline comment carries the finding and the marker" \
  'payload 1 ".comments[0].body | contains(\"B13 body\") and contains(\"<!-- opencode-review prov/model-x -->\")"'
check "findings: the review body carries the marker" 'payload 1 ".body | contains(\"<!-- opencode-review prov/model-x -->\")"'
check "findings: a line between hunks goes to the review body with its place" \
  'payload 1 ".body | contains(\"B7 body\") and contains(\"src/a.txt\") and contains(\"7\")"'
check "findings: a deleted file goes to the review body" 'payload 1 ".body | contains(\"BGONE body\")"'
check "findings: a removed line does not move the numbering" 'payload 1 ".body | contains(\"B14 body\")"'
check "findings: the body names the model" 'payload 1 ".body | contains(\"prov/model-x\")"'
check "findings: a line this reviewer already commented on is dropped" '! grep -q "B2 body" "$FAKE/payload.1.json"'
check "findings: the summary has the head, the model and the counts" \
  'grep -qx "abc123d prov/model-x 行コメント 1 件 / diff の外 3 件 / 既出で省略 1 件" "$work/summary.md"'

run_step '{"findings": [
  {"path": "src/a.txt", "line": 7, "body": "B7 body"},
  {"path": "gone.txt", "line": 1, "body": "BGONE body"}
]}' '[]' '' '[{"body":"`prov/model-x` のレビュー\n\ndiff の外の行への指摘:\n- `src/a.txt:7` earlier\n\n<!-- opencode-review prov/model-x -->"},
  {"body":"- `gone.txt:1` earlier\n\n<!-- opencode-review other/model -->"},
  {"body":null}]'
check "earlier body: a finding an earlier review of this model listed is dropped" '[ "$posts" = 1 ] && ! grep -q "B7 body" "$FAKE/payload.1.json"'
check "earlier body: a finding only another model listed is kept" 'payload 1 ".body | contains(\"BGONE body\")"'

run_step '{"findings": [{"path": "src/a.txt", "line": 4, "body": "B4 body"}]}' "$existing"
check "outdated: an outdated comment on the line does not drop the finding" \
  '[ "$posts" = 1 ] && payload 1 "(.comments | length) == 1 and .comments[0].line == 4"'

run_step '{"findings": [{"path": "src/a.txt", "line": 2, "body": "B2 body"}]}' "$existing"
check "all repeated: exits 0 and posts nothing" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'

run_step '指摘はありません。
{"findings": []}'
check "no findings: exits 0 and posts nothing" '[ "$rc" = 0 ] && [ "$posts" = 0 ]'
check "no findings: the summary says so" 'grep -q "指摘なし" "$work/summary.md"'

run_step ''
check "empty reply: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'

run_step '{}'
check "no findings key: fails instead of reporting no findings" '[ "$rc" != 0 ] && ! grep -q "指摘なし" "$work/summary.md"'

run_step 'レビュー本文です {壊れた JSON'
check "unparsable: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'
check "unparsable: the reply is in the log" 'grep -q "レビュー本文です {壊れた JSON" "$work/step.out"'

run_step '{"findings": [{"path": "src/a.txt", "line": "13", "body": "BSTR body"}]}'
check "wrong shape: fails and posts nothing" '[ "$rc" != 0 ] && [ "$posts" = 0 ]'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' $'1\n0'
check "refused inline: exits 0 after a second post" '[ "$rc" = 0 ] && [ "$posts" = 2 ]'
check "refused inline: the second post has the finding in the body and no inline comment" \
  'payload 2 "(.body | contains(\"B13 body\")) and ((.comments // []) | length) == 0"'

run_step '{"findings": [{"path": "src/a.txt", "line": 13, "body": "B13 body"}]}' '[]' $'1\n1'
check "refused twice: fails" '[ "$rc" != 0 ] && [ "$posts" = 2 ]'

[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"
