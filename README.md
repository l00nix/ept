# ept - ELKS Package Tool

A small package manager for [ELKS](https://github.com/ghaerr/elks). It downloads programs from a plain HTTP repository, verifies them, and keeps them up to date.

There are two builds, and both install as `/bin/ept`: the full ept (about 11K), and [tiny ept](#usage-tiny-ept) (about 7K) for floppy systems. They share the same package lists and installed list, so you can switch between them at any time.

### Usage: full ept
```
ept list [-n]                 show available and installed packages
ept search [-n] [<text>]      find packages by name or description
ept install [-n] [-r] <pkgs>  install or update packages
ept install <path>            install ELKS's own file, e.g. bin/ls
ept update                    update everything installed
ept remove <pkgs>             remove packages
  -n  use the nightly builds (development builds, for testing)
  -r  fetch every file of the packages again, changed or not
```

Every command but `remove` fetches the package list first, so it never works from a stale one. If a repository cannot be reached, `list` and `search` show the list saved from last time. Packages that were not in the saved list are announced with a `New package:` line each.

`search` shows each package with its one line description, or only those with `<text>` in the name or description, in any case. `list` shows the version: `[1.0]` if it is installed, `[1.0]>1.1` if there is an update, or `[d25d1ab] 1.1` if it was installed from the other channel (the installed version is cut short when it does not fit). Then comes the description, on the same line. Both read the descriptions from the package list, so they need no extra download; a repository that has none just shows the names.

`install` shows how much space and how many files it needs, next to the free space and free files (inodes) on the root filesystem, and asks `[Y/n]` once for all the packages named. Scripts answer by piping: `echo | ept install <pkg>`. Sizes, here and in `list` and `update`, count each file as a whole number of 1K blocks, as it takes on disk.

A new version of a package only downloads the files that changed, and a package with nothing to download is reported as up to date without asking. `ept` goes by its record of what it installed, so a file that was damaged or replaced afterwards is not noticed; `install -r` fetches every file of the package again.

`update` updates everything installed. It fetches the package lists (the nightly ones too, if anything nightly is installed), shows what would change, and asks once:
```
fetch    [1.0]>1.1       10K
cowsay   [000000]>fd42a87 1K
Install 11K, 2 files (396K, 11 files free)? [Y/n]
```

`-n` uses the nightly builds: development builds of each project's latest code, rebuilt as it changes, for developers and the people testing for them. They can be unfinished or broken, and most users never need them. A package installed with `-n` stays on the nightly channel for `update` until it is installed again without `-n`.

`install` with a path (anything with a `/` in it, like `bin/ls` or `/bin/ls`) installs that file of ELKS itself, from a build of ELKS's latest code that the repository keeps (all of ELKS's own programs and files, as on its hard disk images). First it fetches each path's MD5 and size, which also refuses a path the repository does not have before anything changes; the sizes go into the one question `install` asks, together with any packages. The file is then downloaded and checked against its MD5 and size like a package's, and replaces the old one in place, keeping its mode (new files under `bin/` are executable). It is not recorded: ELKS's files belong to no package, so `list`, `update` and `remove` leave them alone. It is a quick way to get a fix from ELKS's latest code without writing a new image. Packages and paths can be mixed in one command, and paths alone fetch no package list. `-n` makes no difference for paths.

While a file downloads, a bar fills with one `#` per sixteenth of it. Files a new version no longer has are deleted. A file belongs to the package that installed it last, so removing one package never deletes a file another package has taken over.

### Usage: tiny ept
```
ept list                 show available and installed packages
ept install <pkgs>       install or update packages
ept install <path>       install ELKS's own file, e.g. bin/ls
ept remove <pkgs>        remove packages
```

Tiny ept is the full ept cut down to fit a floppy. It is under 7,168 bytes, so it takes 7 blocks on a MINIX floppy.

- `ept install tinyept` replaces the full ept with tiny ept. Both install `/bin/ept` and the man page `/lib/man1/ept.1`, so the files simply move from one package to the other: afterwards `ept` is no longer installed, and there is nothing to remove.
- `ept install ept` brings the full ept back.

It works like the full ept, except:

- It only uses `http://ept-repo.com`; `/etc/ept.cfg` is not read.
- There is no `search`, and no `New package:` notices.
- `list` leaves out installed packages that the repository no longer has (the full ept shows them with `-`).
- Its usage is in `man ept`; given wrong arguments or any option it only says `see man ept`.
- It prints `...` while it fetches, installs or removes, and reports errors as codes (`ept: e5`); `man ept` lists them under DIAGNOSTICS.
- It does not check `#min` (see [Repository format](#repository-format)), so it never updates itself.
- There is no `update`. To update everything, run `ept list` and `ept install` the packages that show `[<installed version>]><newer version>`.
- There is no `-n`: it only uses the stable builds. For nightlies, `ept install ept` first.
- There is no `-r`, because `install` downloads every file of the package every time, including files that did not change.
- A dropped download starts over instead of resuming, and is tried again right away instead of after 5 seconds, up to 3 tries in all.

### On ELKS

- Build: `make` for the full ept or `make tinyept` for tiny ept, then copy the result to `/bin/ept`. Both come from `ept.c`; tiny ept is the same source built with `-DTINY`. Both need `ia16-elf-gcc` with the ELKS libc, including its regparmcall variant (`-mregparmcall`), which the ELKS libc build makes.
- Repository: defaults to `http://ept-repo.com` (`http://ept.samwarr.dev` before 1.10, still served). To use others, put `REPO=http://host[:port][/path]` lines in `/etc/ept.cfg`, where host is a name (looked up with DNS) or an IP address; see [Repositories](#repositories).
- State: `/etc/ept/index` and `/etc/ept/nindex` are the package lists (`index.1`, `nindex.1` and so on for extra repositories), `/etc/ept/inst` records what is installed.
- Networking must be up first (`net start`).

Every download is checked against the size and MD5 in the package list before it replaces anything. **ELKS has no TLS, so this catches corruption, not tampering.** A download that stalls for 10 seconds, or whose connection drops, is tried again. The full ept resumes it from where it stopped, which matters on slow serial (SLIP) links, and keeps going for as long as each try gets further; it gives up after 3 tries in a row that get nothing more. It waits 5 seconds between tries, so that ELKS networking has time to free the connections of the failed ones. A server that does not support resuming sends the whole file again, and ept starts it over. If an install stops partway, the files fetched so far stay in place; run the same `ept install` again to finish it.

### Repositories

Every `REPO=` line in `/etc/ept.cfg` is a repository, up to 8 of them. Without the file, or without a `REPO=` line in it, `http://ept-repo.com` is used. To add a repository, create it with the primary first, as in the example [`ept.cfg`](ept.cfg).

**Every repository you list can install and replace files anywhere on the system, so only add ones you trust.**

- The first repository is the primary. Only it can update `ept` itself: the `ept` package and the file `/bin/ept` are never taken from another one.
- The others are extras, for things like a maintainer's test builds. For any other package a later line overrides an earlier one, so add extras below the primary.
- Packages are matched by name only. A build published under the same name as a package of another repository replaces it; to have it installed next to the original, give it its own name and its own file paths, e.g. `lua-test` in `/bin/lua-test`.
- Where a package comes from is not remembered. Add a repository that has a different build of something installed and `ept update` offers that build; take the line out again and it offers the previous one.
- A repository that cannot be reached, or has no nightly builds when `-n` is used, is skipped for that run. So is an extra one that needs a newer `ept`.

### Repository format

```
<repo>/index                    package list for tagged releases
<repo>/pool/<name>/VERSION      version, one word
<repo>/pool/<name>/DESC         description, one line (optional)
<repo>/pool/<name>/<dest>       each file at its install path, e.g. pool/lua/bin/lua
<repo>/nightly/...              same layout again for nightly builds
```

A project without tags only gets nightlies.

Each index line is `name version md5 size mode dest`; the file starts with `#ept1` and ends with `#end`. A `#d <name> <description>` line after a package's files gives its description. A `#min <version>` line names the oldest `ept` that can use the repository. When the first repository asks for a newer one, the full ept installs the `ept` package before anything else and stops; run the command again and the new ept carries it out. Only the major and minor numbers are compared. The version comes from `MINEPT` in `server/eptrepo`. `server/eptrepo` maintains it:

```
eptrepo add [-s] [-d <text>] [-r <names>] [-e <elks>] <repo> <name> <version> <file> <dest> [<file> <dest> ...]
eptrepo remove <repo> <name> ...
eptrepo tree <dir> <dest>
eptrepo index <repo>
eptrepo html <repo>
```

If `<file>` is a directory, everything in it is added below `<dest>`, so a whole tree is one pair, e.g. `eptrepo add repo c86 1.0 target /`. Recipes take the same form in `FILES`, e.g. `include:/usr/include`. A symlink is published as a copy of what it points to. The target is looked up inside the package, as it will be on ELKS: a link to `/lib/x` gets the package's `/lib/x`, never a file of the build host.

A package is refused, and the old one left as it was, if it has files that cannot be published: symlinks to something that is not in the package, or names with characters other than letters, digits and `. _ + -`. With `-s` (`SKIP=yes` in a recipe) those files are reported and skipped instead.

A package is also refused if it would install a file that another package installs, in either channel, or, with `-e <elks>` (an ELKS source tree; the builder passes its own), a file ELKS itself installs. ELKS's files come from its `elkscmd/Applications`, `elkscmd/ExtApplications` and root filesystem template, for every image size. `-r "<names>"` (`REPLACES="..."` in a recipe) names the packages whose files it may install over on purpose, and `elks` allows ELKS's own files: `ept` and `tinyept` both install `/bin/ept` and name each other and `elks`. The check is one way, so two packages that share files both need to name each other.

`-d` (`DESC="..."` in a recipe) sets the description that `ept list` and `ept search` show. It is at most 50 characters, so it fits on the package's line in `ept list`; the index cuts a longer one there. Without `-d` a package keeps the description it had.

`eptrepo remove` takes packages out of `<repo>` and its `nightly/`, and makes both indexes again. Deleting a recipe does not unpublish its package; on the build server run `ept-build remove <name>` after the deletion is pushed, which also drops the builder's clone and log. `ept list` then shows the package as gone (`-`) for anyone who has it installed; their copy keeps working until `ept remove`.

`eptrepo tree` publishes a directory as plain files in `<dest>`, replacing it once complete; the builder uses it for ELKS's own files in `<repo>/elks`. Symlinks, names and files are treated as for `add`. Each file's MD5 and size go in `<dest>/.sum/<path>`, as `<md5> <size>`, which ept checks the file against.

`eptrepo index` builds the list from whatever is in `pool/`, so a package can also be maintained by hand: copy the files to `pool/<name>/`, write `pool/<name>/VERSION` (and `DESC` if you like), and run `eptrepo index <repo>`.

`eptrepo html` writes `<repo>/index.html`, the home page a browser gets at `/`: how to get started, the commands, and every package with its release and nightly versions. It is plain HTML that old browsers like ELKSWeb can show. The builder rewrites it after every build cycle; set `EPT_URL` to the address people should use for the repository (default `http://ept-repo.com`).

### Adding a package

Open a pull request that adds `recipes/<name>.pkg`, a few `KEY=value` lines:

```
DESC="Says hello"
GIT=https://github.com/you/hello.git
BUILD='ELKS="$ELKS" sh build.sh'
FILES="build/hello:/bin/hello"
```

- The builder reads a recipe, it never runs it. Only the fields listed at the top of `server/build.sh` are allowed, each set once; a value is a plain word or is quoted (`"..."` or `'...'`, which may span lines), and is taken as written. Only `BUILD` may contain `$`, and none may contain `` ` `` or `\`. `GIT` must be an `https://` URL. A recipe the builder cannot read is refused, and its log says which line.
- `BUILD` runs in the checkout with the ELKS tree in `$ELKS` and `ia16-elf-gcc` on the path. It runs offline: list anything it has to download in `FETCH` (see below).
- `FILES` maps what the build made to where it goes on ELKS. Keep file names 8.3, so they work on FAT. A file another package or ELKS already installs is refused unless `REPLACES` names that package (or `elks`).
- Think small. Install as few files as you can and give commands names users would guess. Use what ELKS already has rather than adding helpers. Many people run ELKS from floppies, where every file costs blocks and inodes.
- Have your program print a short usage message (`-h`, or when it is run wrong) that works on every system. A package that needs more can ship one man page, `/lib/man1/<name>.1`, covering all its commands. Name it after the command when the package installs one well-known command, since that's what users will type after running it (`man ssh` for the `ssh` package, `man web` for ELKSWeb's `web`), or after the package when it installs a set of commands (`man picomem` for `pmconfig`, `pmstat` and the rest). ELKS's `man` shows it on 1440k and larger systems. Only a program complex enough to need its own page gets one. Write it with the plain `-man` macros (`.TH`, `.SH`, `.B`, `.I`, `.TP`; no `tbl` or `-mdoc`) and leave it uncompressed: the compressed name, `<package>.1.Z`, is not 8.3, and ELKS cannot create it on FAT.
- Stable builds come from your newest version tag (`v1.2`, `1.2.3`), and nightlies from the head of your default branch, or `BRANCH`. Users install the stable builds: tag a release once your program works, and tag again for each fix or feature they should get. Nightlies (`ept install -n`) are for you and anyone you ask to test, not for users. `STABLE=no` publishes nightlies only, for a project that has no working release yet.
- The builder checks for new tags, commits and recipes every hour.

Every field is described at the top of `server/build.sh`.

#### Recipe checklist

Before a recipe is merged, check that:

- The project has a license- Its repository has a license file, so the ept repository may hand out its builds. The same goes for anything `FETCH` downloads.
- No license files are installed- `FILES` leaves out `LICENSE`, `COPYING` and the like because many people run ELKS from floppies, and the licenses stay with the source.
- Any usage of `REPLACES` is justified- It is only set where the package installs files of another package or of ELKS on purpose, such as `ept` and `tinyept`, or a newer build of an app ELKS ships. The builder refuses overlaps it isn't told about.
- The build is safe- `BUILD` and the scripts it runs only build the project from its own source. Anything else it needs is in `FETCH`, pinned to an exact version with its SHA-256.
- File names are 8.3- so they work on FAT.
- It installs as few files as it needs- The program and what it can't run without, no READMEs or release notes.
- Documentation is a usage message or one man page- named after the command if the package installs one well-known command (`/lib/man1/ssh.1`), or after the package if it installs a set of commands (`/lib/man1/picomem.1`), instead of text files or a page per command.
- Other files go in one `/lib` directory- named like the man page (`/lib/ssh/`, `/lib/picomem/`), or the path ELKS already uses when the package is a newer build of an app ELKS ships (`/lib/web/`).
- The package name is 8.3- at most 8 characters, lowercase letters, digits and `-`, since it can name the man page and `/lib` directory and `ept list` has 8 columns for it. The repository refuses longer names. Put the provenance in `DESC` instead (`python`, "MicroPython interpreter").
- `DESC` is at most 50 characters- one line in `ept list`; the index cuts anything longer. Say what the package is; the details go in its man page.
- Stable builds work- Unless `STABLE=no`, the newest version tag (or `STABLE_TAG`) exists and builds with this recipe. A program that works well enough for users has a release tag; nightly-only is for projects without a single reliable build yet.
- The size suits floppy users- or the pull request says how big the package is so floppy users can make an informed decision.

### The package builder

`server/build.sh` (`ept-build` in the builder container, see `compose.yaml`) builds every recipe in `recipes/` from git and publishes it with `eptrepo`. The fields a recipe sets are listed at the top of the script.

Builds run the projects' own code, so each one runs in a throwaway sandbox container:
- no network
- no capabilities, and it cannot gain privileges
- an unprivileged user
- a read-only system and a private `/tmp`
- limits on memory, CPUs, processes and time

It sees only its own fresh copy of the project and, read-only, the ELKS tree and toolchain: not the repository, not the builder's git clones, not other packages. The copy is checked out in a sandbox too, and its files are then collected by another, so a build cannot publish anything from outside its sandbox. A malicious project can still publish a bad build of its own package, but nothing more.

Outside the sandboxes the builder never runs anything of a project: it reads recipes rather than running them, and runs git with no hooks or other settings of its own, over https only, checking every object it receives.

For `ept install <path>`, the builder also builds the whole of ELKS (every application, as for its hard disk images) whenever ELKS changes. It is built and collected in sandboxes like a package, held to the same size limit, and published by `eptrepo tree` as plain files in `<repo>/elks/`, e.g. `<repo>/elks/bin/ls`, with their MD5s and sizes in `<repo>/elks/.sum/`.

A build that needs files from the internet lists them in `FETCH` as `<url> <sha256> <path>`. The builder downloads them over https, refuses one whose SHA-256 differs, and puts them at `<path>` in the checkout before the build starts:

```
FETCH="https://example.org/lib-1.0.tar.gz 3f2a...e9 deps/lib.tar.gz"
BUILD="tar xzf deps/lib.tar.gz -C deps && make"
```

For more isolation, the sandboxes can run under [gVisor](https://gvisor.dev), which gives each one its own kernel, so a kernel exploit in a build does not reach the host's. Builds take about 1.5 to 2 times as long. Install `runsc` from gVisor's apt repository, register it with Docker with its network turned off (sandboxes have none anyway), restart Docker, and set `SANDBOX_RUNTIME=runsc` in the stack's `.env`:

```
{ "runtimes": { "runsc": { "path": "/usr/bin/runsc", "runtimeArgs": ["--network=none"] } } }
```
(`/etc/docker/daemon.json`). `docker run --rm --runtime=runsc --network none alpine echo ok` checks it works.

The builder starts the sandboxes through the Docker socket, which makes it as powerful as root on the host: keep the machine for this. Sandboxes mount parts of the work directory by their host path, so `EPT_WORK` (default `/srv/ept-work`) is a host directory mounted at the same path in the builder.

### Packages on a new ELKS image

`tools/ept-host` installs packages into a directory on the build host, for making ELKS images with them already on:

```
tools/ept-host [-n] [-r <repo>] list
tools/ept-host [-n] [-r <repo>] install <dir> <pkg> ...
```

`install` downloads the packages' files into `<dir>` at their install paths, checks each against the package list, and records them in `<dir>/etc/ept/inst` the way ept does, so ept on the finished system can update and remove them. Copy `<dir>` over the image's root filesystem, e.g. into `elkscmd/rootfs_template` in the ELKS tree. It needs `curl` or `wget`, and `md5sum` or `md5`.

### License

MIT, see [LICENSE](LICENSE).
