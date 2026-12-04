#!/usr/bin/env bash
set -euo pipefail

BUILD_DIR="${BUILD_DIR:-build/site}"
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

# 2. Dynamically map .adoc files (and partials/symlinks) to compiled HTML
# Track HTML path -> source .adoc path so we can pinpoint .adoc line numbers later
declare -A HTML_TO_ADOC=()

resolve_antora_html() {
  local adoc_path="$1"
  local orig_adoc="$2"

  # Walk up to find the nearest antora.yml to read component name & version
  local dir
  dir=$(dirname "$adoc_path")
  local antora_yml=""
  while [ "$dir" != "." ] && [ "$dir" != "/" ]; do
    if [ -f "$dir/antora.yml" ]; then
      antora_yml="$dir/antora.yml"
      break
    fi
    dir=$(dirname "$dir")
  done

  if [ -n "$antora_yml" ] && [[ "$adoc_path" =~ /modules/([^/]+)/pages/(.+)\.adoc$ ]]; then
    local module="${BASH_REMATCH[1]}"
    local slug="${BASH_REMATCH[2]}"
    local comp_name comp_ver
    comp_name=$(awk -F': *' '/^name:/{gsub(/["'\'']/, "", $2); print $2}' "$antora_yml")
    comp_ver=$(awk -F': *' '/^version:/{gsub(/["'\'']/, "", $2); print $2}' "$antora_yml")

    # Antora omits component dir when name is ROOT, and module dir when module is ROOT
    local url_parts=("$BUILD_DIR")
    [ -n "$comp_name" ] && [ "$comp_name" != "ROOT" ] && url_parts+=("$comp_name")
    [ -n "$comp_ver" ] && [ "$comp_ver" != "master" ] && [ "$comp_ver" != "~" ] && url_parts+=("$comp_ver")
    [ "$module" != "ROOT" ] && url_parts+=("$module")
    url_parts+=("${slug}.html")

    local candidate
    candidate=$(IFS=/; echo "${url_parts[*]}")
    if [ -f "$candidate" ]; then
      HTML_TO_ADOC["$candidate"]="$orig_adoc"
    fi
  fi
}

for adoc in "${CHANGED_ADOCS[@]}"; do
  resolve_antora_html "$adoc" "$adoc"

  # If this is a partial, find parent pages that include:: it
  if [[ "$adoc" =~ /partials/(.+\.adoc)$ ]]; then
    partial_name="${BASH_REMATCH[1]}"
    while IFS= read -r parent_page; do
      resolve_antora_html "$parent_page" "$adoc"
    done < <(grep -rl "include::.*${partial_name}" docs versions community-docs 2>/dev/null || true)
  fi

  # Also check symlinks pointing to this file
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
    echo "Modified AsciiDoc files did not map to rendered HTML pages:"
    for f in "${CHANGED_ADOCS[@]}"; do echo "- \`$f\`"; done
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
    # Extract image filename from <img src="_images/foo.png" ...>
    if [[ "$html_ctx" =~ src=\"([^\"]+)\" ]]; then
      search_term=$(basename "${BASH_REMATCH[1]}")
    fi
  elif [[ "$code" =~ \.(G141|H42)$ ]]; then
    # Strip HTML tags to get heading text (e.g., <h4 id="...">My Heading</h4> -> My Heading)
    search_term=$(echo "$html_ctx" | sed -E 's/<[^>]+>//g' | xargs)
  elif [[ "$code" =~ \.(H30|H33|G91|F84)$ ]]; then
    # Extract link text or href
    search_term=$(echo "$html_ctx" | sed -E 's/<[^>]+>//g' | xargs)
  elif [[ "$code" =~ \.(H51|H39|H63)$ ]]; then
    # Tables start with |=== in AsciiDoc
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

      # Locate exact .adoc line number and original line text
      loc=$(find_adoc_location "$adoc_file" "$code" "$ctx")
      line_num="${loc%%:*}"
      orig_line="${loc#*:}"

      location_label="File: \`${adoc_file}\`"
      if [ -n "$line_num" ] && [ "$line_num" != "$loc" ]; then
        location_label="\`${adoc_file}\` (**line ${line_num}**)"
      fi

      # Build tailored explanation + concrete AsciiDoc before/after example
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
        # Indent fenced code blocks under the list item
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