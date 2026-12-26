#!/bin/bash
# ept-build - build packages from git and publish them to the ept repository
#
#   ept-build loop          build everything, then repeat every $INTERVAL seconds
#   ept-build once          build everything once
#   ept-build once <name>   build one recipe, even if nothing changed
#   ept-build rebuild-all   build every recipe, even if nothing changed, and
#                           list the builds that failed (finds hidden breakage)
#   ept-build remove <name> ...  take packages out of both channels, for a
#                           recipe that was deleted (a recipe still there
#                           publishes it again on the next build)
#
# Each /recipes/<name>.pkg sets these fields as KEY=value lines (and comments).
# The builder reads a recipe and never runs it (read_recipe): a value is a word
# or is in "..." or '...', which may span lines; nothing in it is expanded, and
# only BUILD, which runs in the sandbox, may contain $.
#   GIT     https:// URL of the project
#   BUILD   command that builds it, run in the checkout
#   FILES   "built-file:/install/path ..." pairs; a directory on the left
#           installs everything in it below the path, e.g. "include:/usr/include"
#   FETCH   (optional) "<url> <sha256> <path> ..." triples: files the build
#           needs from the internet. The builder downloads them (https only),
#           checks the SHA-256 and puts them at <path> in the checkout.
#   DESC    (optional) one line description, shown by "ept list" and "ept search";
#           at most 50 characters, the index cuts it there
#   BRANCH  (optional) branch nightlies are built from, default: remote HEAD
#   STABLE  (optional) set to "no" to publish nightlies only and ignore tags
#   STABLE_TAG (optional) exact tag to build as stable instead of the newest
#           release tag, for projects whose tags are not plain versions
#   SKIP    (optional) set to "yes" to leave out files of a FILES directory that
#           cannot be published (e.g. dangling symlinks) instead of failing
#   REPLACES (optional) packages whose files this one may install over, e.g.
#           "tinyept"; "elks" allows ELKS's own files. Without it, a package
#           that would install a file another package or ELKS installs is not
#           published.
#
# Recipes are read from /recipes, or, when RECIPES_GIT is set, from that git
# repository (subdirectory RECIPES_SUBDIR), which is pulled before every cycle.
#
# Tagged releases go to /repo, nightlies to /repo/nightly:
#   stable version  = newest release tag (v1.2, 1.2.3, ...), without a leading v;
#                     pre-release tags (v0.5dev2, v1.0-rc1, ...) are never stable
#   nightly version = short hash of the branch head (7 characters)
#
# Sandbox: code from the projects (BUILD, and ELKS's own builds) only runs in
# a throwaway container of $IMAGE (see sandbox()): no network, no capabilities,
# an unprivileged user, a read-only system, and nothing of the host but its own
# fresh checkout and, read-only, the ELKS tree and toolchain. The checkout
# itself, where git writes the project's files, and the collecting of what a
# build made are sandboxes too. Out here the builder only fetches (git over
# https with every object checked, no hooks; FETCH over https) and publishes
# with eptrepo, and never runs project code. SANDBOX_RUNTIME=runsc runs the
# sandboxes under gVisor. The builder starts those containers through the
# Docker socket, so $WORK must be mounted at the same path on the host as in
# this container.

REPO=${REPO:-/repo}
WORK=${WORK:-/work}
RECIPES=${RECIPES:-/recipes}
RECIPES_GIT=${RECIPES_GIT:-}
RECIPES_SUBDIR=${RECIPES_SUBDIR:-}
ELKS=${ELKS:-/elks}			# where builds see the ELKS tree; recipes use $ELKS
ELKS_GIT=${ELKS_GIT:-https://github.com/ghaerr/elks.git}
INTERVAL=${INTERVAL:-86400}
IMAGE=${IMAGE:-ept-builder}		# image the sandboxes run
SANDBOX_UID=${SANDBOX_UID:-10000}	# user the sandboxes run as
BUILD_TIMEOUT=${BUILD_TIMEOUT:-3600}	# seconds one sandbox may run
BUILD_MEMORY=${BUILD_MEMORY:-2g}
BUILD_CPUS=${BUILD_CPUS:-2}
BUILD_TMP=${BUILD_TMP:-1g}		# size of the sandbox's /tmp, in memory
SANDBOX_RUNTIME=${SANDBOX_RUNTIME:-}	# e.g. runsc (gVisor): sandboxes get their own kernel
OUT_LIMIT=${OUT_LIMIT:-67108864}	# bytes one package may publish
FETCH_LIMIT=${FETCH_LIMIT:-268435456}	# bytes one FETCH download may have
export ELKS
GIT_TIMEOUT=${GIT_TIMEOUT:-900}		# seconds one clone or fetch may take
EPT_ALLOW_FILE_GIT=${EPT_ALLOW_FILE_GIT:-}	# 1: recipes may use file:// (local tests only)

# Git, as the builder runs it on projects' repositories: no system or user
# settings, no hooks, nothing but https (file:// only for local tests), and
# every object it receives is checked. It never checks out a project's files
# here; that happens in a sandbox (CHECKOUT_SCRIPT).
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=7
export GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null
export GIT_CONFIG_KEY_1=protocol.allow GIT_CONFIG_VALUE_1=never
export GIT_CONFIG_KEY_2=protocol.https.allow GIT_CONFIG_VALUE_2=always
export GIT_CONFIG_KEY_3=protocol.file.allow GIT_CONFIG_VALUE_3=$([ "$EPT_ALLOW_FILE_GIT" = 1 ] && echo always || echo never)
export GIT_CONFIG_KEY_4=transfer.fsckObjects GIT_CONFIG_VALUE_4=true
export GIT_CONFIG_KEY_5=submodule.recurse GIT_CONFIG_VALUE_5=false
export GIT_CONFIG_KEY_6=core.fsmonitor GIT_CONFIG_VALUE_6=false

log() { echo "[$(date '+%F %T')] $*"; }

# wipe <dir>: remove a directory the builder made below $WORK
wipe()
{
	case "$WORK" in /?*) ;; *) log "ERROR: WORK=$WORK is not an absolute path"; return 1;; esac
	case "$1/" in
	"$WORK"/?*/) ;;
	*) log "ERROR: refusing to remove $1, it is not below $WORK"; return 1;;
	esac
	case "/$1/" in */../*|*/./*) log "ERROR: refusing to remove $1"; return 1;; esac
	rm -rf -- "$1"
}

# sandbox <label> <log> <command> [docker run options...]
# Run <command> with bash in a throwaway container of $IMAGE. It has no network
# and no capabilities, cannot gain privileges, runs as $SANDBOX_UID, has a
# read-only root filesystem and a private /tmp in memory, and is limited in
# memory, CPUs, processes and time. It sees nothing of the host but the mounts
# given in the options. Its output is appended to <log>.
sandbox()
{
	local label=$1 logf=$2 cmd=$3 name rc
	shift 3
	name=ept-sandbox-$label-$$
	docker rm -f "$name" > /dev/null 2>&1
	timeout "$BUILD_TIMEOUT" docker run --rm --init --name "$name" ${SANDBOX_RUNTIME:+--runtime "$SANDBOX_RUNTIME"} \
		--network none --cap-drop ALL --security-opt no-new-privileges \
		--user "$SANDBOX_UID:$SANDBOX_UID" --read-only \
		--tmpfs "/tmp:rw,exec,nosuid,nodev,size=$BUILD_TMP" \
		--memory "$BUILD_MEMORY" --memory-swap "$BUILD_MEMORY" \
		--cpus "$BUILD_CPUS" --pids-limit 1024 \
		-e HOME=/tmp -e ELKS="$ELKS" -e TOPDIR="$ELKS" -e CROSSDIR="$ELKS/cross" -e WATCOM="$WATCOM" \
		-e PATH="$ELKS/elks/tools/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
		"$@" "$IMAGE" bash -c "$cmd" < /dev/null >> "$logf" 2>&1
	rc=$?
	[ $rc -eq 124 ] && echo "ept-build: stopped after $BUILD_TIMEOUT seconds" >> "$logf"
	docker rm -f "$name" > /dev/null 2>&1
	return $rc
}

# ELKS's own files, for "ept install bin/ls": the whole HD tree (every
# application, as on ELKS's hard disk images) of the ELKS commit the toolchain
# was built from, built in a sandbox and published as plain files in
# $REPO/elks. Only rebuilt when ELKS has changed. A failure leaves the files
# already published as they were.
update_elkstree()
{
	local tc cur new out size
	tc=$(toolchain)
	cur=${tc##*/}
	[ -n "$cur" ] && [ -d "$tc/elks" ] || return 1
	# up to date, unless published before it had checksums (.sum)
	[ "$(cat "$WORK/elkstree.commit" 2>/dev/null)" = "$cur" ] && [ -d "$REPO/elks/.sum" ] && return 0
	new=$WORK/elkstree
	wipe "$new" || return 1
	cp -a "$tc/elks" "$new" || return 1
	chown -R "$SANDBOX_UID:$SANDBOX_UID" "$new" || return 1
	log "building ELKS ${cur:0:7} for ept install bin/..."
	: > "$WORK/elkstree.log"
	# make: everything; hd32-minix: target/ with every application in it
	# mkcfg: the keymap list, otherwise made only by "make config"; then
	# autoconf.h again, with the keymap the config chooses
	sandbox elkstree "$WORK/elkstree.log" '
		set -e
		cd "$ELKS"
		(cd elks/arch/i86/drivers/char/KeyMaps && ./mkcfg)
		rm -f include/autoconf.h
		make -s include/autoconf.h
		make -s
		make -s -C image hd32-minix
	' -v "$new:$ELKS" -v "$tc/ia16-elf:/usr/ia16-elf:ro" || {
		log "ERROR: ELKS build failed, see $WORK/elkstree.log"
		tail -20 "$WORK/elkstree.log" | cut -c1-200
		return 1
	}
	# collected as a package's files are: in a new sandbox, size limited, and
	# published by eptrepo, which keeps symlinks and odd names inside the tree
	out=$WORK/out/elkstree
	wipe "$out" || return 1
	mkdir -p "$out" && chown "$SANDBOX_UID:$SANDBOX_UID" "$out" || return 1
	sandbox elkstree-files "$WORK/elkstree.log" "$STAGE_SCRIPT" -w "$new" -v "$new:$new:ro" \
		-v "$out:/out" -e EPT_FILES="target:/" || {
		log "ERROR: cannot collect ELKS's files, see $WORK/elkstree.log"
		return 1
	}
	chown -R "$(id -u):$(id -g)" "$out" || return 1
	size=$(du -sb "$out" | cut -f1)
	if [ "$size" -gt "$OUT_LIMIT" ]; then
		log "ERROR: ELKS's files have $size bytes, more than OUT_LIMIT=$OUT_LIMIT"
		return 1
	fi
	eptrepo tree "$out/1" "$REPO/elks" > /dev/null || { log "ERROR: cannot publish $REPO/elks"; return 1; }
	echo "$cur" > "$WORK/elkstree.commit"
	wipe "$new"
	wipe "$out"
	log "ELKS ${cur:0:7} files published: $(find "$REPO/elks" -path "$REPO/elks/.sum" -prune -o -type f -print | wc -l) files"
}

# Make sure sandboxes can be started and see $WORK where this script does
check_sandbox()
{
	local mark=$WORK/.sandbox-check token got
	docker version > /dev/null 2>&1 || {
		log "ERROR: cannot run docker; mount /var/run/docker.sock into the builder"
		return 1
	}
	token=$$-$RANDOM-$(date +%s)
	echo "$token" > "$mark" && chmod 644 "$mark"
	got=$(docker run --rm --network none -v "$mark:/check:ro" "$IMAGE" cat /check 2>&1)
	if [ "$got" != "$token" ]; then
		log "ERROR: a sandbox cannot read $mark: mount WORK at the same path on the host as in the builder, and build the image $IMAGE"
		log "docker said: $(echo "$got" | head -3)"
		return 1
	fi
}

# The ELKS tree and toolchain that builds use: $WORK/toolchain/<commit> holds
# elks/, the ELKS tree with its libc built, and ia16-elf/, the toolchain's
# /usr/ia16-elf with that libc installed. $WORK/toolchain/current names it.
toolchain() { echo "$WORK/toolchain/$(cat "$WORK/toolchain/current" 2>/dev/null)"; }

# Make a new toolchain directory when ELKS has changed. The ELKS libc is built
# in a sandbox; git only runs out here, and never again on a tree that was built.
update_elks()
{
	local head cur new tc dir
	head=$(git ls-remote "$ELKS_GIT" HEAD 2>/dev/null | cut -f1)
	cur=$(cat "$WORK/toolchain/current" 2>/dev/null)
	if [ -z "$head" ]; then
		[ -n "$cur" ] || { log "ERROR: cannot reach $ELKS_GIT"; return 1; }
		log "warning: cannot reach $ELKS_GIT, using ELKS ${cur:0:7}"
		return 0
	fi
	# up to date, unless Open Watcom is installed and its libc is missing
	[ "$head" = "$cur" ] && [ -d "$WORK/toolchain/$cur/ia16-elf" ] &&
		{ [ ! -x "$WATCOM/binl64/owcc" ] || [ -f "$WORK/toolchain/$cur/elks/libc/libcl.lib" ]; } && return 0
	new=$WORK/toolchain/new
	wipe "$new" || return 1
	mkdir -p "$new"
	git clone -q --depth 1 "$ELKS_GIT" "$new/elks" || { log "ERROR: cannot clone ELKS"; return 1; }
	head=$(git -C "$new/elks" rev-parse HEAD)
	log "building ELKS libc at ${head:0:7}"
	mkdir -p "$new/sysroot"
	cp -a /usr/ia16-elf "$new/sysroot/ia16-elf" || return 1
	chown -R "$SANDBOX_UID:$SANDBOX_UID" "$new" || return 1
	: > "$WORK/elks-libc.log"
	# installed with DESTDIR=/sysroot, the library goes to /sysroot/ia16-elf
	sandbox elks "$WORK/elks-libc.log" '
		set -e
		cd "$ELKS"
		[ -f .config ] || cp ibmpc-1440.config .config
		make -s include/autoconf.h
		make -s -C elks/tools all	# elf2elks, needed to link
		make -s libc
		make -s -C libc DESTDIR=/sysroot install
	' -v "$new/elks:$ELKS" -v "$new/sysroot:/sysroot" || {
		log "ERROR: ELKS libc build failed, see $WORK/elks-libc.log"
		tail -20 "$WORK/elks-libc.log" | cut -c1-200
		return 1
	}
	# Open Watcom large-model libc (libcl.lib), for packages built with owcc.
	# A failure here only affects those packages, so it is not fatal.
	: > "$WORK/elks-owlibc.log"
	sandbox elks-ow "$WORK/elks-owlibc.log" '
		[ -x "$WATCOM/binl64/owcc" ] || exit 0
		cd "$ELKS/libc" && PATH=$WATCOM/binl64:$PATH make -s -f watcom.mk MODEL=l
	' -v "$new/elks:$ELKS" || {
		log "ERROR: Open Watcom libc build failed, see $WORK/elks-owlibc.log"
		tail -20 "$WORK/elks-owlibc.log" | cut -c1-200
	}
	mv "$new/sysroot/ia16-elf" "$new/ia16-elf" && wipe "$new/sysroot" || return 1
	# builds only read it; no sandbox user may change it from now on
	chown -R "$(id -u):$(id -g)" "$new" || return 1
	tc=$WORK/toolchain/$head
	wipe "$tc" || return 1
	mv "$new" "$tc" || return 1
	echo "$head" > "$WORK/toolchain/current.new" && mv "$WORK/toolchain/current.new" "$WORK/toolchain/current"
	for dir in "$WORK"/toolchain/*/; do
		dir=${dir%/}
		[ "$dir" = "$tc" ] || wipe "$dir"
	done
	log "ELKS libc ${head:0:7} ready"
}

# With RECIPES_GIT set, clone or update that repository and read recipes from it.
# If the pull fails, the last copy that was fetched is used.
update_recipes()
{
	local dir=$WORK/recipes
	[ -n "$RECIPES_GIT" ] || return 0
	if [ ! -d "$dir/.git" ]; then
		git clone -q "$RECIPES_GIT" "$dir" || { log "ERROR: cannot clone recipes from $RECIPES_GIT"; return 1; }
	elif ! { git -C "$dir" fetch -q origin && git -C "$dir" reset -q --hard '@{upstream}'; }; then
		log "warning: recipes update failed, using the existing copy"
	fi
	RECIPES=$dir${RECIPES_SUBDIR:+/$RECIPES_SUBDIR}
	[ -d "$RECIPES" ] || { log "ERROR: $RECIPES_SUBDIR not found in the recipes repository"; return 1; }
	log "recipes at $(git -C "$dir" rev-parse --short HEAD): $(ls "$RECIPES" | grep -c '\.pkg$') packages"
}

# fetch_files <name>: download the recipe's FETCH files to $WORK/fetch, named
# by their SHA-256, unless they are there already. Sets FETCHED to
# "<sha256> <path>" lines and FETCH_MOUNTS to the docker options that show the
# files to the sandbox, which copies them into place.
fetch_files()
{
	local name=$1 url sum dest file got
	local -
	set -f				# FETCH is split into words, never expanded
	FETCHED= FETCH_MOUNTS=()
	# shellcheck disable=SC2086
	set -- $FETCH
	if [ $(($# % 3)) -ne 0 ]; then
		log "ERROR: $name: FETCH must be <url> <sha256> <path> triples"
		return 1
	fi
	while [ $# -gt 0 ]; do
		url=$1 sum=$2 dest=$3
		shift 3
		case "$url" in
		https://*) ;;
		*) log "ERROR: $name: FETCH $url: only https:// URLs"; return 1;;
		esac
		case "$sum" in
		*[!0-9a-f]*) sum=;;
		esac
		if [ ${#sum} -ne 64 ]; then
			log "ERROR: $name: FETCH $url: $2 is not a SHA-256 (64 lowercase hex digits)"
			return 1
		fi
		case "/$dest/" in
		//*|*//*|*/../*|*/./*) log "ERROR: $name: FETCH $dest: must be a relative path in the checkout"; return 1;;
		esac
		file=$WORK/fetch/$sum
		if [ ! -f "$file" ]; then
			log "$name: fetching $url"
			mkdir -p "$WORK/fetch"
			if ! curl -fsSL --proto =https --proto-redir =https --max-time 600 \
					--max-filesize "$FETCH_LIMIT" -o "$file.part" "$url"; then
				rm -f "$file.part"
				log "ERROR: $name: cannot download $url"
				return 1
			fi
			got=$(sha256sum "$file.part" | cut -d' ' -f1)
			if [ "$got" != "$sum" ]; then
				rm -f "$file.part"
				log "ERROR: $name: $url has SHA-256 $got, the recipe expects $sum"
				return 1
			fi
			chmod 644 "$file.part" && mv "$file.part" "$file" || return 1
		fi
		FETCHED+="$sum $dest"$'\n'
		FETCH_MOUNTS+=(-v "$file:/ept/fetch/$sum:ro")
	done
}

# check_out <name> <dir>: what the build left in <dir>/1, <dir>/2, ... for the
# FILES pairs must be plain files or directories, and not too big
check_out()
{
	local name=$1 out=$2 n=0 pair p size
	for pair in $FILES; do
		n=$((n + 1))
		p=$out/$n
		if [ -L "$p" ] || { [ ! -f "$p" ] && [ ! -d "$p" ]; }; then
			log "ERROR: $name: build did not produce ${pair%%:*}"
			return 1
		fi
		if [ -d "$p" ] && [ -z "$(find "$p" \( -type f -o -type l \) | head -1)" ]; then
			log "ERROR: $name: ${pair%%:*} contains no files"
			return 1
		fi
	done
	size=$(du -sb "$out" | cut -f1)
	if [ "$size" -gt "$OUT_LIMIT" ]; then
		log "ERROR: $name: the files to publish have $size bytes, more than OUT_LIMIT=$OUT_LIMIT"
		return 1
	fi
}

# What a sandbox runs to build: put the FETCH files in place, then BUILD.
# BUILD runs as before, so its exit status is that of its last command.
BUILD_SCRIPT='
printf "%s" "$EPT_FETCHED" | while read -r sum dest; do
	[ -n "$sum" ] || continue
	mkdir -p "$(dirname "$dest")" && cp "/ept/fetch/$sum" "$dest" || exit 1
done || { echo "ept-build: cannot put the FETCH files in place"; exit 1; }
eval "$EPT_BUILD"'

# What a sandbox runs to check out a project's commit ($EPT_COMMIT of the
# builder's clone $EPT_SRC, mounted read-only) into its fresh build directory:
# git writes the project's files, symlinks included, only in here. The clone
# belongs to the builder, so it is named a safe directory, in the sandbox's
# own throwaway $HOME (git only takes that setting from a user's config).
CHECKOUT_SCRIPT='
set -e
git config --global safe.directory "$EPT_SRC/.git"
git config --global --add safe.directory "$EPT_SRC"
g() { git -c core.hooksPath=/dev/null -c protocol.allow=never \
	-c protocol.file.allow=always -c core.fsmonitor=false "$@"; }
g -c init.defaultBranch=ept init -q
g fetch -q --tags "$EPT_SRC" "+refs/remotes/origin/*:refs/remotes/origin/*"
g checkout -q --detach "$EPT_COMMIT"'

# What a second sandbox runs to collect the files to publish into /out/<n>,
# one for each FILES pair. A symlink given in FILES is copied as what it
# points to, here in the sandbox; symlinks inside a directory stay links,
# which eptrepo resolves within the package.
STAGE_SCRIPT='
n=0
for pair in $EPT_FILES; do
	n=$((n + 1))
	from=${pair%%:*}
	if [ -d "$from" ]; then
		cp -RH --preserve=mode "$from" "/out/$n" || exit 1
	elif [ -f "$from" ] && [ -s "$from" ]; then
		cp -L --preserve=mode "$from" "/out/$n" || exit 1
	else
		echo "ept-build: build did not produce $from"
	fi
done'

# build_one <name> <git ref> <version> <repo dir>
# Build in a fresh copy of the commit, in a sandbox, then publish what FILES names.
build_one()
{
	local name=$1 ref=$2 version=$3 repo=$4 src=$WORK/git/$1 tree=$WORK/build/$1 out=$WORK/out/$1
	local logf=$WORK/log/$1.log tc commit args=() pair n=0
	log "$name: building $version from $ref"
	tc=$(toolchain)
	[ -d "$tc/ia16-elf" ] || { log "ERROR: no ELKS toolchain yet"; return 1; }
	commit=$(git -C "$src" rev-parse --verify -q "$ref^{commit}") || { log "ERROR: $name: no commit $ref"; return 1; }
	fetch_files "$name" || return 1
	wipe "$tree" && wipe "$out" || return 1
	mkdir -p "$tree" "$out" && chown "$SANDBOX_UID:$SANDBOX_UID" "$tree" "$out" || return 1
	: > "$logf"
	# a copy made with fetch, which never shares files with $src, in a sandbox
	sandbox "$name-checkout" "$logf" "$CHECKOUT_SCRIPT" -w "$tree" -v "$tree:$tree" -v "$src:$src:ro" \
		-e EPT_SRC="$src" -e EPT_COMMIT="$commit" || {
		log "ERROR: $name: cannot check out $ref, see $logf"
		tail -5 "$logf" | cut -c1-200
		return 1
	}
	if ! sandbox "$name" "$logf" "$BUILD_SCRIPT" -w "$tree" -v "$tree:$tree" \
			-v "$tc/elks:$ELKS:ro" -v "$tc/ia16-elf:/usr/ia16-elf:ro" "${FETCH_MOUNTS[@]}" \
			-e EPT_BUILD="$BUILD" -e EPT_FETCHED="$FETCHED"; then
		log "ERROR: $name $version build failed, see $logf"
		tail -15 "$logf" | cut -c1-200
		return 1
	fi
	# the build's processes are gone now; collect the files in a new sandbox
	if ! sandbox "$name-files" "$logf" "$STAGE_SCRIPT" -w "$tree" -v "$tree:$tree:ro" -v "$out:/out" \
			-e EPT_FILES="$FILES"; then
		log "ERROR: $name $version: cannot collect the files to publish, see $logf"
		tail -5 "$logf" | cut -c1-200
		return 1
	fi
	# the files are the builder's now, so nothing running as the sandbox user can change them
	chown -R "$(id -u):$(id -g)" "$out" || return 1
	check_out "$name" "$out" || return 1
	for pair in $FILES; do
		n=$((n + 1))
		args+=("$out/$n" "${pair#*:}")
	done
	mkdir -p "$repo"
	eptrepo add ${SKIP:+-s} ${DESC:+-d "$DESC"} ${REPLACES:+-r "$REPLACES"} -e "$tc/elks" \
		"$repo" "$name" "$version" "${args[@]}" || return 1
	log "$name $version published to $repo"
	wipe "$tree"
	wipe "$out"
}

# The fields a recipe may set
RECIPE_FIELDS="GIT BUILD FILES FETCH BRANCH STABLE STABLE_TAG SKIP DESC REPLACES"

# read_recipe <file>: set the recipe's fields without running it. A recipe is
# comments and KEY=value lines; a value is a word, or in "..." or '...' (which
# may span lines). Values are taken as written: nothing in them is expanded
# here, and only BUILD, which runs in the sandbox, may contain $.
read_recipe()
{
	local f=$1 line key= val q rest n=0 seen=" "
	local -
	set -f
	# shellcheck disable=SC2034  # the fields are used by the caller
	GIT= BUILD= FILES= FETCH= BRANCH= STABLE= STABLE_TAG= SKIP= DESC= REPLACES=
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		if [ -n "$key" ]; then                  # inside a quoted value
			if [[ $line == *"$q"* ]]; then
				[[ $line == *"$q" && ${line%"$q"} != *"$q"* ]] ||
					{ log "ERROR: $f:$n: text after the closing quote"; return 1; }
				val+=$'\n'${line%"$q"}
				setfield "$f" "$key" "$val" || return 1
				key=
			else
				val+=$'\n'$line
			fi
			continue
		fi
		[[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
		[[ $line =~ ^([A-Z_]+)=(.*)$ ]] || { log "ERROR: $f:$n: not a comment or KEY=value line"; return 1; }
		key=${BASH_REMATCH[1]} rest=${BASH_REMATCH[2]}
		case " $RECIPE_FIELDS " in
		*" $key "*) ;;
		*) log "ERROR: $f:$n: $key is not a recipe field"; return 1;;
		esac
		case "$seen" in *" $key "*) log "ERROR: $f:$n: $key is set twice"; return 1;; esac
		seen+="$key "
		case "$rest" in
		\"*|\'*)
			q=${rest:0:1} rest=${rest:1}
			if [[ $rest == *"$q"* ]]; then
				[[ $rest == *"$q" && ${rest%"$q"} != *"$q"* ]] ||
					{ log "ERROR: $f:$n: text after the closing quote"; return 1; }
				setfield "$f" "$key" "${rest%"$q"}" || return 1
				key=
			else
				val=$rest
			fi;;
		*)
			[[ $rest =~ ^[A-Za-z0-9._/:@+=-]*$ ]] ||
				{ log "ERROR: $f:$n: quote a value with spaces or other characters"; return 1; }
			setfield "$f" "$key" "$rest" || return 1
			key=;;
		esac
	done < "$f"
	[ -z "$key" ] || { log "ERROR: $f: the quote of $key is never closed"; return 1; }
	check_recipe "$f"
}

# setfield <file> <key> <value>
setfield()
{
	case "$3" in
	*[\`\\]*) log "ERROR: $1: $2 contains \` or \\"; return 1;;
	esac
	if [ "$2" != BUILD ]; then
		case "$3" in *'$'*) log "ERROR: $1: only BUILD may contain \$"; return 1;; esac
	fi
	printf -v "$2" '%s' "$3"
}

# check_recipe <file>: the fields have the form the builder needs
check_recipe()
{
	local f=$1 pair from to v
	local -
	set -f
	if [ -z "$GIT" ] || [ -z "$BUILD" ] || [ -z "$FILES" ]; then
		log "ERROR: $f must set GIT, BUILD and FILES"
		return 1
	fi
	case "$GIT" in
	https://[A-Za-z0-9]*) ;;
	file:///[A-Za-z0-9]*) [ "$EPT_ALLOW_FILE_GIT" = 1 ] || { log "ERROR: $f: GIT must be an https:// URL"; return 1; };;
	*) log "ERROR: $f: GIT must be an https:// URL"; return 1;;
	esac
	[[ $GIT =~ ^[A-Za-z0-9._~:/?#@%+=-]+$ ]] || { log "ERROR: $f: GIT has characters a URL does not need"; return 1; }
	for v in BRANCH STABLE_TAG; do
		if [ -n "${!v}" ] && { [[ ! ${!v} =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ ${!v} == *..* ]]; }; then
			log "ERROR: $f: $v must be a branch or tag name"
			return 1
		fi
	done
	case "$STABLE" in ""|no) ;; *) log "ERROR: $f: STABLE is no or not set"; return 1;; esac
	case "$SKIP" in ""|yes) ;; *) log "ERROR: $f: SKIP is yes or not set"; return 1;; esac
	case "$DESC" in *$'\n'*) log "ERROR: $f: DESC must be one line"; return 1;; esac
	[[ $REPLACES =~ ^[A-Za-z0-9._+\ -]*$ ]] || { log "ERROR: $f: REPLACES is package names"; return 1; }
	for pair in $FILES; do
		from=${pair%%:*} to=${pair#*:}
		if [ "$from" = "$pair" ] || [[ ! $from =~ ^[A-Za-z0-9._/+-]+$ ]] || [[ ! $to =~ ^/[A-Za-z0-9._/+-]*$ ]]; then
			log "ERROR: $f: FILES entry $pair is not <path in the build>:<absolute path>"
			return 1
		fi
	done
}

# build_recipe <file> [force]
build_recipe()
{
	local recipe=$1 force=$2 name src tag head version dir
	name=$(basename "$recipe" .pkg)
	case "$name" in
	""|*[!A-Za-z0-9._+-]*|.*) log "ERROR: $recipe: bad package name"; return 1;;
	esac
	read_recipe "$recipe" || return 1
	# the builder's own clone: only fetched and read, never built in
	src=$WORK/git/$name
	if [ ! -d "$src/.git" ]; then
		timeout "$GIT_TIMEOUT" git clone -q --no-checkout -- "$GIT" "$src" ||
			{ log "ERROR: $name: cannot clone $GIT"; wipe "$src"; return 1; }
	else
		timeout "$GIT_TIMEOUT" git -C "$src" fetch -q --tags --prune origin || { log "ERROR: $name: fetch failed"; return 1; }
	fi

	# stable: newest release tag. Only plain versions qualify, so pre-release
	# tags (v0.5dev2, v0.3-dev1, v1.0rc1, ...) only reach users as nightlies.
	tag=$(git -C "$src" tag --sort=-v:refname | grep -E '^v?[0-9]+(\.[0-9]+)*$' | head -1)
	if [ "$STABLE" != no ] && [ -n "$STABLE_TAG" ]; then
		git -C "$src" rev-parse --verify --quiet "refs/tags/$STABLE_TAG^{commit}" >/dev/null || {
			log "ERROR: $name: stable tag $STABLE_TAG does not exist"
			return 1
		}
		tag=$STABLE_TAG
	fi
	if [ "$STABLE" = no ]; then
		:
	elif [ -n "$tag" ]; then
		version=${tag#v}
		if [ -n "$force" ] || [ "$(cat "$REPO/pool/$name/VERSION" 2>/dev/null)" != "$version" ]; then
			build_one "$name" "$tag" "$version" "$REPO" || FAILED+=("$name $version")
		fi
	else
		log "$name: no release tags yet, only publishing nightlies"
	fi

	# nightly: head of the branch
	head=origin/${BRANCH:-HEAD}
	version=$(git -C "$src" log -1 --abbrev=7 --format=%h "$head") || return 1
	if [ -n "$force" ] || [ "$(cat "$REPO/nightly/pool/$name/VERSION" 2>/dev/null)" != "$version" ]; then
		build_one "$name" "$head" "$version" "$REPO/nightly" || FAILED+=("$name $version (nightly)")
	fi

	# a description can change without a new build; build_all makes the lists after this
	for dir in "$REPO/pool/$name" "$REPO/nightly/pool/$name"; do
		[ -d "$dir" ] || continue
		if [ -n "$DESC" ]; then
			echo "$DESC" > "$dir/DESC"
		else
			rm -f "$dir/DESC"
		fi
	done
}

# build_all [<name> | --all]: build what changed, the recipe named, or with
# --all every recipe, each even if nothing changed
build_all()
{
	local recipe f
	FAILED=()
	mkdir -p "$WORK/git" "$WORK/log" "$REPO/pool" "$REPO/nightly/pool"
	check_sandbox || return 1
	update_elks || return 1
	update_elkstree || log "warning: ELKS's own files not updated"
	update_recipes || return 1
	if [ "$1" = --all ]; then
		log "rebuilding every recipe"
		for recipe in "$RECIPES"/*.pkg; do	# a recipe that stops early (no clone, ...)
			[ -f "$recipe" ] && { build_recipe "$recipe" force ||
				FAILED+=("$(basename "$recipe" .pkg) (see the log above)"); }
		done
	elif [ -n "$1" ]; then
		build_recipe "$RECIPES/$1.pkg" force
	else
		for recipe in "$RECIPES"/*.pkg; do
			[ -f "$recipe" ] && build_recipe "$recipe"
		done
	fi
	# keep both indexes valid even when there are no packages yet
	eptrepo index "$REPO" > /dev/null
	eptrepo index "$REPO/nightly" > /dev/null
	# the home page; EPT_URL is the address it shows, the recipes give the
	# project links and recipes/mirrors the other repositories
	eptrepo html "$REPO" "$RECIPES" > /dev/null
	if [ "$1" = --all ]; then
		if [ ${#FAILED[@]} -eq 0 ]; then
			log "rebuild finished: every build passed"
		else
			log "rebuild finished: ${#FAILED[@]} builds failed:"
			for f in "${FAILED[@]}"; do log "  $f"; done
		fi
	fi
}

# remove_pkgs <name> ...: unpublish packages and drop the builder's clone and log
remove_pkgs()
{
	local name
	[ $# -gt 0 ] || { log "ERROR: remove: no package named"; return 1; }
	update_recipes || return 1	# for the warning and the home page
	eptrepo remove "$REPO" "$@" || return 1
	for name; do
		wipe "$WORK/git/$name"
		rm -f "$WORK/log/$name.log"
		[ -f "$RECIPES/$name.pkg" ] &&
			log "WARNING: $RECIPES/$name.pkg still exists: the next build publishes $name again"
	done
	eptrepo html "$REPO" "$RECIPES" > /dev/null
}

# Run one build cycle while holding $WORK/build.lock. The container's own
# "loop" and a manual "exec ... once" would otherwise run at the same time,
# racing on git checkouts and on the repository files.
locked()
{
	mkdir -p "$WORK"
	(
		flock -n 9 || { log "another build is running, waiting for it"; flock 9; }
		"$@"
	) 9> "$WORK/build.lock"
}

case "$1" in
once)	locked build_all "$2";;
rebuild-all)
	locked build_all --all;;
remove)	shift; locked remove_pkgs "$@";;
loop)	while :; do
		locked build_all
		log "sleeping $INTERVAL seconds"
		sleep "$INTERVAL"
	done;;
*)	sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 1;;
esac
