# akyuu-backup: a snapshot of the parts of a store that are not rebuildable.
#
# The cache (cache.sqlite) is not copied: `akyuu reindex` makes it again.
# Each snapshot is a directory with the name of its time. A file that did not
# change since the last snapshot is a hard link to it, so a snapshot of a
# store that did not change costs almost nothing. Objects never change, so
# this holds for nearly the whole store.
#
# The order of the copy matters. The refs and the pins come first, and the
# objects (store, trash, tombstones, reviewed) after them. An agent adds an
# object before it moves a ref to it, so a ref that was read before the objects
# were copied points at an object that is in the copy. (The other order could
# take a ref that moved to an object that was added after the copy of store.)
#
# To restore: copy the directories of a snapshot into an empty root, then
# run `akyuu --root ROOT reindex`.

usage() {
  cat >&2 <<USAGE
usage: akyuu-backup [--root DIR] --dest DIR [--keep N]

  --root DIR   the store root (default: \$AKYUU_ROOT)
  --dest DIR   the directory that holds the snapshots
  --keep N     how many snapshots to keep (default: 14)
USAGE
  exit 2
}

root=${AKYUU_ROOT:-}
dest=
keep=14

while [ $# -gt 0 ]; do
  case $1 in
    --root) [ $# -ge 2 ] || usage; root=$2; shift 2 ;;
    --dest) [ $# -ge 2 ] || usage; dest=$2; shift 2 ;;
    --keep) [ $# -ge 2 ] || usage; keep=$2; shift 2 ;;
    -h | --help) usage ;;
    *) usage ;;
  esac
done

[ -n "$root" ] || { echo "akyuu-backup: no store root. Use --root DIR or set AKYUU_ROOT." >&2; exit 2; }
[ -n "$dest" ] || { echo "akyuu-backup: no destination. Use --dest DIR." >&2; exit 2; }
[ -d "$root/store" ] || { echo "akyuu-backup: $root has no store directory." >&2; exit 1; }
for marker in IDENTITY CURRENT REPLICA; do
  if [ -e "$root/$marker" ]; then
    echo "akyuu-backup: $root looks like a checkpoint replica root (has $marker); refusing legacy backup." >&2
    exit 1
  fi
done
case $keep in '' | *[!0-9]*) echo "akyuu-backup: --keep needs a number." >&2; exit 2 ;; esac
[ "$keep" -ge 1 ] || { echo "akyuu-backup: --keep must be at least 1." >&2; exit 2; }

root_real=$(realpath -- "$root")
dest_real=$(realpath -m -- "$dest")
case "$dest_real/" in
  "$root_real/"*)
    echo "akyuu-backup: --dest must be outside --root." >&2
    exit 2
    ;;
esac

mkdir -p "$dest"
exec 9> "$dest/.lock"
if ! flock -n 9; then
  echo "akyuu-backup: another backup is already running in $dest." >&2
  exit 1
fi

stamp=$(date -u +%Y-%m-%dT%H%M%SZ)
snap=$dest/$stamp
[ ! -e "$snap" ] || { echo "akyuu-backup: $snap exists already. Try again in a second." >&2; exit 1; }

prev=$(find "$dest" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | tail -n 1)

# An unfinished snapshot of a run that died is removed here. Register the trap
# only after mktemp creates a unique directory so concurrent runs cannot remove
# each other's staging directories.
tmp=$(mktemp -d "$dest/.incomplete-$stamp.XXXXXX")
trap 'if [ -n "$tmp" ]; then rm -rf "$tmp"; fi' EXIT

for d in refs pins store trash tombstones reviewed; do
  [ -d "$root/$d" ] || continue
  if [ -n "$prev" ] && [ -d "$prev/$d" ]; then
    rsync -a --exclude '.DS_Store' --exclude '.tmp*' --exclude '.lock' \
      --link-dest="$prev/$d" "$root/$d/" "$tmp/$d/"
  else
    rsync -a --exclude '.DS_Store' --exclude '.tmp*' --exclude '.lock' \
      "$root/$d/" "$tmp/$d/"
  fi
done

mv "$tmp" "$snap"
tmp=

# Keep the newest N snapshots.
find "$dest" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | head -n "-$keep" | while IFS= read -r old; do
  rm -rf "$old"
done

objects=$(find "$snap/store" -type f -name '*.md' | wc -l | tr -d ' ')
refs=$(find "$snap/refs" -type f 2>/dev/null | wc -l | tr -d ' ')
echo "$snap"
echo "akyuu-backup: $objects objects, $refs refs" >&2
