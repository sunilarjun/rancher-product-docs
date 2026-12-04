#!/usr/bin/env bash
set -euo pipefail

# Auto-detect Antora output directory if BUILD_DIR doesn't exist
if [ ! -d "${BUILD_DIR:-build/site-product-local}" ]; then
  for candidate_dir in build/site-product-local build/docs public _site; do
    if [ -d "$candidate_dir" ]; then
      BUILD_DIR="$candidate_dir"
      break
    fi
  done
fi
BUILD_DIR="${BUILD_DIR:-build/site-product-local}"

REPORT_FILE="a11y-report.md"
CHROME_CFG=$(mktemp /tmp/pa11y-chrome.XXXXXX.json)
trap 'rm -f "$CHROME_CFG"' EXIT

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
  echo -e "### Accessibility Check\nNo AsciiDoc pages were modified in this pull request." > "$REPORT_FILE"
  exit 0
fi

# 2. Match modified .adoc pages directly to compiled .html files in $BUILD_DIR
declare -A HTML_TO_ADOC=()

resolve_antora_html() {
  local adoc_path="$1"
  local orig_adoc="$2"

  # Extract module + page slug: e.g. versions/v2.16/modules/en/pages/foo/bar.adoc -> en/foo/bar.html
  if [[ "$adoc_path" =~ /modules/([^/]+)/pages/(.+)\.adoc$ ]]; then
    local module="${BASH_REMATCH[1]}"
    local slug="${BASH_REMATCH[2]}"
    local ver_hint=""
    if [[ "$adoc_path" =~ versions/([^/]+)/ ]]; then
      ver_hint="${BASH_REMATCH[1]}"
    fi

    local suffix
    if [ "$module" = "ROOT" ]; then
      suffix="${slug}.html"
    else
      suffix="${module}/${slug}.html"
    fi

    # Prefer matching version path if present, otherwise match any compiled version (e.g., 'latest')
    local matched_html=""
    if [ -n "$ver_hint" ]; then
      matched_html=$(find "$BUILD_DIR" -type f -path "*/${ver_hint}/*/${suffix}" -o -path "*/${ver_hint}/${suffix}" 2>/dev/null | head -n 1 || true)
    fi
    if [ -z "$matched_html" ]; then
      matched_html=$(find "$BUILD_DIR" -type f -path "*/${suffix}" 2>/dev/null | head -n 1 || true)
    fi

    if [ -n "$matched_html" ] && [ -f "$matched_html" ]; then
      HTML_TO_ADOC["$matched_html"]="$orig_adoc"
    fi
  fi
}

for adoc in "${CHANGED_ADOCS[@]}"; do
  resolve_antora_html "$adoc" "$adoc"

  # Trace partials included in parent pages
  if [[ "$adoc" =~ /partials/(.+\.adoc)$ ]]; then
    partial_name="${BASH_REMATCH[1]}"
    while IFS= read -r parent_page; do
      resolve_antora_html "$parent_page" "$adoc"
    done < <(grep -rl "include::.*${partial_name}" docs versions community-docs 2>/dev/null || true)
  fi

  # Trace symlinks pointing to this file
  abs_target=$(realpath "$adoc" 2>/dev/null || true)
  if [ -n "$abs_target" ]; then
    while IFS= read -r symlink; do
      if [ "$(realpath "$symlink" 2>/dev/null || true)" = "$abs_target" ]; then
        resolve_antora_html "$symlink" "$adoc"
      fi
    done < <(find . -maxdepth 5 -type l -name '*.adoc' 2>/dev/null)
  fi
done

if [ ${#HTML_TO_ADOC[@]} -eq 0 ]; then
  {
    echo "### Accessibility Check"
    echo "Modified AsciiDoc files did not map to rendered HTML pages in \`${BUILD_DIR}\`:"
    for f in "${CHANGED_ADOCS[@]}"; do echo "- \`$f\`"; done
    echo ""
    echo "> **Tip:** Verify that the version folder in the file path is enabled in \`playbook-product-local.yml\`."
  } > "$REPORT_FILE"
  exit 0
fi

# 3. Helper: Find the exact line number and source line in the .adoc file
find_adoc_location() {
  local adoc_file="$1"
  local code="$2"
  local html_ctx="$3"
  local search_term=""

  if [[ "$code" =~ \.H37$ ]] || [[ "$code" =~ \.H67$ ]]; then
    if [[ "$html_ctx" =~ src=\"([^\"]+)\" ]]; then
      search_term=$(basename "${BASH_REMATCH[1]}")
    fi
  elif [[ "$code" =~ \.(G141|H42)$ ]]; then
    search_term=$(echo "$html_ctx" | sed -E 's/<[^>]+>//g' | xargs)
  elif [[ "$code" =~ \.(H30|H33|G91|F84)$ ]]; then
    search_term=$(echo "$html_ctx" | sed -E 's/<[^>]+>//g' | xargs)
  elif [[ "$code" =~ \.(H51|H39|H63)$ ]]; then
    search_term="|==="
  fi

  if [ -n "$search_term" ] && [ -f "$adoc_file" ]; then
    grep -nF "$search_term" "$adoc_file" | head -n 1 || true
  fi
}

# 4. Run Pa11y and build line-specific report
FOUND_ISSUES=0
BODY=""

for html_path in "${!HTML_TO_ADOC[@]}"; do
  adoc_file="${HTML_TO_ADOC[$html_path]}"
  rel_html="${html_path#"${BUILD_DIR}"/}"

  raw_json=$(npx pa11y "file://$(realpath "$html_path")" \
    --standard WCAG2AA \
    --include-warnings \
    --root-element "article.doc" \
    --config "$CHROME_CFG" \
    --reporter json 2>/dev/null || true)

  issue_count=$(echo "$raw_json" | jq 'if type == "array" then length else 0 end')

  if [ "$issue_count" -gt 0 ]; then
    FOUND_ISSUES=1
    count=$(echo "$raw_json" | jq 'length')

    BODY+="#### \`${adoc_file}\` (compiled to \`${rel_html}\`)"$'\n\n'

    for ((i=0; i<count; i++)); do
      issue_type=$(echo "$raw_json" | jq -r ".[$i].type")
      code=$(echo "$raw_json" | jq -r ".[$i].code")
      msg=$(echo "$raw_json" | jq -r ".[$i].message")
      ctx=$(echo "$raw_json" | jq -r ".[$i].context" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g')

      badge="Suggestion"
      [ "$issue_type" = "error" ] && badge="Error"

      loc=$(find_adoc_location "$adoc_file" "$code" "$ctx")
      line_num="${loc%%:*}"
      orig_line="${loc#*:}"

      location_label="File: \`${adoc_file}\`"
      if [ -n "$line_num" ] && [ "$line_num" != "$loc" ]; then
        location_label="\`${adoc_file}\` (**line ${line_num}**)"
      fi

      summary="$msg"
      example_block=""

      if [[ "$code" =~ \.H37$ ]]; then
        summary="Image is missing descriptive \`alt\` text."
        img_target=$(echo "$orig_line" | sed -nE 's/.*(image::?[^[]+)\[.*/\1/p')
        img_target="${img_target:-image::diagram.png}"
        example_block=$'**Current AsciiDoc (line '"${line_num:-?}"$'):**\n```asciidoc\n'"${orig_line:-image::diagram.png[]}"$'\n```\n**Suggested Update:**\n```asciidoc\n'"${img_target}"$'[Descriptive alt text explaining the diagram]\n```'

      elif [[ "$code" =~ \.G141$ ]]; then
        summary="Heading level skipped (headings must descend sequentially, e.g., \`==\` to \`===\`)."
        fixed_heading=$(echo "$orig_line" | sed -E 's/^====+/===/')
        example_block=$'**Current AsciiDoc (line '"${line_num:-?}"$'):**\n```asciidoc\n'"${orig_line:-==== Subheading}"$'\n```\n**Suggested Update:**\n```asciidoc\n'"${fixed_heading:-=== Subheading}"$'\n```'

      elif [[ "$code" =~ \.H51$ ]]; then
        summary="Table is missing header cells (\`<th>\`). Add \`[%header]\` above \`|===\`."
        example_block=$'**Current AsciiDoc (line '"${line_num:-?}"$'):**\n```asciidoc\n[cols="1,1"]\n|===\n| Column A | Column B\n```\n**Suggested Update:**\n```asciidoc\n[%header,cols="1,1"]\n|===\n| Column A | Column B\n```'

      elif [[ "$code" =~ \.(H33|G91|F84)$ ]]; then
        summary="Ambiguous link label (avoid \"here\" or raw URLs)."
        example_block=$'**Current AsciiDoc (line '"${line_num:-?}"$'):**\n```asciidoc\n'"${orig_line:-See [https://rancher.com](https://rancher.com)[here]}"$'\n```\n**Suggested Update:**\n```asciidoc\nSee the [https://rancher.com](https://rancher.com)[Rancher Documentation Overview]\n```'
      fi

      BODY+="- **[${badge}]** ${summary} (${location_label})"$'\n'
      if [ -n "$example_block" ]; then
        indented=$(echo "$example_block" | sed 's/^/  /')
        BODY+="${indented}"$'\n\n'
      else
        BODY+="  - **Rendered HTML:** \`${ctx:0:120}\`"$'\n\n'
      fi
    done
  fi
done

if [ "$FOUND_ISSUES" -eq 0 ]; then
  echo -e "### Accessibility Check\nNo accessibility errors or warnings found in modified pages." > "$REPORT_FILE"
else
  {
    echo "### Accessibility Recommendations (Pa11y - WCAG 2.1 AA)"
    echo ""
    printf "%s" "$BODY"
  } > "$REPORT_FILE"
fi