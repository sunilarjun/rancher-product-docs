#!/usr/bin/env bash
set -euo pipefail

BUILD_DIR="${BUILD_DIR:-build/site}"
REPORT_FILE="a11y-report.md"
CHROME_CFG=$(mktemp /tmp/pa11y-chrome.XXXXXX.json)
trap 'rm -f "$CHROME_CFG"' EXIT

# Puppeteer sandbox config required on GitHub-hosted Ubuntu runners
cat << 'EOF' > "$CHROME_CFG"
{
  "chromeLaunchConfig": {
    "args": ["--no-sandbox", "--disable-setuid-sandbox"]
  }
}
EOF

# 1. Get changed .adoc files in the PR
mapfile -t CHANGED_ADOCS < <(
  git diff --name-only --diff-filter=AMR "$BASE_SHA" "$HEAD_SHA" -- '*.adoc'
)

if [ ${#CHANGED_ADOCS[@]} -eq 0 ]; then
  echo "No AsciiDoc pages modified."
  cat << 'EOF' > "$REPORT_FILE"
### Accessibility Check
No AsciiDoc pages were modified in this pull request.
EOF
  exit 0
fi

# 2. Map .adoc paths (plus any symlinks pointing to them) to compiled Antora HTML
declare -A TARGET_HTML=()

map_adoc_to_html() {
  local adoc_path="$1"
  if [[ "$adoc_path" =~ ^versions/([^/]+)/modules/([^/]+)/pages/(.+)\.adoc$ ]]; then
    local version="${BASH_REMATCH[1]}"
    local lang="${BASH_REMATCH[2]}"
    local slug="${BASH_REMATCH[3]}"
    local candidate="${BUILD_DIR}/rancher/${version}/${lang}/${slug}.html"
    if [ -f "$candidate" ]; then
      TARGET_HTML["$candidate"]=1
    fi
  fi
}

for adoc in "${CHANGED_ADOCS[@]}"; do
  map_adoc_to_html "$adoc"

  # Resolve symlinks in versions/ (e.g., when a shared file in community-docs/ is edited)
  if [ -d "versions" ]; then
    abs_target=$(realpath "$adoc" 2>/dev/null || true)
    if [ -n "$abs_target" ]; then
      while IFS= read -r symlink; do
        if [ "$(realpath "$symlink" 2>/dev/null || true)" = "$abs_target" ]; then
          map_adoc_to_html "$symlink"
        fi
      done < <(find versions -type l -name '*.adoc')
    fi
  fi
done

if [ ${#TARGET_HTML[@]} -eq 0 ]; then
  cat << 'EOF' > "$REPORT_FILE"
### Accessibility Check
Modified AsciiDoc files did not map to rendered HTML pages (for example, partials or unreferenced files).
EOF
  exit 0
fi

# 3. Run Pa11y CLI on each compiled HTML page and format results with jq
FOUND_ISSUES=0
BODY=""

for html_path in "${!TARGET_HTML[@]}"; do
  rel_path="${html_path#"${BUILD_DIR}"/}"

  # Pa11y exits non-zero when errors/warnings are found; capture JSON stdout safely
  raw_json=$(npx pa11y "file://$(realpath "$html_path")" \
    --standard WCAG2AA \
    --include-warnings \
    --root-element "article.doc" \
    --config "$CHROME_CFG" \
    --reporter json 2>/dev/null || true)

  issue_count=$(echo "$raw_json" | jq 'if type == "array" then length else 0 end')

  if [ "$issue_count" -gt 0 ]; then
    FOUND_ISSUES=1
    formatted_items=$(echo "$raw_json" | jq -r '
      def remediation($code; $msg; $sel):
        if ($code | test("\\.H37$")) then
          { cat: "Images", summary: "Image is missing alternative text (`alt` attribute).", fix: "Add descriptive text inside brackets: `image::diagram.png[Architecture diagram]` (or `image::icon.png[\"\",role=\"presentation\"]` if decorative)." }
        elif ($code | test("\\.H67$")) then
          { cat: "Images", summary: "Decorative image lacks explicit presentation role.", fix: "Use `image::divider.png[\"\",role=\"presentation\"]` or add descriptive alt text." }
        elif ($code | test("\\.G141$")) then
          { cat: "Headings", summary: "Heading levels are skipped (e.g., `==` jumping to `====`).", fix: "Keep heading levels sequential (`==` -> `===` -> `====`), or use a discrete block title (`.Subheading`) for bold text." }
        elif ($code | test("\\.H42$")) then
          { cat: "Headings", summary: "Bold paragraph text used instead of a semantic heading.", fix: "Replace standalone `*Title*` paragraphs with AsciiDoc section headers (`=== Title`)." }
        elif ($code | test("\\.H51$")) then
          { cat: "Tables", summary: "Data table is missing header cells (`<th>`).", fix: "Add `[%header]` above the table block so the first row renders as `<thead><th>`." }
        elif ($code | test("\\.H39$")) then
          { cat: "Tables", summary: "Table lacks a caption describing its purpose.", fix: "Add a block title directly above the table delimiter (e.g., `.Supported Versions`)." }
        elif ($code | test("\\.H30$")) then
          { cat: "Links", summary: "Link has no discernible text.", fix: "Provide visible link text inside brackets: `https://example.com[Rancher Docs]`." }
        elif ($code | test("\\.(H33|G91|F84)$")) then
          { cat: "Links", summary: "Ambiguous link text (such as \"here\" or a raw URL).", fix: "Replace generic text with descriptive labels: `https://rancher.com[Rancher Architecture Overview]`." }
        elif ($code | test("\\.H49$")) then
          { cat: "Formatting", summary: "Deprecated presentational HTML tag detected.", fix: "Replace raw HTML passthroughs with semantic AsciiDoc formatting (`*bold*`, `_italic_`)." }
        elif ($code | test("\\.G18$")) then
          { cat: "Contrast", summary: "Insufficient text-to-background color contrast (below 4.5:1).", fix: "Remove custom inline color roles and rely on default Antora theme styles." }
        else
          { cat: "General", summary: $msg, fix: ("Inspect selector `" + $sel + "` in the corresponding AsciiDoc source block.") }
        end;

      .[] |
      (if .type == "error" then "Error" else "Suggestion" end) as $badge |
      remediation(.code; .message; .selector) as $rem |
      (.context | gsub("\\s+"; " ") | .[0:120]) as $snippet |
      "- **[\($badge)] \($rem.cat):** \($rem.summary)\n  - **AsciiDoc Fix:** \($rem.fix)\n  - **Rendered HTML:** `\($snippet)`"
    ')

    BODY+="#### \`${rel_path}\`"$'\n\n'"${formatted_items}"$'\n\n'
  fi
done

if [ "$FOUND_ISSUES" -eq 0 ]; then
  cat << 'EOF' > "$REPORT_FILE"
### Accessibility Check
No accessibility errors or warnings found in modified pages.
EOF
else
  {
    echo "### Accessibility Recommendations (Pa11y - WCAG 2.1 AA)"
    echo ""
    echo "The following accessibility improvements were detected in the compiled AsciiDoc pages:"
    echo ""
    printf "%s" "$BODY"
  } > "$REPORT_FILE"
fi