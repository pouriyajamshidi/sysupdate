# sysupdate

sysupdate is a Bash script that updates your [Linux servers, workstations and IoT devices](#supported-operating-systems) and then cleans up what the update leaves behind: unused packages, orphans, residual configuration files, superseded snap revisions, unused Flatpak runtimes and an ever-growing systemd journal.

It picks the right package manager for the running system, skips anything that is not installed and keeps going when a single step fails, so it is safe to run unattended from `cron` or a systemd timer. Every step is logged to `/var/log/sysupdate.txt` and the exit code is non-zero if any step failed.

This script has been running on over a dozen different servers and workstations for a couple of years now and never caused any issues, however, **please be wise and cautious** when using it.

## Quick install

```bash
sudo curl -fsSL https://raw.githubusercontent.com/pouriyajamshidi/sysupdate/master/sysupdate.sh -o /usr/local/bin/sysupdate && \
sudo chmod +x /usr/local/bin/sysupdate
```

## Usage

Pick what to run, or use `--all` to run everything:

```bash
sudo sysupdate --all
```

Or only some parts, like the system packages and snaps:

```bash
sudo sysupdate --system --snaps
```

Or without installing it:

```bash
sudo ./sysupdate.sh --all
```

With no options it only shows the help.

To only see what has a newer version out, like `apt list --upgradable` but for everything sysupdate looks after, with nothing changed:

```bash
sudo sysupdate --list
```

You can also make a `cron` job to run it at the time of your liking:

```cron
0 4 * * 6 /usr/local/bin/sysupdate --all --yes --user yourname
```

`cron` runs as root with no `$SUDO_USER`, so name the user explicitly there if you want your toolchains and caches looked after too. There is also no one there to answer questions, so `--yes` answers yes to all of them. Without it, the steps that ask first are skipped.

If the terminal goes away during a run, like when an SSH connection drops, sysupdate keeps going to the end instead of stopping halfway through an upgrade. From then on there is no one to answer its questions, so it acts as if run from `cron`. Everything still goes to the log, so from a new connection you can follow it with `tail -f /var/log/sysupdate.txt`, which is also what sysupdate tells you if you start it again while it runs.

To keep sysupdate itself up to date, use `--self`, which `--all` also does. It downloads sysupdate from the same address as the quick install above and, if it is not the same as yours, asks before putting it in place. It never replaces your copy with an older one, or with one that has mistakes in it. A copy in a git checkout is left alone, so use `git pull` there. The new copy is used from the next run.

## Configuration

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
                    except moving to a new major version
      --reboot WHEN if a reboot is required, reboot at WHEN without
                    asking, like now, 04:00, +30 or tomorrow 04:00
  -v, --version     show the version
  -h, --help        show this help
```

The rest is controlled through environment variables:

| Variable | Default | Purpose |
| --- | --- | --- |
| `SYSUPDATE_LOG` | `/var/log/sysupdate.txt` | Where the run is logged |
| `SYSUPDATE_USER` | `$SUDO_USER` | Same as `--user` |
| `SYSUPDATE_JOURNAL_KEEP` | `14d` | How much systemd journal to keep |
| `SYSUPDATE_GITHUB_LIST` | `/etc/sysupdate/github` | The tools to keep up to date from their GitHub releases |
| `SYSUPDATE_GITHUB_TOKEN` | | A GitHub token, so GitHub answers more than 60 checks an hour |
| `NO_COLOR` | | Set to anything to turn the colors off |

When there is more than one GitHub tool or Docker image to ask about, the first question is about all of them, so you don't have to answer each one:

```text
 ?  Upgrade all services, but ask about new major versions? [y/n, Enter to ask each]
```

`y` says yes to all, `n` skips them all, and Enter asks about each one. For images no container uses, `d` deletes them all. After `y` it still asks about the risky ones: a new major version with no smaller upgrade, a GitHub tool that came from apt or dnf, and deleting an image that was built here. If an image has both a smaller upgrade and a new major version, `y` takes the smaller one.

`--toolchains` covers the toolchains that live in a home directory rather than in the system package manager. Each one is only touched if that user actually has it: `rustup`, `choosenim` (stable, devel and itself), `nimble`, `v`, `pyenv` and `uv`. `pyenv` is updated with its `pyenv update` plugin when it has one, and with `git pull` otherwise. `uv` can only update itself when it was installed with its own installer, so a `uv` from `pip` or another package manager is left alone. While one is updated, only the last line it printed shows, next to a spinner, and then what changed, like `pyenv 2.9.0 → 2.9.1`. The rest is in the log, and if it fails, the last lines show too. Running with `sudo` already picks up `$SUDO_USER`, so `--user` is mostly for `cron`.

`--caches` cleans the caches in that same user's home, again only for the tools they have. It sticks to what is safe to lose: `go clean -cache` removes the build cache, which Go rebuilds as needed, `uv cache prune` removes only the entries nothing uses anymore, and `pip cache purge` empties the pip cache. The Go module cache and the rest of the uv cache are left alone, so nothing has to be downloaded again.

Many tools, like `lazygit`, `btop` or `hwatch`, are installed by downloading them from their GitHub releases, so no package manager keeps them up to date. List them in `/etc/sysupdate/github`, one per line, and `--github` tells you which ones have a newer release out, then offers to upgrade them:

```text
# owner/repo          command (if not named like the repo)   file pattern
jesseduffield/lazygit
blacknon/hwatch
aristocratos/btop
BurntSushi/ripgrep    rg
gohugoio/hugo         hugo   ^hugo_extended_.*_linux-amd64\.tar\.gz$
```

```text
btop     1.4.7 → 1.4.8
hugo     0.169.0 → 0.171.1
rg       not installed
hwatch   up to date (0.4.2)
lazygit  up to date (0.67.0)

2 newer, 1 could not be checked, 2 up to date

 ?  Upgrade all, but ask about new major versions and tools from apt or dnf? [y/n, Enter to ask each]
 ?  1/2 Upgrade btop from 1.4.7 to 1.4.8? [y/N] n
 ?  2/2 Upgrade hugo from 0.169.0 to 0.171.1? [y/N] y
```

Each tool is found the way you would find it, in your own folders like `~/.local/bin` first, then the system ones. If there is more than one copy, the others are listed below it, since only the first one is looked after. Its version is what it says when run with `--version`, `-V` or `version`, so a tool that says none of these shows as "could not check".

The file to download is picked by its name: it must be for Linux and this CPU, and not a checksum or the source code. A tool that came from a `.deb` or `.rpm` gets the same kind of file. If the release has none, like shellcheck, which only has a `.tar.xz`, it shows as "came from apt, newer release on GitHub" and asks to install the new one in `/usr/local/bin`, which comes before `/usr/bin` in your `PATH`. The apt copy stays, and from then on the one in `/usr/local/bin` is kept up to date. `--yes` never does this, since the tool then comes from somewhere else. When more than one file is left, the shortest name wins, which is usually the plain build, like `gnu` over `musl`. If that is not the one you want, like for hugo where you may need the extended build, give a pattern for its name as the third column. To give a pattern, also give the command.

It asks before each upgrade, so from `cron` it does nothing unless you add `--yes`, which still never moves a tool to a new major version. The download is checked against the release's sha256 checksums when it has them, and it says so when it does not. If the checksums are there but can't be downloaded, nothing is installed. A `.deb` or `.rpm` is installed with the package manager. Anything else is unpacked, and the new program must run and say it is the new version before it takes the place of the old one, keeping its owner and permissions. A tool in your home is only ever run as you, never as root.

Without a token, GitHub answers only 60 checks an hour, one for each tool, and then a tool shows as "could not check". If your list is long or you run it often, set `SYSUPDATE_GITHUB_TOKEN` to a GitHub token. It needs no permissions, since the releases are public.

Docker cleanup can throw away something you still want, so it asks before pruning:

```bash
sudo sysupdate --docker
```

With `--yes` it does not ask, which is what you want from `cron`, where there is no one to answer and the answer is taken as no.

`--docker` only removes what Docker itself considers reclaimable: stopped containers, dangling images, unused networks and the build cache. Volumes are behind their own flag since that is where data lives. `--docker-volumes` prunes unused *anonymous* volumes and leaves named ones alone. Docker older than 23.0 also deletes named volumes with that same command, so there this step is skipped with a warning.

To see which of your Docker images have a newer version out:

```bash
sudo sysupdate --images
```

```text
curlimages/curl:8.22.0     8.22.0 → 8.23.0
grafana/grafana:12.1.0     12.1.0 → 12.3.2 (13.0.1 also out)
    grafana (running)
debian:bookworm-slim       newer image out under the same tag
    builder (exited, uses an older copy: recreate it)
myapp:latest               could not check
golang:1.27.4              up to date
redis@sha256:4c1a3e5d9f07  pinned by digest, not checked
    cache (running)

3 newer, 1 could not be checked, 1 up to date
```

The registry comes from the image name, so Docker Hub, `ghcr.io`, `quay.io`, `lscr.io`, `gcr.io`, `registry.k8s.io` and any other registry that lets anyone read public images all work. A tag is only compared with tags of the same shape, so `1.27.4-alpine3.24` is never told to move to a Debian based tag. Only the version a tag starts with counts as newer: `nvidia/cuda:12.4.1-runtime-ubuntu22.04` moves to a newer CUDA and keeps `ubuntu22.04` when that tag is out, and the same CUDA on a newer Ubuntu is not an upgrade. Some tags hold a second version, like netbox's `v4.1-3.0.2`, which is netbox 4.1 in version 3.0.2 of its image. Both versions count there, so a fix of the image alone, like `v4.5-3.4.0` to `v4.5-3.4.2`, is offered too. A new first number in either one counts as a new major version, so `v4.7-5.1.2` is offered as one. An Ubuntu LTS image, like `ubuntu:24.04`, is only compared with other LTS releases, so it is never told to move to `24.10`. When a new major version is out, you see both the newest in your current major and the newest overall. Tags that are not a version, like `latest`, `bookworm-slim` or `3-slim`, are checked by comparing your image with the one the registry has under that tag. The same is done for a version tag that is already the newest in its major version, which catches rebuilds of that version, like the security fixes `ubuntu:24.04` gets, even when a new major version is out. A tag that is a build of a branch at one commit, like grafana/loki's `main-9e3d262`, is checked the same way and marked as a development build, since no version tag holds that same image. Images you built yourself, or that need a password to read, show as "could not check". Containers pinned to an image by its digest, like `redis@sha256:...`, are listed at the end but not checked: a digest names one exact image, so there is never a newer one under it.

Under each image you see the containers made from it. A container that still runs an older copy of its image, from before your last pull, is pointed out so you can recreate it. Nothing is pulled or restarted.

To also upgrade, use `--upgrade-images`. It asks before each upgrade, so from `cron` it does nothing unless you add `--yes`:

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

No container uses these. An upgrade removes the old image, d deletes it.
 ?  Upgrade all, but ask about new major versions? d deletes all. [y/n/d, Enter to ask each]
 ?  1/2 Upgrade grafana/loki:3.7.8 to 3.7.11? [y/N/d] n
 ?  2/2 Upgrade python:3.12-slim-bookworm to 3.13-slim-bookworm? [y/N/d] d
```

Each question about Docker Compose services names the compose files they came from, so you know which file is changed. They are upgraded with the same `docker compose` command you would run in that project:

- When a newer version is out in the same major, like 12.1.0 to 12.3.2, it changes the tag in the compose file, then pulls the image and recreates the services. If that fails, the tag is changed back and the old version started again. If the tag comes from a variable, like `image: netboxcommunity/netbox:${VERSION}`, the variable is changed instead: in the project's `.env` file if it is set there, or else its default in the compose file, like `${VERSION-v4.1-3.0.2}`. If the tag can't be found that way either, for example because the variable is only set in your shell, you are told to change it by hand.
- When a newer image is out under the same tag, like `latest`, it pulls it and recreates the services. If the newer one does not start, the tag is put back on the image the services ran before, and they are started again with it.
- When a new major version is out, like 12 to 13, it is done the same way. If there is also an upgrade in the same major, you pick which one you want. A new major version can need manual steps, so `--yes` never says yes to it.

Containers not started by Docker Compose are skipped, since Docker can't make them again with the same options.

Once the services are upgraded, the image they ran before is removed if no container uses it anymore, so the next run does not offer to upgrade it again. `--revert` pulls it again by its digest. An image that was not pulled from a registry, like one built on this machine, is kept, since it can't be pulled again.

An image no container uses is upgraded on its own: the newer one is pulled and the old one removed, so you are not left with both. If you don't need it anymore, answer `d` to only delete it. `--yes` never deletes one.

An image no container uses that has a newer version already on this machine, like `homepage:v2.4.0` with `v2.9.1` here, is only left over, so it is not offered to upgrade. `--unused-images` offers to delete it.

To delete the images no container uses, use `--unused-images`, on its own or with the options above. It lists them, after the upgrades if there are any, and asks before deleting each one. The ones the upgrades just asked about or pulled are left out. An image that a container's image is built on, with `FROM`, counts as used. An image that was not pulled from a registry, usually one built on this machine, is marked, since it can't be pulled again once deleted. `--yes` never deletes one.

```bash
sudo sysupdate --unused-images
```

```text
 ▸ Looking for images no container uses
backup:latest                        412MB, made 3 months ago, built here: can't be pulled again
ghcr.io/gethomepage/homepage:v2.4.0  263MB, made 5 months ago, older than v2.9.1, which is here

 ?  Delete all, but ask about the ones built here? [y/n, Enter to ask each]
 ?  1/2 Delete backup:latest (412MB, made 3 months ago, built here: can't be pulled again)? [y/N] n
 ?  2/2 Delete ghcr.io/gethomepage/homepage:v2.4.0 (263MB, made 5 months ago, older than v2.9.1, which is here)? [y/N] y
```

## Going back

If an upgrade breaks something, `--revert` puts back what the last run changed:

```bash
sudo sysupdate --revert
```

```text
  nginx                   1.24.0-2ubuntu7.21 → 1.24.0-2ubuntu7
  nginx-common            1.24.0-2ubuntu7.21 → 1.24.0-2ubuntu7

 ?  Put back these 2 package(s)? [y/N] y

 ?  Put back lazygit 0.66.3 in /usr/local/bin/lazygit? [y/N] y
```

Before it replaces something, each run keeps a copy of the old one in a folder of its own under `/var/lib/sysupdate/undo`. `--revert` asks before putting back each thing, and with `--yes` it puts back all of them. What is put back is removed from the folder, and the folder once it is empty, so running `--revert` again goes one run further back. What you say no to is kept.

The copies take space, so only the last run's are kept: a run that changes something and goes fine removes the copies of the runs before it. After a run with problems, the run before it is kept too, since it may be the one to go back to, but no more than that. A run that changes nothing leaves them all alone.

What can be put back:

- System packages on Debian and Ubuntu that were upgraded or removed. Before the upgrade, a copy of each one is kept: from apt's cache if it is there, or downloaded, or rebuilt from the installed files with `dpkg-repack`. The package sources usually only list the newest version, so the old one often can't be downloaded anymore, which is why `dpkg-repack` is installed when it is missing. They are all put back at once, so packages that need each other's exact version, like `nginx` and `nginx-common`, go back together. Packages that were newly installed, like a new kernel, are left as they are. The next run upgrades them again, so to keep a package where it is, use `apt-mark hold`.
- System packages on Fedora, RHEL and the like, by undoing the changes the run made with `dnf history undo` (or `yum`). For that, dnf needs the old versions from the package sources. RHEL, Rocky, Alma and the like keep them, but Fedora only keeps the newest, so there it usually fails, and says so.
- GitHub tools, both the ones that were unpacked and put in place of the old program, and the ones that came from a `.deb`. A tool that was installed in `/usr/local/bin` next to the apt copy is removed.
- sysupdate itself, after `--self`
- Docker Compose services, after `--upgrade-images`: the tag is changed back in the compose file, or the `.env` file if it was set there, and the services are recreated with the exact image they ran before, even when the newer one came under the same tag, like `latest`. The files are not copied, since they can hold passwords, so only the tag is changed back and anything else you changed in them since is kept. If another service in the same files was already on the new tag before the upgrade, it is changed back too. The old image itself is not kept, only its digest, the exact name the registry knows it by, like `nginx@sha256:...`, and it is pulled again by that. The newer image the services ran is removed once no container uses it. A registry that deletes old images can't give it back, and an image you built yourself can't be pulled, so neither can be put back. Putting back an image does not undo changes the new version made to the data it keeps, like a database moving its files to a new format.

## What it does

| System | Update | Clean up |
| --- | --- | --- |
| Debian and derivatives | `apt-get update`, `full-upgrade` | `autoremove --purge`, `autoclean`, purge of residual (`rc`) packages |
| Fedora, RHEL, CentOS, Oracle | `dnf`/`yum upgrade --refresh` | `autoremove`, `clean all` |
| Arch | `pacman -Syu` | orphan removal, `paccache -rk1` |
| Any | `snap refresh`, `flatpak update` | disabled snap revisions, unused Flatpak runtimes, journal trim |
| Your user | `rustup`, `choosenim`, `nimble`, `v`, `pyenv`, `uv` | Go build cache, unused uv cache, pip cache |
| Docker | - | stopped containers, dangling images, unused networks, build cache, anonymous volumes, images no container uses |

On Debian, before upgrading, it shows a table of the packages that will change, with their old and new versions and download size, much like `nala` does. The ones that fix a security problem come first, with a red dot. While they are upgraded, a progress bar shows instead of the hundreds of lines apt prints. Those are in the log, and warnings and errors still show. With no terminal, like from `cron`, there is no bar and all the lines are printed. If an earlier install was cut short, like by a power cut, apt refuses to do anything with "dpkg was interrupted". sysupdate then first runs `dpkg --configure -a` and `apt-get install -f` to finish it.

If a reboot is required afterwards, it says so and asks when to reboot. Pick now, in 5 minutes, in 1 hour or 03:00 at night, or type a time the way you would with `at`: `now`, `18:30`, `+30` (minutes), `+2 hours` or `tomorrow 04:00`. A time of day that has passed today means tomorrow. Press Enter to skip it. The reboot is scheduled with `shutdown`, so `shutdown -c` cancels it. With `--reboot WHEN` it does not ask and reboots at that time, which is how to let a `cron` run reboot. Without it, with `--yes` or from `cron`, it does not ask and does not reboot. If DKMS is installed, it also checks that every DKMS module (such as the NVIDIA driver) is built for the newest kernel, so you find out before rebooting instead of after.

## What a run looks like

Each part ends its line with how far the run is, like `2/4`. That also shows in the title of the terminal's tab, so you can look at something else in the meantime.

```text
╭────────────────────────────────────────────────────────────────────╮
│ sysupdate 1.8.0 on myserver                       2026-09-12 04:00 │
│ Ubuntu 24.04.3 LTS, up 12 days, kernel 6.8.0-48-generic            │
│ last run 7 days ago, all went well                                 │
╰────────────────────────────────────────────────────────────────────╯

 SYSTEM PACKAGES  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 1/4

 ▸ Refreshing package lists
Hit:1 http://archive.ubuntu.com/ubuntu noble InRelease
...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 4s  ✓ DONE

 ▸ Checking what will change
Upgrading 7 package(s), ● 1 for security:
● libssl3t64  3.0.13-0ubuntu3.16  → 3.0.13-0ubuntu3.18     1.9 MB
  bsdutils    1:2.39.3-9ubuntu6.6 → 1:2.39.3-9ubuntu6.7     97 KB
  ...

Download size: 3.6 MB
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 1s  ✓ DONE

 ▸ Upgrading packages

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 100%  7/7  downloading
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 100%  7/7

7 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.
Fetched 3,600 kB in 2s (1,800 kB/s)
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 52s  ✓ DONE

 ▸ Removing unused packages
The following packages will be REMOVED:
  linux-image-6.8.0-40-generic*  linux-modules-6.8.0-40-generic*
...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 6s  ✓ DONE

 ▸ Cleaning the package cache
...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 1s  ✓ DONE

 ▸ Purging leftover config of 3 package(s)
...
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 2s  ✓ DONE

 SNAPS  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 2/4

 ▸ Removing snap core22 revision 1033
core22 revision 1033 removed
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 3s  ✓ DONE

 JOURNAL  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 3/4

 ▸ Trimming the journal to 14d
Vacuuming done, freed 1.1G of archived journals
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 1s  ✓ DONE

 TOOLCHAINS  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 4/4

 ▸ yourname: rustup update
rustc 1.89.0 → 1.90.0
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 26s  ✓ DONE

 SUMMARY  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

  System packages
   ✓  Refreshing package lists ······················ 4s
   ✓  Checking what will change ····················· 1s
   ✓  Upgrading packages ··························· 52s
   ✓  Removing unused packages ······················ 6s  freed 412MB
   ✓  Cleaning the package cache ···················· 1s  freed 96MB
   ✓  Purging leftover config of 3 package(s) ······· 2s

  Snaps
   ✓  Removing snap core22 revision 1033 ············ 3s  freed 74MB

  Journal
   ✓  Trimming the journal to 14d ··················· 1s  freed 1.1GB

  Toolchains
   ✓  yourname: rustup update ······················ 26s

██████████████████████████████████████████████████████████████████████
■ System packages 1m 6s   ■ Toolchains 26s   ■ Snaps 3s   ■ the rest 1s

  Changed: 9 packages

 !  A reboot is required

 ?  When to reboot?
    1) now
    2) in 5 minutes
    3) in 1 hour
    4) at 03:00 at night
    or type a time, like 18:30, +45 (minutes) or tomorrow 04:00
    [1-4, a time, or Enter to skip] 2

 ✓ FINISHED  in 1m 36s, freed 1.7GB ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

Reboot scheduled for Sat 2026-09-12 04:07:00 UTC, use 'shutdown -c' to cancel.
```

## Supported Operating Systems/Distros

* Debian and its derivatives:
  * Ubuntu
  * Mint
  * ZorinOS
  * Pop!_OS
  * Raspberry Pi OS
  * etc...
* Fedora
* RedHat
* CentOS
* Oracle
* Arch

## Tested on

Ubuntu, Mint and vanilla Debian.  
**If you see your distro in the [supported list](#supported-operating-systems) but the script fails to work, please file a bug report.**

## Contributing

Pull requests are welcome.

## License

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
