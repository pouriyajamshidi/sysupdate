<p align="center">
  <img src="docs/sysupdate_logo.svg" alt="sysupdate logo" width="160">
</p>

# sysupdate

sysupdate is a Bash script that updates [Linux servers, workstations and IoT devices](#supported-operating-systems) and cleans up what the update leaves behind: unused packages, orphans, leftover config files, old snap revisions, unused Flatpak runtimes, and the systemd journal.

It picks the right package manager automatically, skips anything not installed, and keeps going if one step fails. Everything is logged to `/var/log/sysupdate.txt`, and the exit code is non-zero if any step failed.

This script has been running on over a dozen servers and workstations for a couple of years without issues. Still, **be careful** when running it.

## What a run looks like

Each part ends its line with progress like `2/9`. The same count shows in your terminal tab title.

<p align="center">
  <img src="docs/sysupdate_demo.gif" alt="A full run of sysupdate --all in a terminal, from system packages to the summary, with made up data">
</p>

## Quick install

```bash
sudo curl -fsSL https://raw.githubusercontent.com/pouriyajamshidi/sysupdate/master/sysupdate.sh -o /usr/local/bin/sysupdate && \
sudo chmod +x /usr/local/bin/sysupdate
```

## Usage

Run everything:

```bash
sudo sysupdate --all
```

Run only some parts:

```bash
sudo sysupdate --system --snaps
```

Run it without installing:

```bash
sudo ./sysupdate.sh --all
```

With no options, it prints the help message.

To only check what has updates (nothing is changed):

```bash
sudo sysupdate --list
```

`--list` and `--revert` run on their own and cannot be combined with other action flags.

### Running from cron

```cron
0 4 * * 6 /usr/local/bin/sysupdate --all --yes --user yourname
```

- `cron` runs as root with no `$SUDO_USER`, so pass `--user` if you want your toolchains and caches updated too.
- With `--yes`, sysupdate answers yes to prompts except risky ones (such as moving to a new major version, replacing an apt/dnf tool from GitHub, or deleting unused Docker images). Without `--yes`, steps that ask first are skipped when there is no terminal.

### Dropped SSH connections

If your terminal disconnects during a run, sysupdate finishes instead of stopping halfway through. With no one left to answer prompts, it behaves like a `cron` run without `--yes`. You can reconnect and watch progress with:

```bash
tail -f /var/log/sysupdate.txt
```

If you start sysupdate again while it is already running, it reminds you of that command.

### Updating sysupdate itself

`--self` (included in `--all`) downloads the latest script from GitHub and asks before replacing yours. It never downgrades your copy or installs a broken file. Copies inside a git checkout are left alone (use `git pull` instead). The new version takes effect on the next run.

### Answering prompts in bulk

When there is more than one GitHub tool or Docker image to ask about, sysupdate asks once for all of them first:

```text
 ?  Upgrade all services, but ask about new major versions? [y/n, Enter to ask each]
```

- `y`: say yes to all (still asks individually for risky items: new major versions with no smaller upgrade, GitHub tools from apt or dnf, and deleting images built locally)
- `n`: skip all
- `Enter`: ask one by one
- `d` (for unused Docker images): delete all

If a Docker image has both a smaller update and a new major version, `y` picks the smaller one.

## Options

```text
What to run:
  -a, --all         all of the below
      --self        update sysupdate itself from GitHub, asking first
  -s, --system      update the system packages, remove the ones no longer
                    needed and check that DKMS modules are built
      --snaps       refresh snaps and remove their old revisions
      --flatpaks    update flatpaks and remove unused runtimes
      --journal     trim the systemd journal
  -t, --toolchains  update the user's own toolchains: rustup, choosenim,
                    nimble, v, pyenv and uv
  -c, --caches      clean the user's caches: the go build cache, the uv
                    cache entries nothing uses anymore, and the pip cache
  -g, --github      upgrade the tools in the GitHub list to their newest
                    release, asking before each one (see
                    SYSUPDATE_GITHUB_LIST)
  -d, --docker      prune stopped containers, dangling images, unused
                    networks and the build cache, asking first
      --docker-volumes
                    the above, plus unused anonymous volumes, asking first
  -i, --images      show which Docker images have a newer version out,
                    and the containers using them (nothing is pulled
                    or restarted)
      --upgrade-images
                    the above, then offer to upgrade the Docker Compose
                    services that use them, and the images no container
                    uses, asking before each one
      --unused-images
                    delete the Docker images no container uses, asking
                    before each one (never with --yes)
      --revert      put back what the last run changed, asking before
                    each part (see "Going back" in the README)
  -l, --list        only show what has a newer version out: system
                    packages, snaps, flatpaks, GitHub tools and Docker
                    images (nothing is changed)

When there is more than one GitHub tool or Docker image to ask about, it
first asks once for all of them. Press Enter there to be asked each one.

Settings:
  -u, --user USER   whose toolchains and caches to look after
                    (default: $SUDO_USER)
  -y, --yes         answer yes to every question, like when run from cron,
                    except moving to a new major version, installing a
                    GitHub tool that came from apt or dnf, and deleting
                    unused Docker images
      --reboot WHEN if a reboot is required, reboot at WHEN without
                    asking, like now, 04:00, +30 or tomorrow 04:00
  -v, --version     show the version
  -h, --help        show this help
```

### Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `SYSUPDATE_LOG` | `/var/log/sysupdate.txt` | Where the run is logged |
| `SYSUPDATE_USER` | `$SUDO_USER` | Same as `--user` |
| `SYSUPDATE_JOURNAL_KEEP` | `14d` | How much systemd journal to keep |
| `SYSUPDATE_GITHUB_LIST` | `/etc/sysupdate/github` | List of GitHub release tools to update |
| `SYSUPDATE_GITHUB_TOKEN` | | GitHub token to raise the 60 checks/hour limit |
| `NO_COLOR` | | Set to anything to turn colors off |

## Toolchains and caches

Both flags use `--user` (which defaults to `$SUDO_USER` under `sudo`, so `--user` is mostly for `cron`). Only tools the user actually has are touched.

- `--toolchains`: updates `rustup`, `choosenim` (stable, devel, and itself), `nimble`, `v`, `pyenv`, and `uv`.
  - `pyenv` uses its `pyenv update` plugin if installed, otherwise `git pull`.
  - `uv` only updates itself if installed with its own installer; copies from `pip` or another package manager are skipped.
  - While updating, a spinner shows the last output line, followed by the version change (like `pyenv 2.9.0 → 2.9.1`). Full output goes to the log, and the last lines are printed on failure.
- `--caches`: removes only data that is safe to lose: `go clean -cache`, `uv cache prune`, and `pip cache purge`. The Go module cache and active uv cache entries are kept.

## GitHub tools

List tools installed from GitHub releases in `/etc/sysupdate/github` (one per line):

```text
# owner/repo          command (if not named like the repo)   file pattern
jesseduffield/lazygit
blacknon/hwatch
aristocratos/btop
BurntSushi/ripgrep    rg
gohugoio/hugo         hugo   ^hugo_extended_.*_linux-amd64\.tar\.gz$
```

Running `sudo sysupdate --github` checks those tools and offers to upgrade them:

```text
btop     1.4.7 → 1.4.8
hugo     0.169.0 → 0.171.1
rg       not installed
hwatch   up to date (0.4.2)
lazygit  up to date (0.67.0)

2 newer, 1 not installed, 2 up to date

 ?  Upgrade all, but ask about new major versions and tools from apt or dnf? [y/n, Enter to ask each]
 ?  1/2 Upgrade btop from 1.4.7 to 1.4.8? [y/N] n
 ?  2/2 Upgrade hugo from 0.169.0 to 0.171.1? [y/N] y
```

How it works:

- **Finding tools**: searches your user folders (like `~/.local/bin`) first, then system folders. Only the first match is managed; extra copies are listed below it. Versions are read with `--version`, `-V`, or `version`.
- **Picking downloads**: chooses a file for Linux and your CPU (skipping checksums and source code). Tools from a `.deb` or `.rpm` get the same package type. If none exists (like `shellcheck`), it offers to install the release binary into `/usr/local/bin` while leaving the apt/dnf copy in place (`--yes` never does this). A tool that is already in `/usr/local` is upgraded where it is.
- **Multiple matches**: the shortest filename wins (usually the plain build, like `gnu` over `musl`). Add a regex pattern in column 3 to pick a specific build (column 2 must also be set).
- **Safety**: verifies sha256 checksums when provided (and aborts if a checksum file exists but fails to download). Archives are unpacked and the new binary must report the new version before replacing the old one, keeping its owner and permissions. Tools in your home folder are only ever run as you, not root.
- **Prompts and cron**: asks before each upgrade. With `--yes`, it skips new major versions and apt/dnf replacements.
- **Rate limit**: without a token, GitHub allows 60 checks per hour (one per tool). Set `SYSUPDATE_GITHUB_TOKEN` if you hit the limit. No token permissions are needed for public releases.

## Docker

### Cleanup

```bash
sudo sysupdate --docker
```

`--docker` asks before pruning stopped containers, dangling images, unused networks, and the build cache. With `--yes`, it runs without asking (useful for `cron`). Without `--yes` and with no terminal, it skips cleanup.

`--docker-volumes` also prunes unused *anonymous* volumes (named volumes are kept). On Docker older than 23.0, the same command also deletes named volumes, so this step is skipped with a warning.

### Checking images

```bash
sudo sysupdate --images
```

```text
curlimages/curl:8.22.0     8.22.0 → 8.23.0
debian:bookworm-slim       newer image out under the same tag  used by builder (exited, older copy: recreate it)
grafana/grafana:12.1.0     12.1.0 → 12.3.2 (13.0.1 also out)   used by grafana
myapp:latest               could not check
golang:1.27.4              up to date
redis@sha256:4c1a3e5d9f07  pinned by digest, not checked       used by cache

3 newer, 1 could not be checked, 1 up to date, 1 pinned by digest
```

Nothing is pulled or restarted. Rules for comparing tags:

- Works with Docker Hub, `ghcr.io`, `quay.io`, `lscr.io`, `gcr.io`, `registry.k8s.io`, and any other public registry.
- Compares only matching tag shapes (so `1.27.4-alpine3.24` never suggests a Debian tag).
- Checks only the leading version (so `12.4.1-runtime-ubuntu22.04` looks for a newer CUDA on `ubuntu22.04`). For dual-version tags like `v4.1-3.0.2`, both versions count, and a bump to either major number counts as a new major version.
- Compares Ubuntu LTS images (like `ubuntu:24.04`) only against other LTS releases.
- Checks non-version tags (like `latest` or `bookworm-slim`) and tags that are already the latest in their major by comparing digests with the registry, catching rebuilds and security fixes. Commit/branch tags (like `main-9e3d262`) are marked as development builds.
- Local or private images show as `could not check`. Digest-pinned images (`@sha256:...`) are listed at the end and skipped.
- Lists which containers use each image, flags non-running states, and warns when a container is still running an older pulled copy.

### Upgrading images

```bash
sudo sysupdate --upgrade-images
```

```text
 ?  Upgrade all services, but ask about new major versions? [y/n, Enter to ask each]
 ?  Upgrade grafana/grafana:12.1.0 for grafana in monitoring (/opt/monitoring/compose.yml) to:
    1) 12.3.2
    2) 13.0.1, a new major version
    [1/2/N] 2

 ?  Pull the newer debian:bookworm-slim for builder in tools (/opt/tools/compose.yml)? [y/N] y

No container uses these. An upgrade deletes the old image, d only deletes it.
 ?  Upgrade all, but ask about new major versions? d deletes all. [y/n/d, Enter to ask each]
 ?  1/2 Upgrade grafana/loki:3.7.8 to 3.7.11? [y/N/d] n
 ?  2/2 Upgrade python:3.12-slim-bookworm to 3.13-slim-bookworm? [y/N/d] d
```

Each prompt names the Compose file that will be edited. It upgrades using the same `docker compose` command you would run in that project:

- **New version in the same major** (e.g. `12.1.0` → `12.3.2`): updates the tag in the compose file (or in `.env` / default syntax like `${VERSION-v4.1-3.0.2}` when a variable is used), pulls, and recreates the services. On failure, it restores the tag and restarts the old version. If the variable is only set in your shell, you are told to update it manually.
- **New image under the same tag** (e.g. `latest`): pulls and recreates the services. If the new one fails to start, it restores the previous image under that tag and restarts.
- **New major version** (e.g. `12` → `13`): handled the same way, except `--yes` never approves it. When a same-major upgrade also exists, you choose between them.
- **Non-Compose containers**: skipped, since Docker cannot recreate them with the same flags.
- **Cleanup**: after upgrading services, the old image is removed if unused and pulled from a registry (locally built images are kept).
- **Unused images**: upgraded by pulling the new one and removing the old one. Answer `d` to only delete it (`--yes` never deletes). Leftover images that already have a newer version on disk are not offered for upgrade.

### Deleting unused images

```bash
sudo sysupdate --unused-images
```

```text
 ▶ Looking for images no container uses
backup:latest                        412MB, made 3 months ago, built here: can't be pulled again
ghcr.io/gethomepage/homepage:v2.4.0  263MB, made 5 months ago, older than v2.9.1, which is here

 ?  Delete all, but ask about the ones built here? [y/n, Enter to ask each]
 ?  1/2 Delete backup:latest (412MB, made 3 months ago, built here: can't be pulled again)? [y/N] n
 ?  2/2 Delete ghcr.io/gethomepage/homepage:v2.4.0 (263MB, made 5 months ago, older than v2.9.1, which is here)? [y/N] y
```

Works alone or alongside the options above (it skips images already handled by upgrades). Parent images used in `FROM` count as used. Locally built images are flagged because they cannot be pulled again. `--yes` never deletes unused images.

## Going back

If an upgrade breaks something, revert the last run:

```bash
sudo sysupdate --revert
```

```text
To put back: 2 packages
  nginx         1.24.0-2ubuntu7.21 → 1.24.0-2ubuntu7
  nginx-common  1.24.0-2ubuntu7.21 → 1.24.0-2ubuntu7

 ?  Put back 2 packages? [y/N] y

 ?  Put back lazygit 0.66.3 in /usr/local/bin/lazygit? [y/N] y
```

Each run saves rollback data under `/var/lib/sysupdate/undo`. `--revert` asks before restoring each part (or restores everything with `--yes`). Reverted items are removed from the undo folder; run `--revert` again to go one run further back.

To save disk space, a successful run deletes older undo folders. After a failed run, the previous run's undo folder is also kept. A run that changes nothing leaves undo data untouched.

What can be reverted:

- **Debian and Ubuntu packages**: upgraded or removed packages are saved beforehand (from apt's cache, downloaded, or rebuilt with `dpkg-repack`, which is installed if missing). Related packages are restored together. Newly installed packages (like a new kernel) stay. Use `apt-mark hold` to keep a reverted package from upgrading again.
- **Fedora, RHEL, and derivatives**: uses `dnf history undo` (or `yum`). Usually works on RHEL/Rocky/Alma; often fails on Fedora because old package versions are removed from repos.
- **GitHub tools**: restores unpacked binaries and `.deb` installs, and removes tools placed in `/usr/local/bin` next to an apt copy.
- **sysupdate itself**: undoes `--self`.
- **Docker Compose services**: changes only the tag back in the compose or `.env` file (keeping other edits and avoiding copying files that may hold secrets), then pulls the old image by its digest (`@sha256:...`) and removes the newer image once unused. Note that if another service in the same file already shared the new tag, it is changed back too. This cannot restore locally built images, digests deleted by the registry, or data migrations inside volumes.

## What it does

| System | Update | Clean up |
| --- | --- | --- |
| Debian and derivatives | `apt-get update`, `full-upgrade` | `autoremove --purge`, `autoclean`, purge of residual (`rc`) packages |
| Fedora, RHEL, CentOS, Oracle | `dnf`/`yum upgrade --refresh` | `autoremove`, `clean all` |
| Arch | `pacman -Syu` | orphan removal, `paccache -rk1` |
| Any | `snap refresh`, `flatpak update` | disabled snap revisions, unused Flatpak runtimes, journal trim |
| Your user | `rustup`, `choosenim`, `nimble`, `v`, `pyenv`, `uv` | Go build cache, unused uv cache, pip cache |
| Docker | - | stopped containers, dangling images, unused networks, build cache, anonymous volumes, unused images |

- **Debian output and recovery**: shows a table of pending upgrades (marking security updates with a red dot) and a progress bar during interactive runs (full apt output goes to the log, and non-interactive runs print everything). If a previous install failed with `dpkg was interrupted`, it runs `dpkg --configure -a` and `apt-get install -f` first.
- **Reboots**: if a reboot is needed, it asks when (`now`, `18:30`, `+30`, `+2 hours`, `tomorrow 04:00`, or press Enter to skip). Reboots are scheduled with `shutdown` (cancel with `shutdown -c`). Pass `--reboot WHEN` to reboot without asking; otherwise `--yes` and `cron` runs do not reboot.
- **DKMS**: checks that DKMS modules (like NVIDIA drivers) are built for the newest kernel before you reboot.

## Supported operating systems

* Debian and its derivatives (Ubuntu, Mint, ZorinOS, Pop!_OS, Raspberry Pi OS, etc.)
* Fedora
* RedHat
* CentOS
* Oracle
* Arch

If your distro is listed above and the script fails, please file a bug report.

## Contributing

Pull requests are welcome.

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
