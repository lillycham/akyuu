# A check of akyuu-version, run in the Nix sandbox by `checks.version`.
set -eu
export HOME=$PWD

root=$PWD/root
mkdir "$root"
export AKYUU_ROOT=$root

a=$(akyuu add --kind fact --agent check --body "first memory")
akyuu ref set check/main "$a" --new > /dev/null
akyuu pin "$a" > /dev/null

# The first run makes the repository and one commit.
akyuu-version 2> /dev/null > /dev/null
test -d "$root/.git"
test "$(git -C "$root" rev-list --count HEAD)" = 1
git -C "$root" ls-files | grep -q '^store/'
git -C "$root" ls-files | grep -q '^refs/check/'
git -C "$root" ls-files | grep -q '^pins/'

# The cache, the locks and debris are not in it.
akyuu search first > /dev/null
echo x > "$root/store/.DS_Store"
echo x > "$root/refs/.tmp-1"
mkdir -p "$root/trash"
echo x > "$root/trash/sha256-0.md"
akyuu-version 2> /dev/null > /dev/null
if git -C "$root" ls-files | grep -E 'cache|\.lock|trash|DS_Store|\.tmp'; then
  echo "the commit has a file that is not a part of the store" >&2
  exit 1
fi

# A run with no change makes no commit.
before=$(git -C "$root" rev-parse HEAD)
akyuu-version 2> /dev/null > /dev/null
test "$(git -C "$root" rev-parse HEAD)" = "$before"

# A new memory and a moved ref make a commit, and the message says what.
b=$(akyuu supersede check/main --kind fact --agent check --body "second memory")
akyuu-version --message "a test" 2> /dev/null > /dev/null
test "$(git -C "$root" rev-list --count HEAD)" = 2
git -C "$root" log -1 --format=%B | grep -q "memories added"
git -C "$root" log -1 --format=%B | grep -q "a test"

# A memory that is removed from the store stays in the history.
rm "$root/store/$(echo "$b" | cut -c8-9)/$b.md"
akyuu-version 2> /dev/null > /dev/null
git -C "$root" log --diff-filter=D --name-only --format= | grep -q "$b.md"
git -C "$root" show "HEAD~1:store/$(echo "$b" | cut -c8-9)/$b.md" | grep -q "second memory"
# With --push, the commits go to the first remote. Without a remote it is fine.
akyuu-version --push 2> /dev/null > /dev/null
git init -q --bare "$PWD/remote.git"
git -C "$root" remote add origin "$PWD/remote.git"
akyuu-version --push 2> /dev/null > /dev/null
test "$(git -C "$PWD/remote.git" rev-parse main)" = "$(git -C "$root" rev-parse HEAD)"
# A remote that cannot be reached is not an error, and the commit stays.
git -C "$root" remote set-url origin "$PWD/nowhere.git"
akyuu supersede check/main --kind fact --agent check --body "third memory" > /dev/null
akyuu-version --push 2> /dev/null > /dev/null
test "$(git -C "$root" rev-list --count HEAD)" = 4

# A compatibility client must not snapshot a checkpoint root, even if legacy
# directories still exist beside its new format marker.
touch "$root/IDENTITY"
if akyuu-version > /dev/null 2> /dev/null; then
  echo "legacy version snapshots accepted a checkpoint root" >&2
  exit 1
fi

touch "$out"
