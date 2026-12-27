#!/bin/bash
#
# Helper per il plugin emkcloud.wallpaper-manager.
# Scarica i dati dal repo emkcloud/omarchy-wallpapers e gestisce
# install/remove/set-default dei wallpaper nel tema Omarchy locale.
#
# La base CloudFront (un path versionato, es.
# https://content.emkcloud.com/wallpapers/1.3.1) viene letta da config.json:
# da lì si scarica `datasets/datasets.json`, che contiene già tutti gli URL
# assoluti versionati (cataloghi, preview, immagini). Nessun rebase: cambiare
# la base in config è sufficiente a passare a una nuova snapshot.

set -euo pipefail

# Pre-generate the native wallpaper picker's thumbnails for an install dir.
# `omarchy-theme-bg-switcher` builds every missing thumbnail before it opens,
# so a few hundred freshly-installed files make it crawl. Warm them with
# Omarchy's own CLI in a detached process: the action returns at once and the
# warm outlives the plugin (and the Esc that cancelled the install). The theme
# currently running is passed too, so the rows cache matches the one the picker
# will read. Silent no-op when the helper is unavailable (older/newer Omarchy).
WARM_THEME=""
warm_thumbnails() {
  local dir="${1:-}"
  [[ -n $dir && -d $dir ]] || return 0
  local current="$HOME/.local/state/omarchy/current/theme/backgrounds"
  if command -v omarchy-menu-images >/dev/null 2>&1; then
    setsid --fork omarchy-menu-images --cache-only "$current" "$dir" \
      </dev/null >/dev/null 2>&1 &
  elif command -v omarchy-theme-bg-cache >/dev/null 2>&1; then
    setsid --fork omarchy-theme-bg-cache </dev/null >/dev/null 2>&1 &
  fi
}

# When the UI cancels an operation (Esc), kill the in-flight downloads and
# clear the partial `.tmp` files they leave behind. `download_one` runs curl as
# a child of a background job, so we must kill the grandchildren too before the
# job shells go away.
cleanup_children() {
  local p k
  for p in $(jobs -p 2>/dev/null || true); do
    for k in $(pgrep -P "$p" 2>/dev/null || true); do
      kill "$k" 2>/dev/null || true
    done
    kill "$p" 2>/dev/null || true
  done
  sleep 0.2
  find "${DEST_BASE:-$HOME/.config/omarchy/backgrounds}" -name '*.tmp' -type f -delete 2>/dev/null || true
  if [[ -n ${CACHE_BASE:-} && -d ${CACHE_BASE:-} ]]; then
    find "$CACHE_BASE" -name '.tmp.*' -type f -delete 2>/dev/null || true
  fi
  # Warm the native picker's thumbnails for the files already on disk: an
  # install stopped at, say, 150/350 must still cache those 150.
  if [[ -n ${WARM_THEME:-} ]]; then
    warm_thumbnails "${DEST_BASE:-$HOME/.config/omarchy/backgrounds}/$WARM_THEME"
  fi
  exit 130
}
trap cleanup_children INT TERM

SCRIPT_DIR="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"
PLUGIN_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

CONFIG_FILE="$PLUGIN_ROOT/config/config.json"
DEFAULT_BASE="https://content.emkcloud.com/wallpapers/1.3.1"
DEFAULT_DATASETS="datasets"

BASE="$DEFAULT_BASE"
DATASETS_REL="$DEFAULT_DATASETS"
if [[ -f $CONFIG_FILE ]]; then
  cfg_base="$(jq -r '.base // empty' "$CONFIG_FILE" 2>/dev/null || true)"
  cfg_datasets="$(jq -r '.paths.datasets // empty' "$CONFIG_FILE" 2>/dev/null || true)"
  [[ -n $cfg_base ]] && BASE="${cfg_base%/}"
  [[ -n $cfg_datasets ]] && DATASETS_REL="$cfg_datasets"
fi

DATASETS_URL="$BASE/datasets/datasets.json"

# App cache, one directory per plugin id so the official and the developer
# installs never share files. The QML passes its manifest id via
# WALLPAPER_MANAGER_ID; a bare CLI run falls back to the official id.
WALLPAPER_MANAGER_ID="${WALLPAPER_MANAGER_ID:-emkcloud.wallpaper-manager}"
CACHE_BASE="${XDG_CACHE_HOME:-$HOME/.cache}/omarchy/$WALLPAPER_MANAGER_ID"

# Local cache of the versioned dataset. It must live OUTSIDE the plugin
# directory: the shell watches ~/.config/omarchy/plugins/ and hot-reloads a
# plugin whenever a file under it changes, so caching the datasets inside the
# plugin closed the overlay every time a catalog was fetched. Tagged with the
# base URL in `.base`, so changing `base` wipes and re-downloads.
# `paths.datasets` is relative to the cache base; an absolute value is honoured
# as-is.
if [[ $DATASETS_REL = /* ]]; then
  DATASETS_DIR="$DATASETS_REL"
else
  DATASETS_DIR="$CACHE_BASE/$DATASETS_REL"
fi
DATASETS_JSON="$DATASETS_DIR/datasets.json"
DATASETS_BASE_FILE="$DATASETS_DIR/.base"

# Concurrent downloads for install / random-install, set by the UI
# (Setup → Download → Parallel downloads). Clamped to 1-12, default 8.
PARALLEL_DOWNLOADS="${WALLPAPER_MANAGER_PARALLEL:-8}"
[[ $PARALLEL_DOWNLOADS =~ ^[0-9]+$ ]] || PARALLEL_DOWNLOADS=8
PARALLEL_DOWNLOADS=$(( PARALLEL_DOWNLOADS < 1 ? 1 : PARALLEL_DOWNLOADS > 12 ? 12 : PARALLEL_DOWNLOADS ))

# Cap on locally installed wallpaper files, enforced only by the bulk "install
# all" (no selectors). Set by the UI (Setup → Download → Max local files).
# Clamped to 1000-5000, default 2500.
MAX_LOCAL_FILES="${WALLPAPER_MANAGER_MAX_FILES:-2500}"
[[ $MAX_LOCAL_FILES =~ ^[0-9]+$ ]] || MAX_LOCAL_FILES=2500
MAX_LOCAL_FILES=$(( MAX_LOCAL_FILES < 1000 ? 1000 : MAX_LOCAL_FILES > 5000 ? 5000 : MAX_LOCAL_FILES ))

# Cap on the disk space used by installed wallpapers (Setup → Download → Max
# disk size). Counts only the local wallpaper files, not the disposable image
# cache. Clamped to 1-50 GB, default 3.
MAX_DISK_GB="${WALLPAPER_MANAGER_MAX_DISK_GB:-3}"
[[ $MAX_DISK_GB =~ ^[0-9]+$ ]] || MAX_DISK_GB=3
MAX_DISK_GB=$(( MAX_DISK_GB < 1 ? 1 : MAX_DISK_GB > 50 ? 50 : MAX_DISK_GB ))
MAX_DISK_BYTES=$(( MAX_DISK_GB * 1024 * 1024 * 1024 ))

DEST_BASE="$HOME/.config/omarchy/backgrounds"
STATE_BG="$HOME/.local/state/omarchy/current/background"
CONFIG_BG="$HOME/.config/omarchy/current/background"
THEME_BG_STATE_DIR="$HOME/.local/state/omarchy/theme-backgrounds"

# Rotation cursor, persisted per theme so automatic rotation resumes where it
# left off instead of restarting from the first wallpaper after switching
# Omarchy themes (Omarchy keeps a single global `current/background` link, so
# the old theme's position is lost on every switch). Kept next to the QML's
# `settings.json`, but in its own file: the QML owns that one.
ROTATION_STATE="$HOME/.config/omarchy/$WALLPAPER_MANAGER_ID/rotation.json"

usage() {
  cat >&2 <<EOF
Usage: $0 <command> [args...]
Commands:
  themes                            List themes as TSV (name,title,url,collections,count,preview,installed,palette,description,image,present)
  limits                            Current local usage as TSV (files, bytes)
  catalog <theme> <catalog-url>     Wallpapers of a theme as TSV
  install <theme> [selector...]     Install all wallpapers, or every one matching a selector
  install <theme> --collection <name>  Install one collection (caps apply, like install all)
  install <theme> --bulk <selector...>  Install explicit selectors with the caps applied
  random-install <theme> [count]    Install <count> (default 5) random wallpapers
  remove <theme> [selector...]      Remove all wallpapers, or every one matching a selector
  remove <theme> --collection <name>   Remove one collection
  set-default <theme> <filename> <url> [--installed-only]  Download if needed + make it the theme default (live only on the running theme; --installed-only: skip when the file is not already on disk)
  unset-default <theme> <filename>  Clear that theme's default (live only on the running theme)
  random-default <theme>            Make a random wallpaper of the theme its default (live only on the running theme)
  apply-theme <theme> [filename]    Switch Omarchy to <theme> and set its wallpaper
  rotate [--all] [--random]         Set the next wallpaper of the current theme (--all: include theme backgrounds; --random: shuffled, no repeats until every one is shown)
  resume <theme> [filename]         Re-apply the theme's last wallpaper without advancing (fallback: the stored default, if installed)
  image <url>                       Print the local cache path of an image, downloading it if missing
  prewarm <url>...                  Warm the image cache in the background (best-effort)
  download <url> <dest-dir>         Copy the original wallpaper into a folder, print the saved path
  remote-version                    Print the plugin version published on main
Source: $BASE
EOF
}

fetch() {
  curl -fsSL --max-time 60 "$@"
}

# Download $1 (URL) into $2, atomically (tmp + mv). Leaves no partial file.
download_file() {
  local url="$1" dest="$2" tmp
  is_remote_url "$url" || return 1
  mkdir -p "$(dirname -- "$dest")"
  tmp="$dest.tmp.$$"
  if fetch -o "$tmp" -- "$url"; then
    mv -- "$tmp" "$dest"
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Local path of a remote image, downloading it once. The cache key is the URL,
# which already carries the versioned base, so changing `base` invalidates the
# cache on its own. Prints the path on success, nothing on failure (the UI
# then falls back to the remote URL). `flock` keeps concurrent callers (detail
# + prefetch) from downloading the same image twice.
cmd_image() {
  local url="$1" key ext dest
  [[ -n $url ]] || return 1
  is_remote_url "$url" || return 1
  key="$(printf '%s' "$url" | md5sum | cut -d' ' -f 1)"
  ext="${url%%\?*}"
  ext="${ext##*.}"
  case "$ext" in
    webp | jpg | jpeg | png | gif | bmp | avif) ;;
    *) ext="img" ;;
  esac
  dest="$CACHE_BASE/$key.$ext"

  if [[ -s $dest ]]; then
    printf '%s\n' "$dest"
    return 0
  fi
  mkdir -p "$CACHE_BASE"
  (
    local tmp ok=1
    flock -w 60 9 || exit 1
    if [[ -s $dest ]]; then
      printf '%s\n' "$dest"
      exit 0
    fi
    tmp="$(mktemp "$CACHE_BASE/.tmp.XXXXXX")"
    if fetch -o "$tmp" -- "$url"; then
      mv -f -- "$tmp" "$dest"
      ok=0
    fi
    if [[ $ok -eq 0 ]]; then
      printf '%s\n' "$dest"
    else
      rm -f -- "$tmp"
    fi
    exit "$ok"
  ) 9>"$dest.lock"
}

# Best-effort parallel warm-up of the image cache. Prints one
# `url<TAB>local-path` line per image that is (or becomes) cached, so the UI can
# use the local file for the neighbours instead of re-fetching the remote URL.
cmd_prewarm() {
  (( $# > 0 )) || return 0
  local url
  for url in "$@"; do
    (
      local path
      path="$(cmd_image "$url" 2>/dev/null)" || exit 0
      [[ -n $path ]] && printf '%s\t%s\n' "$url" "$path"
    ) &
    while (( $(jobs -rp | wc -l) >= PARALLEL_DOWNLOADS )); do
      wait -n || true
    done
  done
  wait || true
}

# Copy the original wallpaper into a folder, keeping its file name and adding a
# numeric suffix instead of overwriting. Prints the saved path.
cmd_download() {
  local url="$1" dest_dir="$2"
  [[ -n $url && -n $dest_dir && -d $dest_dir ]] || return 1
  local src name base ext dest i=1
  src="$(cmd_image "$url" 2>/dev/null)" || return 1
  [[ -s $src ]] || return 1
  name="${url%%\?*}"
  name="${name##*/}"
  [[ -n $name ]] || name="wallpaper"
  base="${name%.*}"
  ext="${name##*.}"
  [[ "$base" == "$name" ]] && ext=""
  if [[ -n $ext ]]; then
    dest="$dest_dir/$name"
    while [[ -e $dest ]]; do
      dest="$dest_dir/$base-$i.$ext"
      i=$((i + 1))
    done
  else
    dest="$dest_dir/$name"
    while [[ -e $dest ]]; do
      dest="$dest_dir/$base-$i"
      i=$((i + 1))
    done
  fi
  cp -f -- "$src" "$dest" || return 1
  printf '%s\n' "$dest"
}

# Drop the cached dataset but keep the tracked `.gitkeep`.
invalidate_datasets() {
  [[ -d $DATASETS_DIR ]] || return 0
  find "$DATASETS_DIR" -mindepth 1 -maxdepth 1 ! -name '.gitkeep' -exec rm -rf -- {} +
}

# Warm every theme catalog once datasets.json is in place. Best effort: a
# failure here does not fail the caller, `ensure_catalog()` retries on demand.
prefetch_catalogs() {
  local theme remote path dest
  while IFS=$'\t' read -r theme remote path; do
    # A theme key from datasets.json becomes a directory under the cache, so it
    # follows the same bare-name rule as a catalogue filename.
    [[ -n $theme ]] || continue
    is_safe_filename "$theme" || continue
    dest="$DATASETS_DIR/$theme/catalog.json"
    [[ -s $dest ]] && continue
    [[ -n $remote ]] || remote="$BASE/${path#/}"
    download_file "$remote" "$dest" || echo "Warning: could not cache catalog '$theme'." >&2
  done < <(jq -r '
    .themes | to_entries[]
    | select(.value.kind == "theme")
    | [.key, (.value.catalog.url // ""), (.value.catalog.path // "")] | @tsv
  ' "$DATASETS_JSON")
  return 0
}

# Ensure the dataset for the configured base is cached. The first run downloads
# `datasets.json` and then warms every catalog; later runs reuse the cache until
# the `.base` marker no longer matches.
ensure_datasets() {
  if [[ -s $DATASETS_JSON && -f $DATASETS_BASE_FILE ]] \
    && [[ "$(cat -- "$DATASETS_BASE_FILE" 2>/dev/null || true)" == "$BASE" ]]; then
    return 0
  fi
  mkdir -p "$DATASETS_DIR"
  invalidate_datasets
  download_file "$DATASETS_URL" "$DATASETS_JSON" || return 1
  printf '%s\n' "$BASE" >"$DATASETS_BASE_FILE"
  prefetch_catalogs
}

# Ensure the catalog of one theme is cached. Normally the eager first-run
# prefetch already did it; this is the on-demand fallback.
ensure_catalog() {
  local theme="$1" remote dest
  ensure_datasets || return 1
  dest="$DATASETS_DIR/$theme/catalog.json"
  [[ -s $dest ]] && return 0
  remote="$(jq -r --arg t "$theme" '.themes[$t].catalog.url // empty' "$DATASETS_JSON" 2>/dev/null || true)"
  [[ -n $remote ]] || remote="$BASE/datasets/$theme/catalog.json"
  download_file "$remote" "$dest"
}

sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

theme_installed_in_omarchy() {
  local theme="$1"
  [[ -d "$HOME/.config/omarchy/themes/$theme" \
    || -d "${OMARCHY_PATH:-/usr/share/omarchy}/themes/$theme" ]]
}

# Wallpapers/default actions are read-only for a theme Omarchy does not have
# installed: refusing here keeps stale UI or direct CLI calls from writing files
# for a missing theme or changing the current theme's background.
require_installed_theme() {
  local theme="$1"
  theme_installed_in_omarchy "$theme" || {
    echo "Theme '$theme' is not installed in Omarchy. Install it first." >&2
    return 1
  }
}

# Case-insensitive exact match on id/name/code/filename, then substring on name.
# Uses bash's `${v,,}` instead of `printf | tr`: the catalogs have hundreds of
# rows and a subshell per field made install/remove spin for seconds.
wallpaper_matches() {
  local term="$1" id="$2" name="$3" code="$4" filename="$5"
  local needle="${term,,}" field
  for field in "$id" "$name" "$code" "$filename"; do
    [[ "${field,,}" == "$needle" ]] && return 0
  done
  [[ "${name,,}" == *"$needle"* ]] && return 0
  return 1
}

# Selectors of the current install/remove call, set from the extra arguments
# (the QML passes one exact filename per checked wallpaper). An empty array
# means "the whole theme".
SELECTORS=()
matches_any_selector() {
  local id="$1" name="$2" code="$3" filename="$4" s
  if (( ${#SELECTORS[@]} == 0 )); then return 0; fi
  for s in "${SELECTORS[@]}"; do
    wallpaper_matches "$s" "$id" "$name" "$code" "$filename" && return 0
  done
  return 1
}

# If the current background link dangles (its file was removed), fall back to
# the theme's own default background.
reset_dangling_background() {
  local link="" candidate f fallback="" dir rtheme
  for candidate in "$STATE_BG" "$CONFIG_BG"; do
    if [[ -L $candidate ]]; then link="$candidate"; break; fi
  done
  [[ -n $link ]] || return 0
  [[ -f "$(readlink -f "$link" 2>/dev/null || true)" ]] && return 0

  for dir in \
    "$HOME/.local/state/omarchy/current/theme/backgrounds" \
    "$HOME/.config/omarchy/current/theme/backgrounds"; do
    for f in "$dir"/*; do
      [[ -f $f ]] && { fallback="$f"; break; }
    done
    [[ -n $fallback ]] && break
  done
  [[ -n $fallback ]] || return 0
  omarchy-theme-bg-set "$fallback" >/dev/null 2>&1 || true
  # Keep the rotation cursor on what the fallback put up.
  rtheme="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null || true)"
  if [[ -n $rtheme ]]; then
    rotation_set --arg t "$rtheme" --arg f "$fallback" '.sequential[$t] = $f | .last[$t] = $f'
    write_theme_bg_state "$rtheme" "$fallback" || true
  fi
}

# Extensions a wallpaper file may carry. The collection is JSON-driven, so a
# wrong (or malicious) entry must not drop a non-image into the backgrounds
# folder; the sha256 still pins the content downstream.
ALLOWED_IMAGE_EXTS=(webp jpg jpeg png)

is_allowed_image() {
  local name="${1##*/}" ext
  ext="$(printf '%s' "${name##*.}" | tr '[:upper:]' '[:lower:]')"
  local allowed
  for allowed in "${ALLOWED_IMAGE_EXTS[@]}"; do
    [[ $ext == "$allowed" ]] && return 0
  done
  return 1
}

# A catalogue `filename` is appended to the theme's backgrounds folder, so it
# must be a bare name: no directory component, no `.`/`..`, no leading dash.
# The extension allowlist alone is not enough: a malicious catalogue could ship
# a name like `../../../../Pictures/photo.png` (still a valid image extension)
# and, during an ordinary bulk install, overwrite an unrelated user file outside
# the wallpaper folder.
is_safe_filename() {
  local name="$1"
  [[ -n $name ]] || return 1
  [[ $name != */* ]] || return 1
  [[ $name != . && $name != .. ]] || return 1
  [[ $name != -* ]] || return 1
  return 0
}

# A catalogue `size_bytes` is untrusted data that reaches Bash arithmetic as the
# bulk-install budget. Bash recursively evaluates a variable's value in
# arithmetic context, so a value such as `a[$(cmd)]` would run the command
# substitution as the desktop user. Only a plain non-negative integer may cross
# that boundary; anything else is coerced to 0, which is budget-neutral.
is_nonneg_int() {
  [[ $1 =~ ^[0-9]+$ ]]
}

# Catalogue and dataset URLs are untrusted too. Requiring an http(s) scheme
# stops a crafted value from being read as a curl option (a leading `-`) or as
# a local `file://` read; the downloaders still pass it as a positional URL.
is_remote_url() {
  [[ $1 == http://* || $1 == https://* ]]
}

# A theme is a directory name under DEST_BASE and comes from the same untrusted
# datasets, so it follows the same bare-name rule as a catalogue filename.
require_safe_theme() {
  local theme="$1"
  if ! is_safe_filename "$theme"; then
    echo "Refusing theme '$theme': unsafe name." >&2
    return 1
  fi
}

# Sync Omarchy 4.5's per-theme remembered background state file so
# `omarchy-theme-set` selects the plugin's wallpaper natively.
write_theme_bg_state() {
  local theme="$1" path="$2"
  require_safe_theme "$theme" || return 1
  mkdir -p "$THEME_BG_STATE_DIR"
  printf '%s\n' "$path" >"$THEME_BG_STATE_DIR/$theme"
}

# Download one wallpaper unless the destination already matches its sha256.
download_one() {
  local url="$1" dest="$2" sha="$3"
  if ! is_remote_url "$url"; then
    echo "Refusing '$(basename -- "$dest")': unsafe URL." >&2
    return 1
  fi
  if ! is_allowed_image "$dest"; then
    echo "Refusing '$(basename "$dest")': not an allowed image (webp/jpg/jpeg/png)." >&2
    return 1
  fi
  # Containment: never write outside the wallpapers base, whatever the caller
  # built `dest` from. `realpath -m` normalises `..` without requiring the
  # target to exist, so the check covers a path that is not on disk yet.
  if ! is_safe_filename "$(basename -- "$dest")" \
    || [[ "$(realpath -m -- "$dest" 2>/dev/null || true)" != "$DEST_BASE"/* ]]; then
    echo "Refusing '$(basename -- "$dest")': unsafe destination." >&2
    return 1
  fi
  if [[ -f $dest && "$(sha256_of "$dest")" == "$sha" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  if curl -fsSL --max-time 120 -o "$dest.tmp" -- "$url" 2>/dev/null \
    && [[ "$(sha256_of "$dest.tmp")" == "$sha" ]]; then
    mv -- "$dest.tmp" "$dest"
    return 0
  fi
  rm -f -- "$dest.tmp"
  echo "FAILED $(basename "$dest")" >&2
  return 1
}

# Machine-readable progress on stdout, consumed by the QML footer bar:
#   PROGRESS <theme> <installed-on-disk> <operation-total>
# `installed-on-disk` is the definitive theme-wide count (same metric as
# `cmd_themes`), so the footer bar tracks the whole theme (250 -> 500 when a
# second 250-wallpaper collection lands) and stays correct for partial themes
# and random installs. `operation-total` is how many files this run touches, so
# the "Downloading N wallpapers…" caption describes the current phase, not the
# theme's whole size. `.tmp` files from in-flight downloads are excluded.
emit_progress() {
  local theme="$1" total="$2" n
  n="$(find "$DEST_BASE/$theme" -maxdepth 1 -type f ! -name '*.tmp' 2>/dev/null | wc -l)" || true
  n="${n//[[:space:]]/}"
  printf 'PROGRESS\t%s\t%s\t%s\n' "$theme" "${n:-0}" "$total"
}

cmd_themes() {
  ensure_datasets || {
    echo "Failed to fetch datasets." >&2
    return 1
  }
  local name title catalog collections count preview palette description image installed present
  # Read the jq row with a non-whitespace separator: `IFS=$'\t'` collapses
  # runs of tabs, so the empty palette field would shift the description in.
  while IFS=$'\x1f' read -r name title catalog collections count preview palette description image; do
    # The theme key comes from the untrusted datasets; skip anything that is not
    # a bare directory name before it reaches a path.
    [[ -n $name ]] || continue
    is_safe_filename "$name" || continue
    installed=0
    if [[ -d "$DEST_BASE/$name" ]]; then
      installed="$(find "$DEST_BASE/$name" -maxdepth 1 -type f ! -name '*.tmp' 2>/dev/null | wc -l | tr -d ' ')"
    fi
    # "present" = the Omarchy theme itself exists locally; install/remove of
    # its wallpapers only makes sense when it does.
    present=0
    if theme_installed_in_omarchy "$name"; then present=1; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$name" "$title" "$catalog" "$collections" "$count" \
      "$preview" "$installed" "$palette" "$description" \
      "$image" "$present"
  done < <(jq -r '
    .themes | to_entries[]
    | select(.value.kind == "theme")
    | [.key, (.value.title // .key), (.value.catalog.url // ""), (.value.collections | length), (.value.count // 0), (.value.preview // ""), ((.value.palette // []) | join(",")), (.value.description // ""), (.value.image // "")]
    | map(tostring) | join("\u001f")
  ' "$DATASETS_JSON")
}

cmd_catalog() {
  local theme="$1"
  require_safe_theme "$theme" || return 1
  ensure_catalog "$theme" || {
    echo "Failed to fetch catalog for '$theme'." >&2
    return 1
  }
  local filename name code url sha256 preview size collection resolution width height path current installed
  while IFS=$'\t' read -r filename name code url sha256 preview size collection resolution width height; do
    path="$DEST_BASE/$theme/$filename"
    if [[ -f $path ]]; then
      installed="1"
      if [[ "$(readlink -f "$STATE_BG" 2>/dev/null)" == "$path" ]]; then
        current="1"
      else
        current="0"
      fi
    else
      installed="0"
      current="0"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$filename" "$name" "$code" "$url" "$sha256" "$installed" "$current" "$preview" "$size" "$collection" "$resolution" "$width" "$height"
  done < <(jq -r '.wallpapers[] | [.filename, .name, .code, .url, .sha256, (.preview // ""), (.size_bytes // 0), (.collection // ""), (.resolution // ""), (.width // 0), (.height // 0)] | @tsv' \
    "$DATASETS_DIR/$theme/catalog.json")
}

# Warm the on-disk cache once, at plugin start: fetch datasets.json and every
# theme catalog from the CDN if they are not cached yet (reusing them until the
# configured base changes), then prewarm each theme's first previews. After this
# every screen reads catalogs from disk and the Custom Install grid loads its
# previews locally, so opening it never waits on the network. Best effort.
cmd_warm() {
  ensure_datasets || {
    echo "Failed to warm datasets." >&2
    return 1
  }
  local theme catalog urls
  for catalog in "$DATASETS_DIR"/*/catalog.json; do
    [[ -s $catalog ]] || continue
    urls="$(jq -r '[.wallpapers[].preview | select(. != null and . != "")][0:9][]' \
      "$catalog" 2>/dev/null || true)"
    [[ -n $urls ]] || continue
    # shellcheck disable=SC2086
    cmd_prewarm $urls 2>/dev/null || true
  done
  printf 'WARM\t%s\n' "$DATASETS_DIR"
}


# Total wallpaper files currently installed across every theme.
count_local_files() {
  find "$DEST_BASE" -mindepth 2 -maxdepth 2 -type f ! -name '*.tmp' 2>/dev/null | wc -l | tr -d ' '
}

# Total bytes used by the installed wallpaper files (excluding in-flight .tmp).
count_local_bytes() {
  find "$DEST_BASE" -mindepth 2 -maxdepth 2 -type f ! -name '*.tmp' -printf '%s\n' 2>/dev/null \
    | awk '{s+=$1} END {print s+0}'
}

# Current local usage, so the UI can flag that the caps are reached. The caps
# themselves travel back through the env, so this only reports what is on disk.
cmd_limits() {
  printf 'LIMITS\t%s\t%s\n' "$(count_local_files)" "$(count_local_bytes)"
}

cmd_install() {
  local theme="$1"
  shift
  require_safe_theme "$theme" || return 1
  # Let the cancel trap warm whatever landed if Esc interrupts the download.
  WARM_THEME="$theme"
  # `--collection <name>` installs a single collection as a bulk action, so the
  # caps apply. Any other argument is a manual selector (exact filename, etc.):
  # the user is choosing it explicitly, so the caps are bypassed, unless
  # `--bulk` is passed (the Favorites card).
  local collection=""
  local bulk=0
  local -a selectors=()
  while (( $# > 0 )); do
    case "$1" in
      --collection)
        collection="${2:-}"
        if [[ -z $collection ]]; then
          echo "--collection needs a collection name." >&2
          return 1
        fi
        shift 2
        ;;
      --bulk)
        bulk=1
        shift
        ;;
      *)
        selectors+=("$1")
        shift
        ;;
    esac
  done
  SELECTORS=("${selectors[@]}")
  local catalog
  ensure_datasets || {
    echo "Failed to fetch datasets." >&2
    return 1
  }
  if [[ "$(jq -r --arg t "$theme" '.themes[$t] | type' "$DATASETS_JSON")" == "null" ]]; then
    echo "Theme '$theme' not found in the repository." >&2
    return 1
  fi
  theme_installed_in_omarchy "$theme" || {
    echo "Theme '$theme' is not installed in Omarchy. Install it first." >&2
    return 1
  }
  ensure_catalog "$theme" || {
    echo "Failed to fetch catalog for '$theme'." >&2
    return 1
  }
  catalog="$(cat -- "$DATASETS_DIR/$theme/catalog.json")"

  local -a sel_url=() sel_dest=() sel_sha=()
  local filename id name code url sha size row_collection matched
  # The caps apply to bulk installs: "install all" (no selectors) and a whole
  # collection (`--collection`). Manual single/multi selections are always
  # honoured, since the user is choosing them explicitly. Already-installed
  # files do not consume budget.
  local cap_active=0 remaining=0 bytes_remaining=0 skipped=0
  if (( ${#SELECTORS[@]} == 0 || bulk )); then
    cap_active=1
    remaining=$(( MAX_LOCAL_FILES - $(count_local_files) ))
    (( remaining < 0 )) && remaining=0
    bytes_remaining=$(( MAX_DISK_BYTES - $(count_local_bytes) ))
    (( bytes_remaining < 0 )) && bytes_remaining=0
  fi
  while IFS=$'\t' read -r filename id name code url sha size row_collection; do
    # Never let a remote `size_bytes` reach the arithmetic below as anything
    # but a plain non-negative integer (see is_nonneg_int).
    is_nonneg_int "$size" || size=0
    matched=0
    if [[ -n $collection ]]; then
      [[ "$row_collection" == "$collection" ]] && matched=1
    elif matches_any_selector "$id" "$name" "$code" "$filename"; then
      matched=1
    fi
    if (( matched )); then
      if ! is_allowed_image "$filename"; then
        echo "Skipping '$filename': not an allowed image (webp/jpg/jpeg/png)." >&2
        continue
      fi
      if ! is_safe_filename "$filename"; then
        echo "Skipping '$filename': unsafe filename." >&2
        continue
      fi
      if (( cap_active )) && [[ ! -f "$DEST_BASE/$theme/$filename" ]]; then
        if (( remaining <= 0 || size > bytes_remaining )); then
          skipped=$((skipped + 1))
          continue
        fi
        remaining=$((remaining - 1))
        bytes_remaining=$((bytes_remaining - size))
      fi
      sel_url+=("$url")
      sel_dest+=("$DEST_BASE/$theme/$filename")
      sel_sha+=("$sha")
    fi
  done < <(jq -r '.wallpapers[] | [.filename, .id, .name, .code, .url, .sha256, (.size_bytes // 0), (.collection // "")] | @tsv' <<<"$catalog")

  if (( skipped > 0 )); then
    echo "Local file limit reached ($MAX_LOCAL_FILES): skipped $skipped wallpaper(s)." >&2
  fi

  if (( ${#sel_url[@]} == 0 )); then
    if (( cap_active )); then
      echo "Local file limit reached ($MAX_LOCAL_FILES): nothing new to install." >&2
      return 0
    fi
    if [[ -n $collection ]]; then
      echo "No wallpaper in collection '$collection' of theme '$theme'." >&2
    else
      echo "No wallpaper matching the selection in theme '$theme'." >&2
    fi
    return 1
  fi

  mkdir -p "$DEST_BASE/$theme"
  local fail_file i total=${#sel_url[@]}
  fail_file="$(mktemp)"
  emit_progress "$theme" "$total"
  for i in "${!sel_url[@]}"; do
    download_one "${sel_url[$i]}" "${sel_dest[$i]}" "${sel_sha[$i]}" 2>>"$fail_file" &
    while (( $(jobs -rp | wc -l) >= PARALLEL_DOWNLOADS )); do
      wait -n || true
      emit_progress "$theme" "$total"
    done
  done
  while (( $(jobs -rp | wc -l) > 0 )); do
    wait -n || true
    emit_progress "$theme" "$total"
  done

  WARM_THEME=""
  warm_thumbnails "$DEST_BASE/$theme"
  if [[ -s $fail_file ]]; then
    cat "$fail_file" >&2
    rm -f -- "$fail_file"
    return 1
  fi
  rm -f -- "$fail_file"
  echo "Installed ${#sel_url[@]} wallpaper(s) in $DEST_BASE/$theme."
}

cmd_remove() {
  local theme="$1"
  shift
  require_safe_theme "$theme" || return 1
  require_installed_theme "$theme" || return 1
  # `--collection <name>` removes a single collection; any other argument is a
  # manual selector (id/name/code/filename), same matching as `cmd_install`.
  local collection=""
  local -a selectors=()
  while (( $# > 0 )); do
    case "$1" in
      --collection)
        collection="${2:-}"
        if [[ -z $collection ]]; then
          echo "--collection needs a collection name." >&2
          return 1
        fi
        shift 2
        ;;
      *)
        selectors+=("$1")
        shift
        ;;
    esac
  done
  SELECTORS=("${selectors[@]}")
  local dest="$DEST_BASE/$theme"
  if [[ ! -d $dest ]]; then
    echo "No wallpapers installed for theme '$theme'." >&2
    return 1
  fi

  local catalog
  if ensure_datasets \
    && [[ "$(jq -r --arg t "$theme" '.themes[$t] | type' "$DATASETS_JSON" 2>/dev/null || true)" != "null" ]] \
    && ensure_catalog "$theme"; then
    catalog="$(cat -- "$DATASETS_DIR/$theme/catalog.json")"
  else
    catalog='{"wallpapers":[]}'
  fi

  local -A to_remove=()
  local filename id name code row_collection matched
  while IFS=$'\t' read -r filename id name code row_collection; do
    matched=0
    if [[ -n $collection ]]; then
      [[ "$row_collection" == "$collection" ]] && matched=1
    elif matches_any_selector "$id" "$name" "$code" "$filename"; then
      matched=1
    fi
    if (( matched )); then
      to_remove["$filename"]=1
    fi
  done < <(jq -r '.wallpapers[] | [.filename, .id, .name, .code, (.collection // "")] | @tsv' <<<"$catalog")

  local f base removed=0 total
  total="$(find "$dest" -maxdepth 1 -type f ! -name '*.tmp' 2>/dev/null | wc -l)" || true
  total="${total//[[:space:]]/}"
  for f in "$dest"/*; do
    [[ -f $f ]] || continue
    base="$(basename -- "$f")"
    if [[ ${to_remove["$base"]+set} ]]; then
      rm -f -- "$f"
      removed=$((removed + 1))
      emit_progress "$theme" "${total:-0}"
    fi
  done
  if (( removed > 0 )) && [[ -z "$(ls -A -- "$dest" 2>/dev/null)" ]]; then
    rmdir -- "$dest" 2>/dev/null || true
  fi

  reset_dangling_background
  # No thumbnail warm here: removal only deletes files, and the picker drops its
  # rows cache on its own because the directory mtime changed.
  echo "Removed $removed wallpaper(s) from theme '$theme'."
}

cmd_set_default() {
  local theme="$1" filename="$2" url="$3"
  shift 3
  # `--installed-only` is used when the plugin re-applies a remembered per-theme
  # default after an Omarchy theme switch. Such a default was chosen on another
  # theme, so the file must already be on disk: never download one the user did
  # not install for this theme (a theme with nothing installed must stay empty).
  local installed_only=0 arg
  for arg in "$@"; do
    [[ $arg == --installed-only ]] && installed_only=1
  done
  require_safe_theme "$theme" || return 1
  require_installed_theme "$theme" || return 1
  if ! is_allowed_image "$filename"; then
    echo "Refusing '$filename': not an allowed image (webp/jpg/jpeg/png)." >&2
    return 1
  fi
  if ! is_safe_filename "$filename"; then
    echo "Refusing '$filename': unsafe filename." >&2
    return 1
  fi
  # Defence in depth against a stale UI model: a filename that does not belong
  # to this theme must never be installed into its folder (and become the
  # background). Skipped only when the catalog cannot be resolved at all.
  if ensure_catalog "$theme" && [[ -s "$DATASETS_DIR/$theme/catalog.json" ]]; then
    if ! jq -e --arg f "$filename" '.wallpapers[] | select(.filename == $f)' \
        "$DATASETS_DIR/$theme/catalog.json" >/dev/null 2>&1; then
      echo "Refusing '$filename': not part of theme '$theme'." >&2
      return 1
    fi
  fi
  local path="$DEST_BASE/$theme/$filename"
  if [[ ! -f $path ]]; then
    if (( installed_only )); then
      # Exit 3 is distinct from a hard failure: the caller drops the remembered
      # default for this theme instead of downloading it.
      echo "Default for '$theme' is not installed; dropping it." >&2
      return 3
    fi
    mkdir -p "$DEST_BASE/$theme"
    if ! is_remote_url "$url"; then
      echo "Refusing '$filename': unsafe URL." >&2
      return 1
    fi
    fetch -o "$path" -- "$url"
  fi
  # The cursor follows the manual choice: the next sequential rotate resumes
  # from here instead of the file rotation had set before.
  rotation_set --arg t "$theme" --arg f "$path" '.sequential[$t] = $f | .last[$t] = $f'
  write_theme_bg_state "$theme" "$path"
  local current_theme
  current_theme="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null || true)"
  # Setting a default only chooses a background: it never switches the active
  # theme (Apply theme is the explicit switch path and theme-set hooks do not
  # run here). On another theme the state file and rotation cursor remember the
  # choice; only the running theme updates the live background.
  if [[ $current_theme == "$theme" ]]; then
    omarchy-theme-bg-set "$path"
  fi
  # A downloaded default is a new file the native picker has to thumbnail.
  warm_thumbnails "$DEST_BASE/$theme"
}

# Toggle a wallpaper off the default: only when it currently is the background,
# fall back to the theme's own default background (like a dangling link would).
cmd_unset_default() {
  local theme="$1" filename="$2"
  require_safe_theme "$theme" || return 1
  require_installed_theme "$theme" || return 1
  local path="$DEST_BASE/$theme/$filename"
  local state_file="$THEME_BG_STATE_DIR/$theme"
  local current_theme
  current_theme="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null || true)"
  if [[ $current_theme != "$theme" ]]; then
    # Not the running theme: only clear the remembered per-theme background
    # state; never touch the live background or switch themes.
    local remembered
    remembered="$(cat "$state_file" 2>/dev/null || true)"
    if [[ -n $remembered ]] \
      && [[ "$(readlink -f "$remembered" 2>/dev/null || printf '%s' "$remembered")" == "$path" ]]; then
      rm -f -- "$state_file"
    fi
    return 0
  fi
  [[ "$(readlink -f "$STATE_BG" 2>/dev/null)" == "$path" ]] || return 0
  local f fallback="" dir
  for dir in \
    "$HOME/.local/state/omarchy/current/theme/backgrounds" \
    "$HOME/.config/omarchy/current/theme/backgrounds"; do
    for f in "$dir"/*; do
      [[ -f $f ]] && { fallback="$f"; break; }
    done
    [[ -n $fallback ]] && break
  done
  [[ -n $fallback ]] || return 1
  omarchy-theme-bg-set "$fallback" >/dev/null 2>&1 || true
  rotation_set --arg t "$theme" --arg f "$fallback" '.sequential[$t] = $f | .last[$t] = $f'
  write_theme_bg_state "$theme" "$fallback"
}

# Switch the active Omarchy theme to <theme>, priming its remembered background
# state with the stored default (or last rotated / first installed plugin
# wallpaper) so `omarchy-theme-set` transitions directly to it.
cmd_apply_theme() {
  local theme="$1" fallback_filename="${2:-}"
  require_safe_theme "$theme" || return 1
  if ! theme_installed_in_omarchy "$theme"; then
    echo "Theme '$theme' is not installed in Omarchy." >&2
    return 1
  fi
  local chosen="" state path f base
  if [[ -n $fallback_filename ]] \
    && is_safe_filename "$fallback_filename" \
    && is_allowed_image "$fallback_filename" \
    && [[ -f "$DEST_BASE/$theme/$fallback_filename" ]]; then
    chosen="$DEST_BASE/$theme/$fallback_filename"
  fi
  if [[ -z $chosen ]]; then
    state="$(rotation_read)"
    path="$(jq -r --arg t "$theme" '
      ((.last // {})[$t])
      // ((.sequential // {})[$t])
      // (((.randomUsed // {})[$t] // []) | last)
      // empty
    ' <<<"$state" 2>/dev/null || true)"
    [[ -n $path && -f $path ]] && chosen="$path"
  fi
  if [[ -z $chosen && -d "$DEST_BASE/$theme" ]]; then
    local -a files=()
    while IFS= read -r -d '' f; do
      base="$(basename -- "$f")"
      [[ $base == *.tmp ]] && continue
      is_allowed_image "$f" && files+=("$f")
    done < <(find -L "$DEST_BASE/$theme" -maxdepth 1 -type f -print0 2>/dev/null)
    if (( ${#files[@]} > 0 )); then
      chosen="$(printf '%s\n' "${files[@]}" | LC_ALL=C sort | head -n 1)"
    fi
  fi
  if [[ -n $chosen ]]; then
    rotation_set --arg t "$theme" --arg f "$chosen" '.sequential[$t] = $f | .last[$t] = $f'
    write_theme_bg_state "$theme" "$chosen"
  fi
  omarchy-theme-set "$theme" </dev/null >/dev/null 2>&1
}

# Pick a random wallpaper of a theme (no selector) and set it as the current
# background, downloading it first if needed.
cmd_random_default() {
  local theme="$1"
  require_safe_theme "$theme" || return 1
  ensure_catalog "$theme" || {
    echo "Failed to fetch catalog for '$theme'." >&2
    return 1
  }
  local catalog total index filename url
  catalog="$DATASETS_DIR/$theme/catalog.json"
  total="$(jq -r '.wallpapers | length' "$catalog")"
  if (( total == 0 )); then
    echo "No wallpapers for theme '$theme'." >&2
    return 1
  fi
  index=$(( RANDOM % total ))
  IFS=$'\t' read -r filename url < <(
    jq -r --argjson i "$index" '.wallpapers[$i] | [.filename, .url] | @tsv' "$catalog"
  )
  cmd_set_default "$theme" "$filename" "$url"
}

# Install a random selection of a theme's wallpapers (default 5). Used by the
# "Random install (5)" button on the themes detail pane.
cmd_random_install() {
  local theme="$1" count="${2:-5}"
  is_nonneg_int "$count" || count=5
  require_safe_theme "$theme" || return 1
  # Let the cancel trap warm whatever landed if Esc interrupts the download.
  WARM_THEME="$theme"
  ensure_datasets || {
    echo "Failed to fetch datasets." >&2
    return 1
  }
  if [[ "$(jq -r --arg t "$theme" '.themes[$t] | type' "$DATASETS_JSON")" == "null" ]]; then
    echo "Theme '$theme' not found in the repository." >&2
    return 1
  fi
  theme_installed_in_omarchy "$theme" || {
    echo "Theme '$theme' is not installed in Omarchy. Install it first." >&2
    return 1
  }
  ensure_catalog "$theme" || {
    echo "Failed to fetch catalog for '$theme'." >&2
    return 1
  }
  local catalog total
  catalog="$DATASETS_DIR/$theme/catalog.json"
  total="$(jq -r '.wallpapers | length' "$catalog")"
  if (( total == 0 )); then
    echo "No wallpapers for theme '$theme'." >&2
    return 1
  fi
  if (( count > total )); then count=$total; fi
  if (( count < 1 )); then count=1; fi

  # Shuffle is a bulk action, so it honours both caps too (only the manual
  # install via `cmd_install` selectors stays free).
  local remaining=$(( MAX_LOCAL_FILES - $(count_local_files) ))
  (( remaining < 0 )) && remaining=0
  local bytes_remaining=$(( MAX_DISK_BYTES - $(count_local_bytes) ))
  (( bytes_remaining < 0 )) && bytes_remaining=0
  if (( remaining == 0 || bytes_remaining == 0 )); then
    echo "Local limits reached: nothing new to install." >&2
    return 0
  fi
  if (( count > remaining )); then count=$remaining; fi

  local -a sel_url=() sel_dest=() sel_sha=()
  local filename url sha size dest accepted=0
  while IFS=$'\t' read -r filename url sha size; do
    # Same rule as cmd_install: a remote `size_bytes` is only ever a plain
    # non-negative integer before it touches arithmetic.
    is_nonneg_int "$size" || size=0
    if (( accepted >= count )); then break; fi
    is_safe_filename "$filename" || continue
    is_allowed_image "$filename" || continue
    dest="$DEST_BASE/$theme/$filename"
    if [[ -f $dest ]]; then
      : # already installed: no budget cost
    elif (( size > bytes_remaining )); then
      continue
    else
      bytes_remaining=$((bytes_remaining - size))
    fi
    sel_url+=("$url")
    sel_dest+=("$dest")
    sel_sha+=("$sha")
    accepted=$((accepted + 1))
  done < <(jq -r '.wallpapers[] | [.filename, .url, .sha256, (.size_bytes // 0)] | @tsv' "$catalog" | shuf)

  mkdir -p "$DEST_BASE/$theme"
  local fail_file i total=${#sel_url[@]}
  fail_file="$(mktemp)"
  emit_progress "$theme" "$total"
  for i in "${!sel_url[@]}"; do
    download_one "${sel_url[$i]}" "${sel_dest[$i]}" "${sel_sha[$i]}" 2>>"$fail_file" &
    while (( $(jobs -rp | wc -l) >= PARALLEL_DOWNLOADS )); do
      wait -n || true
      emit_progress "$theme" "$total"
    done
  done
  while (( $(jobs -rp | wc -l) > 0 )); do
    wait -n || true
    emit_progress "$theme" "$total"
  done

  WARM_THEME=""
  warm_thumbnails "$DEST_BASE/$theme"
  if [[ -s $fail_file ]]; then
    cat "$fail_file" >&2
    rm -f -- "$fail_file"
    return 1
  fi
  rm -f -- "$fail_file"
  echo "Installed ${#sel_url[@]} random wallpaper(s) in $DEST_BASE/$theme."
}

# ---- rotation cursor --------------------------------------------------------
# Automatic rotation resumes where it left off, per theme. Omarchy keeps only
# one global `current/background` link, whose target belongs to whatever theme
# is active: after a theme switch the old theme's position is unknown and the
# old code restarted from the first file. The state file records, per theme:
#   - `sequential`: the last file rotation set, so the next tick advances from it
#   - `randomUsed`: the files already shown this cycle, so random does not
#     repeat one until the whole pool has been seen (then the cycle resets)
# Written only here; the QML's `settings.json` stays untouched.

rotation_read() {
  if [[ -s $ROTATION_STATE ]]; then
    jq -c '.' "$ROTATION_STATE" 2>/dev/null || printf '{}\n'
  else
    printf '{}\n'
  fi
}

# Read-modify-write of the state file. No locking of its own: callers either go
# through `rotation_set` or hold the lock themselves (the whole pick in
# `cmd_rotate`). `$@` are jq arguments followed by the filter.
rotation_write() {
  local base out tmp
  mkdir -p "$(dirname "$ROTATION_STATE")"
  if [[ -s $ROTATION_STATE ]]; then
    base="$(jq -c '.' "$ROTATION_STATE" 2>/dev/null || printf '{}')"
  else
    base="{}"
  fi
  out="$(jq -c "$@" <<<"$base")" || return 1
  tmp="$ROTATION_STATE.tmp.$$"
  printf '%s\n' "$out" >"$tmp" && mv -f -- "$tmp" "$ROTATION_STATE"
}

# Locked write for the standalone callers (`set-default` / `unset-default` /
# the dangling-link fallback), so they cannot clobber a rotation in flight.
rotation_set() {
  local lock="$ROTATION_STATE.lock"
  mkdir -p "$(dirname "$ROTATION_STATE")"
  (
    flock -w 10 9 || exit 1
    rotation_write "$@"
  ) 9>"$lock"
}

# Automatic rotation: pick the next wallpaper of the CURRENT Omarchy theme and
# set it as the background. Only files already on disk are used, so no network
# is needed once the pool is installed.
#   default   the plugin's installs for the theme (narrowed to the collection's
#             catalog when it is available)
#   --all     every background of the theme (plugin + theme-bundled)
#   --random  pick at random, without repeating until the pool is exhausted
# Prints `ROTATE<TAB><path>` on success.
cmd_rotate() {
  local pool="plugin" random=0 arg
  for arg in "$@"; do
    case "$arg" in
      --all) pool="all" ;;
      --random) random=1 ;;
    esac
  done

  local theme
  theme="$(cat "$HOME/.local/state/omarchy/current/theme.name" 2>/dev/null || true)"
  if [[ -z $theme ]]; then
    echo "No current Omarchy theme." >&2
    return 1
  fi
  require_safe_theme "$theme" || return 1

  local f base
  local -a plugin_files=()
  if [[ -d "$DEST_BASE/$theme" ]]; then
    while IFS= read -r -d '' f; do
      base="$(basename -- "$f")"
      [[ $base == *.tmp ]] && continue
      is_allowed_image "$f" && plugin_files+=("$f")
    done < <(find -L "$DEST_BASE/$theme" -maxdepth 1 -type f -print0 2>/dev/null)
  fi

  # "Plugin wallpapers only" means the collection's files this plugin installed:
  # narrow the install dir to the catalog's filenames when the catalog is cached
  # (or can be fetched). Personal files dropped in the folder stay out of the
  # pool; if the catalog is unavailable the whole folder is used.
  if (( ${#plugin_files[@]} > 0 )); then
    local catalog="$DATASETS_DIR/$theme/catalog.json"
    ensure_catalog "$theme" >/dev/null 2>&1 || true
    if [[ -s $catalog ]]; then
      local -A known=()
      while IFS= read -r f; do
        [[ -n $f ]] && known["$DEST_BASE/$theme/$f"]=1
      done < <(jq -r '.wallpapers[].filename' "$catalog" 2>/dev/null || true)
      if (( ${#known[@]} > 0 )); then
        local -a narrowed=() cand
        for cand in "${plugin_files[@]}"; do
          [[ ${known["$cand"]+set} ]] && narrowed+=("$cand")
        done
        if (( ${#narrowed[@]} > 0 )); then plugin_files=("${narrowed[@]}"); fi
      fi
    fi
  fi

  local -a candidates=("${plugin_files[@]}")
  if [[ $pool == "all" ]]; then
    local dir
    for dir in \
      "$HOME/.local/state/omarchy/current/theme/backgrounds" \
      "$HOME/.config/omarchy/current/theme/backgrounds"; do
      [[ -d $dir ]] || continue
      while IFS= read -r -d '' f; do
        base="$(basename -- "$f")"
        [[ $base == *.tmp ]] && continue
        is_allowed_image "$f" && candidates+=("$f")
      done < <(find -L "$dir" -maxdepth 1 -type f -print0 2>/dev/null)
    done
  fi

  # Stable, locale-independent order (same as omarchy-theme-bg-next).
  local -a sorted=()
  while IFS= read -r f; do
    [[ -n $f ]] && sorted+=("$f")
  done < <(printf '%s\n' "${candidates[@]}" 2>/dev/null | LC_ALL=C sort)
  local total=${#sorted[@]}
  if (( total == 0 )); then
    echo "No local wallpaper to rotate through for theme '$theme'." >&2
    return 0
  fi

  local current choice="" state

  # Hold the lock across the whole read-compute-write. Two concurrent `rotate`
  # runs (the timer plus a quick "Rotate now", or two CLI calls) would otherwise
  # both compute from the same bag and lose one entry.
  mkdir -p "$(dirname "$ROTATION_STATE")"
  exec 8>>"$ROTATION_STATE.lock"
  if ! flock -w 10 8; then
    exec 8>&-
    echo "Rotation state is busy." >&2
    return 1
  fi
  state="$(rotation_read)"
  current="$(readlink -f "$STATE_BG" 2>/dev/null || true)"
  if (( random )); then
    # Shuffle bag: drop files no longer in the pool, reset the bag once the
    # whole pool has been seen, then pick among the not-yet-shown ones. Prefer a
    # file other than the current background, so a cycle boundary never repeats
    # the wallpaper already up.
    local -A in_pool=()
    for f in "${sorted[@]}"; do in_pool["$f"]=1; done
    local -a used=() avail=() filtered=()
    local u
    while IFS= read -r u; do
      [[ -n $u && ${in_pool["$u"]+x} ]] && used+=("$u")
    done < <(jq -r --arg t "$theme" '(.randomUsed // {})[$t][]? // empty' <<<"$state" 2>/dev/null || true)
    (( ${#used[@]} >= total )) && used=()
    local -A bag=()
    for u in "${used[@]}"; do bag["$u"]=1; done
    for f in "${sorted[@]}"; do [[ ${bag["$f"]+x} ]] || avail+=("$f"); done
    if (( total > 1 )); then
      for f in "${avail[@]}"; do [[ $f == "$current" ]] || filtered+=("$f"); done
      (( ${#filtered[@]} > 0 )) && avail=("${filtered[@]}")
    fi
    choice="${avail[$(( RANDOM % ${#avail[@]} ))]}"
    used+=("$choice")
    local used_json
    used_json="$(printf '%s\n' "${used[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
    rotation_write --arg t "$theme" --arg f "$choice" --argjson used "$used_json" \
      '.randomUsed[$t] = $used | .last[$t] = $f'
  else
    # Resume from the file rotation last set for this theme; fall back to the
    # live background (first run, or state cleared), else the first file.
    local remembered index=-1 i
    remembered="$(jq -r --arg t "$theme" '(.sequential // {})[$t] // empty' <<<"$state" 2>/dev/null || true)"
    if [[ -n $remembered ]]; then
      for i in "${!sorted[@]}"; do [[ ${sorted[$i]} == "$remembered" ]] && { index=$i; break; }; done
    fi
    if (( index < 0 )) && [[ -n $current ]]; then
      for i in "${!sorted[@]}"; do [[ ${sorted[$i]} == "$current" ]] && { index=$i; break; }; done
    fi
    if (( index < 0 )); then
      choice="${sorted[0]}"
    else
      choice="${sorted[$(( (index + 1) % total ))]}"
    fi
    rotation_write --arg t "$theme" --arg f "$choice" '.sequential[$t] = $f | .last[$t] = $f'
  fi
  exec 8>&-

  write_theme_bg_state "$theme" "$choice"
  printf 'ROTATE\t%s\n' "$choice"
  omarchy-theme-bg-set "$choice" >/dev/null 2>&1 || {
    echo "Failed to set background: $choice" >&2
    return 1
  }
}

# Re-apply, without advancing the rotation cursor, the wallpaper a theme had the
# last time it was shown (rotation state `.last`, falling back to `.sequential`
# then the last random pick). Used on an Omarchy theme switch so the new theme
# resumes where it left off instead of Omarchy's own "first background" choice.
# When the theme has no remembered wallpaper, fall back to the stored per-theme
# default, but only if its file is already installed; exit 3 then tells the
# caller to drop that dead default. Prints `ROTATE<TAB><path>` on success.
cmd_resume() {
  local theme="$1" fallback_filename="${2:-}"
  require_safe_theme "$theme" || return 1
  local state path cand current_bg
  current_bg="$(readlink -f "$STATE_BG" 2>/dev/null || true)"
  state="$(rotation_read)"
  path="$(jq -r --arg t "$theme" '
    ((.last // {})[$t])
    // ((.sequential // {})[$t])
    // (((.randomUsed // {})[$t] // []) | last)
    // empty
  ' <<<"$state" 2>/dev/null || true)"
  if [[ -n $path && -f $path ]]; then
    write_theme_bg_state "$theme" "$path"
    printf 'ROTATE\t%s\n' "$path"
    if [[ "$(readlink -f "$path" 2>/dev/null || true)" != "$current_bg" ]]; then
      omarchy-theme-bg-set "$path" >/dev/null 2>&1 || return 1
    fi
    return 0
  fi
  [[ -n $fallback_filename ]] || return 1
  is_safe_filename "$fallback_filename" || return 1
  is_allowed_image "$fallback_filename" || return 1
  cand="$DEST_BASE/$theme/$fallback_filename"
  [[ -f $cand ]] || return 3
  write_theme_bg_state "$theme" "$cand"
  printf 'ROTATE\t%s\n' "$cand"
  if [[ "$(readlink -f "$cand" 2>/dev/null || true)" != "$current_bg" ]]; then
    omarchy-theme-bg-set "$cand" >/dev/null 2>&1 || return 1
  fi
}

# Print the plugin version published on the repo's main branch, so the Setup
# screen can compare it with the installed one. Best effort: prints nothing and
# fails when the manifest cannot be fetched. Overridable for forks/mirrors.
REMOTE_MANIFEST_URL="${WALLPAPER_MANAGER_MANIFEST:-https://raw.githubusercontent.com/emkcloud/omarchy-wallpapers-plugin/main/manifest.json}"
cmd_remote_version() {
  local json
  json="$(fetch -- "$REMOTE_MANIFEST_URL" 2>/dev/null)" || return 1
  jq -r '.version // empty' <<<"$json" 2>/dev/null
}

if [[ $# -eq 0 ]]; then
  usage
  exit 1
fi

command="$1"
shift

case "$command" in
  themes) cmd_themes ;;
  limits) cmd_limits ;;
  catalog) cmd_catalog "$@" ;;
  warm) cmd_warm ;;
  install) cmd_install "$@" ;;
  random-install) cmd_random_install "$@" ;;
  remove) cmd_remove "$@" ;;
  set-default) cmd_set_default "$@" ;;
  unset-default) cmd_unset_default "$@" ;;
  random-default) cmd_random_default "$@" ;;
  apply-theme) cmd_apply_theme "$@" ;;
  rotate) cmd_rotate "$@" ;;
  resume) cmd_resume "$@" ;;
  image) cmd_image "$@" ;;
  prewarm) cmd_prewarm "$@" ;;
  download) cmd_download "$@" ;;
  remote-version) cmd_remote_version ;;
  *) usage; exit 1 ;;
esac
