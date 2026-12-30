#!/usr/bin/env bash
# Some functions are only called through step(), which shellcheck can't see
# shellcheck disable=SC2329

set -uo pipefail

# cron gives only /usr/bin:/bin, so tools in /usr/local/bin and the like
# would not be found. These come first, in the order sudo uses, so a run
# from cron sees the same tools as one started by hand.
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}

# Bump it with every change that is pushed: the last number for fixes, the
# middle one for new things, and the first one for changes that break how
# sysupdate is used, like a removed option
VERSION=1.12.0

AUTHOR="Pouriya Jamshidi"
REPO=pouriyajamshidi/sysupdate

# Where sysupdate is installed from, see the README
SELF_URL=https://raw.githubusercontent.com/$REPO/master/sysupdate.sh

LOG_FILE=${SYSUPDATE_LOG:-/var/log/sysupdate.txt}
JOURNAL_KEEP=${SYSUPDATE_JOURNAL_KEEP:-14d}
TARGET_USER=${SYSUPDATE_USER:-${SUDO_USER:-}}
GITHUB_LIST=${SYSUPDATE_GITHUB_LIST:-/etc/sysupdate/github}
UNDO_DIR=/var/lib/sysupdate/undo

# cron sets no language, and then bash counts a character like ━ as 3, which
# makes the lines across the screen too short
one_character=━
if ((${#one_character} != 1)); then
    { LC_CTYPE=C.UTF-8; } 2>/dev/null
fi

if [[ -t 1 ]]; then
    on_terminal=1
else
    on_terminal=0
fi

# Lines across the screen are 70 wide, or as wide as the terminal if it
# is narrower, so they don't wrap
columns=80
if ((on_terminal)); then
    columns=$(tput cols 2>/dev/null || echo 80)
fi
line_width=$((columns < 70 ? columns : 70))

# Colors are only used on a terminal, and not when NO_COLOR is set, see
# https://no-color.org
if ((on_terminal)) && [[ -z ${NO_COLOR:-} ]]; then
    bold=$(tput bold)
    dim=$(tput dim)
    red=$(tput setaf 1)
    green=$(tput setaf 2)
    yellow=$(tput setaf 3)
    cyan=$(tput setaf 6)
    reverse=$(tput rev)
    nocolor=$(tput sgr0)
    many_colors=$(($(tput colors 2>/dev/null || echo 0) >= 256))
    # The headings, lines and progress bars are forest green, or the normal
    # green if the terminal has only a few colors
    main_color=$green
    if ((many_colors)); then
        main_color=$(tput setaf 34)
    fi
else
    many_colors=0
    bold="" dim="" red="" green="" yellow="" cyan="" reverse="" nocolor="" main_color=""
fi

# The title of the terminal's tab can be set, except on the plain console
if ((on_terminal)) && [[ ${TERM:-dumb} != dumb && $TERM != linux ]]; then
    has_tab_title=1
else
    has_tab_title=0
fi

failures=0
parts=()
question_number=""
answer_all=""
no_gap=0
revert_last=0
list_only=0
undo_run=""
update_sysupdate=0
sections=0
user_home=""
last_line=""
user_bin=""
update_packages=0
update_snaps=0
update_flatpaks=0
trim_journal=0
update_toolchains=0
clean_caches=0
update_github=0
clean_docker=0
clean_docker_volumes=0
check_docker_images=0
upgrade_docker_images=0
delete_unused_images=0
prune_images=0
assume_yes=0
reboot_when=""
reboot_at=""
last_run=""
docker_containers=""
container_layers=""
image_upgrades=()
pulled_images=()
unused_images=()
github_upgrades=()
steps=0
# The first one is for problems from before the first part of the run
part_names=("Getting ready")
part_seconds=()
part_changed=()
part_freed=()
part_failed=()
freed_total=0
declare -A upgraded_images=()

have() {
    command -v "$1" >/dev/null 2>&1
}

warn() {
    printf '\n%s ! %s %s%s%s\n' "$yellow$bold$reverse" "$nocolor" "$yellow$bold" "$1" "$nocolor"
}

# A warning that also counts as a problem, so the run ends as failed
problem() {
    warn "$1"
    note_failure "$1"
}

# Counts a problem, and notes what went wrong for the summary
note_failure() {
    failures=$((failures + 1))
    part_failed[sections]+="${part_failed[sections]:+, }$1"
}

# Prints a line that is this many characters wide, or one made of the given
# character
line() {
    local out

    printf -v out '%*s' $(($1 > 0 ? $1 : 0)) ""
    printf '%s' "${out// /${2:-━}}"
}

# Starts a new part of the run with its title in a colored band, so it is
# easy to see where each part begins. The line ends with how far the run is,
# like 2/9, which also shows in the title of the terminal's tab.
section() {
    local count=""

    sections=$((sections + 1))
    part_names[sections]=$1
    # The summary comes after the parts of the run, so it is not counted
    if ((${#parts[@]} > 1 && sections <= ${#parts[@]})); then
        count=" $sections/${#parts[@]}"
    fi
    if ((has_tab_title)); then
        printf '\e]0;sysupdate%s: %s\a' "$count" "$1"
    fi
    echo
    band "$main_color" " ${1^^} " "" "$count"
}

# Prints a line that is this many characters wide, in the given color. The
# main color fades from forest green to lime, if the terminal has enough
# colors.
fade() {
    local color=$1 width=$2 shades=(28 34 70 112 154) i out=""

    if ((!many_colors)) || [[ $color != "$main_color" ]]; then
        printf '%s%s%s' "$color" "$(line "$width")" "$nocolor"
        return
    fi

    for ((i = 0; i < width; i++)); do
        out+=$'\e[38;5;'${shades[i * ${#shades[@]} / width]}m━
    done
    printf '%s%s' "$out" "$nocolor"
}

# Prints the text in a colored band, then the rest of the text, if any,
# and a line of the same color across the screen, with the last text, if
# any, at its end, like:
#  SNAPS  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ 3/9
band() {
    local color=$1 text=$2 rest=${3:-} end=${4:-}

    printf '%s%s%s%s%s%s %s%s%s%s\n' "$color$bold$reverse" "$text" "$nocolor" \
        "$color$bold" "$rest" "$nocolor" \
        "$(fade "$color" $((line_width - 1 - ${#text} - ${#rest} - ${#end})))" \
        "$bold" "$end" "$nocolor"
}

# Turns bytes into something like 512B, 4.0KB, 12MB or 1.2GB, counted in
# 1000s like apt and Docker do. The upgrade table does the same in awk.
# Newer versions of numfmt write a small k.
size() {
    numfmt --to=si --round=nearest --suffix=B "$1" | tr k K
}

# Seconds since the machine started. Unlike $SECONDS, this does not jump
# when the clock is set during the run, like when NTP corrects it, so how
# long something took never comes out negative or an hour too long.
uptime_seconds() {
    local up
    read -r up _ </proc/uptime
    echo "${up%.*}"
}

# Turns seconds into something like 45s or 2m 13s
duration() {
    if (($1 >= 60)); then
        printf '%dm %ds' $(($1 / 60)) $(($1 % 60))
    else
        printf '%ds' "$1"
    fi
}

# Turns seconds into words, only the biggest part, like 4 days or 1 hour
in_words() {
    local count unit

    if (($1 < 60)); then
        echo "less than a minute"
        return
    fi

    if (($1 >= 86400)); then
        count=$(($1 / 86400)) unit=day
    elif (($1 >= 3600)); then
        count=$(($1 / 3600)) unit=hour
    else
        count=$(($1 / 60)) unit=minute
    fi

    plural "$count" "$unit"
}

# Prints how many there are of something, like "1 package" or "3 packages"
plural() {
    echo "$1 $2$( (($1 == 1)) || echo s)"
}

# Succeeds if the first version is newer than the second, like 1.10.0
# over 1.9.2
version_newer() {
    [[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | tail -n 1) == "$1" ]]
}

# Succeeds if both versions start with the same number, like 1.2 and 1.9
same_major() {
    [[ ${1%%.*} == "${2%%.*}" ]]
}

# Asks a yes or no question. With --yes the answer is always yes. With no
# terminal to ask, like when run from cron, the answer is no. Given what a
# third answer, d, does, like "delete it", that one can be picked too, and
# returns 2. What d does has to be said before the question. An answer given
# to ask_all counts here too.
ask() {
    local other=${2-} choices="y or n" question answer

    if [[ -n $other ]]; then
        choices="y, n or d"
    fi
    question="$(question_mark) $1 [y/N${other:+/d}]"

    # A no to all needs no line for each one
    if [[ $answer_all == n ]]; then
        return 1
    fi

    question_gap
    if ((assume_yes)); then
        echo "$question y (--yes)"
        return 0
    fi

    case $answer_all in
    y) echo "$question y (to all)" && return 0 ;;
    d) echo "$question d (to all)" && return 2 ;;
    esac

    if [[ ! -t 0 ]]; then
        echo "$question n (no terminal to ask, see --yes)"
        return 1
    fi

    # If the terminal goes away while waiting, the read fails, which
    # counts as no. The same goes for the other questions below. An
    # answer that is not on the list, like a typo, asks again.
    while read -rp "$question " answer; do
        case ${answer,,} in
        y | yes) return 0 ;;
        n | no | '') return 1 ;;
        d) [[ -n $other ]] && return 2 ;;
        esac
        question="    Please type $choices:"
    done
    return 1
}

# Asks once about all the questions that follow, so there is no need to
# answer each one. Gets how many follow, the question, and what a third
# answer, d, does, if there is one. Enter means to ask each one. The answer,
# y, n, d or empty, goes in answer_all, which a loop that asks makes its own.
# The first question that follows comes right under this one.
ask_all() {
    local count=$1 other=${3-} question answer

    answer_all=""
    if ((count < 2 || assume_yes)) || [[ ! -t 0 ]]; then
        return 0
    fi

    question_gap
    no_gap=1
    question="$(question_mark) $2 [y/n${other:+/d}, Enter to ask each]"
    while read -rp "$question " answer; do
        case ${answer,,} in
        y | yes) answer_all=y && return 0 ;;
        n | no) answer_all=n && return 0 ;;
        '') return 0 ;;
        d) [[ -n $other ]] && answer_all=d && return 0 ;;
        esac
        question="    Please type y, n${other:+, d} or just Enter:"
    done
}

# Like ask, but a yes to all does not count, for what is too risky to do
# without asking about it on its own, like moving to a new major version
ask_anyway() {
    local answer_all=${answer_all#y}
    ask "$@"
}

# The badge a question starts with, then its number if it is one of many,
# like " ?  2/12". A loop that asks sets question_number to that.
question_mark() {
    printf '%s ? %s%s' "$cyan$bold$reverse" "$nocolor" "${question_number:+ $dim$question_number$nocolor}"
}

# Puts an empty line above a question, but not between numbered ones that
# follow each other, so they read as one list. A loop that asks makes its
# own no_gap, and step sets it back to 0, since its output comes between.
question_gap() {
    ((no_gap)) || echo
    no_gap=$((${#question_number} > 0))
}

# Upgrades that ask before each one are skipped when there is no one to
# ask, like when run from cron, unless --yes is given. Says so if they are.
can_ask_each() {
    if ((assume_yes)) || [[ -t 0 ]]; then
        return 0
    fi

    warn "Not upgrading $1: there is no terminal to ask before each one, see --yes"
    return 1
}

# Asks to pick one of two choices. Returns 1 or 2 for the one picked, or
# 0 for neither. With --yes the answer is 1. With no terminal to ask, like
# when run from cron, the answer is neither. Given what a third choice, d,
# does, like "delete it", that one can be picked too, and returns 3. A yes
# to ask_all is the same as 1.
pick() {
    local other=${4-} choices="1/2/N" words="1, 2 or n" question answer

    if [[ $answer_all == n ]]; then
        return 0
    fi

    question_gap
    printf '%s %s\n    1) %s\n    2) %s\n' "$(question_mark)" "$1" "$2" "$3"
    if [[ -n $other ]]; then
        printf '    d) %s\n' "$other"
        choices="1/2/N/d" words="1, 2, n or d"
    fi

    if ((assume_yes)); then
        echo "    [$choices] 1 (--yes)"
        return 1
    fi

    case $answer_all in
    y) echo "    [$choices] 1 (to all)" && return 1 ;;
    d) echo "    [$choices] d (to all)" && return 3 ;;
    esac

    if [[ ! -t 0 ]]; then
        echo "    [$choices] n (no terminal to ask, see --yes)"
        return 0
    fi

    # An answer that is not on the list, like a typo, asks again
    question="    [$choices]"
    while read -rp "$question " answer; do
        case ${answer,,} in
        1) return 1 ;;
        2) return 2 ;;
        n | no | '') return 0 ;;
        d) [[ -n $other ]] && return 3 ;;
        esac
        question="    Please type $words:"
    done
    return 0
}

# Runs one step of the update under a heading, and adds how long it took,
# and if it failed, to its part of the run for the summary at the end
step() {
    local label=$1 started failed=0 took
    shift
    no_gap=0
    started=$(uptime_seconds)

    # The heading is in a colored band, like the section titles but with
    # no line after it, so each step is easy to spot
    printf '\n%s ▶ %s %s\n' "$main_color$bold$reverse" "$label" "$nocolor"

    "$@" || failed=1
    took=$(($(uptime_seconds) - started))

    steps=$((steps + 1))
    part_seconds[sections]=$((${part_seconds[sections]:-0} + took))

    # Each step ends with a line across the screen, so it is easy to spot
    # where the step's output stops
    if ((failed)); then
        note_failure "$label failed"
        step_end "$took" "$red" "$red" " ✗ FAILED "
        return 1
    fi

    step_end "$took" "$main_color" "$green" " ✓ DONE "
}

# Ends a step with a line in the first color, then how long it took and a
# badge in the second color, like:
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 52s  ✓ DONE
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ in 3s  ✗ FAILED
step_end() {
    local color=$2 badge_color=$3 badge=$4 rest

    rest=" in $(duration "$1") "

    printf '%s%s%s%s%s%s\n' \
        "$(fade "$color" $((line_width - ${#rest} - ${#badge})))" \
        "$color$bold" "$rest" "$nocolor$badge_color$bold$reverse" "$badge" "$nocolor"
}

# Runs a noisy command with only its last line on the screen, next to a
# spinner and how long it has been running. All of its lines go to the log.
# If it fails, the last ones are shown too. The very last one is left in
# last_line. With no terminal all the lines are printed, and last_line is
# empty. The command can't ask anything, since nobody would see it.
live() {
    local out status=0

    last_line=""
    if ((!on_terminal)); then
        "$@" </dev/null
        return
    fi

    out=$(mktemp)
    "$@" </dev/null 2>&1 | log_text | tee -a "$LOG_FILE" "$out" | spinner || status=1
    if ((status)); then
        show_end "$out"
    else
        last_line=$(sed -n 's/^[[:space:]]*\([^[:space:]]\)/\1/p' "$out" | tail -n 1)
    fi
    rm -f "$out"
    return "$status"
}

# Shows the last line it was given next to a spinner, drawn again in place
# 10 times a second, like "⠹  12s  Compiling nimble", until there are no
# more lines. Then the line is cleared.
spinner() {
    local frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏) i=0 started text="" line status width

    # What is left of the terminal's width after the spinner and the time
    width=$((columns - 12))
    started=$(uptime_seconds)
    while true; do
        # A status over 128 means no line came in time, so only the
        # spinner moves on. Any other one means there are no more lines.
        IFS= read -r -t 0.1 line
        status=$?
        ((status == 0 || status > 128)) || break
        if ((status == 0)) && [[ $line == *[![:space:]]* ]]; then
            text=${line//[[:cntrl:]]/ }
            text=${text:0:width}
            # Many lines at once are not all drawn, only the last one
            read -r -t 0 && continue
        fi

        printf '\r%s%s%s %6s  %s%s%*s%s' "$main_color$bold" "${frames[i % 10]}" "$nocolor" \
            "$(duration $(($(uptime_seconds) - started)))" "$dim" "$text" $((width - ${#text})) "" "$nocolor"
        i=$((i + 1))
    done
    printf '\r%*s\r' $((columns - 1)) ""
}

# Shows the last lines of a command that failed, from the given file
show_end() {
    echo
    echo "The last lines, the rest is in $LOG_FILE:"
    tail -n 15 "$1" | sed 's/^/    /'
}

# Runs a step that cleans something, like step does, and notes how much
# disk space it freed. Less than 1MB is left out, since other programs
# writing to the disk at the same time can make up that much.
clean() {
    local before status freed

    before=$(free_space)
    step "$@"
    status=$?
    freed=$(($(free_space) - before))

    if ((freed >= 1000 * 1000)); then
        part_freed[sections]=$((${part_freed[sections]:-0} + freed))
        freed_total=$((freed_total + freed))
    fi

    return $status
}

# Adds up the free space, in bytes, of the disks that get cleaned. A disk
# that holds more than one of these folders is only counted once.
free_space() {
    local path paths=()

    for path in / /var /var/lib/docker "$user_home"; do
        if [[ -n $path && -e $path ]]; then
            paths+=("$path")
        fi
    done

    df --output=source,avail -B1 "${paths[@]}" 2>/dev/null |
        awk 'NR > 1 && !seen[$1]++ {sum += $2} END {printf "%.0f\n", sum}'
}

# Shows one line for each part of the run that did something: how it went,
# how long it took, what it changed, how much disk space it freed and what
# failed. Parts that took no time are dim, and the ones that took a minute
# or more are bold. How long each step took is at the end of the step. Like:
#    ✓  System packages ···· 9m 2s  130 packages, freed 389MB
#    ✗  Docker ··············· 21s  Deleting unused networks failed
summary() {
    local i name took dots mark style notes

    if ((steps == 0)); then
        return 0
    fi

    section "Summary"
    echo
    for i in "${!part_names[@]}"; do
        if [[ -z ${part_seconds[i]:-}${part_failed[i]:-} ]]; then
            continue
        fi
        name=${part_names[i]}
        took=$(duration "${part_seconds[i]:-0}")
        dots=$(line $((28 - ${#name} - ${#took})) ·)

        mark="$green$bold$reverse ✓ $nocolor"
        style=""
        if [[ -n ${part_failed[i]:-} ]]; then
            mark="$red$bold$reverse ✗ $nocolor"
        elif ((part_seconds[i] == 0)); then
            style=$dim
        fi
        if ((${part_seconds[i]:-0} >= 60)); then
            style=$bold
        fi

        notes=${part_changed[i]:-}
        if [[ -n ${part_freed[i]:-} ]]; then
            notes+="${notes:+, }${green}freed $(size "${part_freed[i]}")$nocolor"
        fi
        if [[ -n ${part_failed[i]:-} ]]; then
            notes+="${notes:+, }$red${part_failed[i]}$nocolor"
        fi

        printf '  %s %s %s %s%s\n' "$mark" "$style$name$nocolor" "$dim$dots$nocolor" \
            "$style$took$nocolor" "${notes:+  $notes}"
    done
}

# Notes how many of something this part of the run changed, for the
# summary, like 3 "Docker image"
note_change() {
    if (($1 > 0)); then
        part_changed[sections]+="${part_changed[sections]:+, }$(plural "$1" "$2")"
    fi
}

# Runs the command, and notes how many packages, snaps or flatpaks it
# upgraded, installed or removed, by comparing what is installed before
# and after
count_changes() {
    local kind=$1 before count

    before=$(installed "$kind")
    "$2"
    count=$(comm -3 <(sort <<<"$before") <(installed "$kind" | sort) | awk 'NF {print $1}' | sort -u | wc -l)
    note_change "$count" "$kind"
}

# Prints the name and version of each package, snap or flatpak
installed() {
    case $1 in
    snap) snap list ;;
    flatpak) flatpak list --columns=ref,active ;;
    package)
        if have apt-get; then
            dpkg-query -W -f '${db:Status-Abbrev} ${binary:Package} ${Version}\n' | awk '$1 ~ /i$/ {print $2, $3}'
        elif have dnf || have yum; then
            rpm -qa --qf '%{NAME} %{EVR}\n'
        elif have pacman; then
            pacman -Q
        fi
        ;;
    esac 2>/dev/null
}

usage() {
    cat <<'EOF'
Usage: sudo sysupdate [options]

Updates the system, then removes the leftovers the updates keep behind.
Pick what to run, or use --all to run everything.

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

Environment:
  SYSUPDATE_LOG           log file (default: /var/log/sysupdate.txt)
  SYSUPDATE_USER          same as --user
  SYSUPDATE_JOURNAL_KEEP  how much systemd journal to keep (default: 14d)
  SYSUPDATE_GITHUB_LIST   the tools to keep up to date from their GitHub
                          releases (default: /etc/sysupdate/github), one
                          per line: owner/repo, then the command if it is
                          not named like the repo, then a pattern for the
                          file to download if the right one is not picked
  SYSUPDATE_GITHUB_TOKEN  a GitHub token, so GitHub answers more than 60
                          checks an hour, for a long GitHub list
  NO_COLOR                set to anything to turn the colors off
EOF
}

# apt-get update does not wait for the lock like the other apt-get commands,
# so if it fails, maybe because the daily apt update is running, try again.
# Anything given is passed on to apt-get.
apt_update() {
    local try

    for try in 1 2 3; do
        apt-get update "$@" && return 0

        if ((try < 3)); then
            echo "Trying again in 30s"
            sleep 30
        fi
    done

    return 1
}

# Runs apt-get for anything that changes the packages. If something else
# is installing packages, like unattended-upgrades, it waits up to 5
# minutes for it to finish instead of failing right away. It never stops
# to ask, and keeps our own version of a changed config file, with the
# new one saved next to it as .dpkg-dist.
apt_get() {
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold "$@"
}

# Shows what the upgrade will do before it starts, like nala: a table of
# the packages with their old and new versions and download size. apt
# lists them in a dry run, and --print-uris gives the size of each file
# it still has to download. Packages that fix a security problem get a
# red dot. The dry run is put in the variable named first, so
# update_debian can use it again instead of asking apt a second time. It
# is left empty if apt can't do the dry run.
show_upgrades() {
    local -n dry_run=$1
    local out files

    out=$(LC_ALL=C apt-get -s full-upgrade) || return 1
    dry_run=$out
    files=$(apt-get --print-uris -qq full-upgrade) || return 1

    awk -v bold="$bold" -v dim="$dim" -v green="$green" -v red="$red" -v reset="$nocolor" '
    # Like size() does it
    function human(bytes,   units, i) {
        if (bytes == "") return ""
        split("B KB MB GB", units, " ")
        for (i = 1; bytes >= 999.5 && i < 4; i++) bytes /= 1000
        return sprintf(i > 1 && bytes < 9.95 ? "%.1f%s" : "%.0f%s", bytes, units[i])
    }

    # Files look like: url name_version_arch.deb size hash
    FNR == NR {
        n = split($2, part, "_")
        sub(/\.deb$/, "", part[n])
        size[part[1] "_" part[n]] = $3
        total += $3
        next
    }

    # Inst name [old] (new repo [arch]), with no [old] for a new package
    /^Inst / {
        name = $2
        old = ($3 ~ /^\[/) ? substr($3, 2, length($3) - 2) : ""
        match($0, /\([^ ]+/)
        new = substr($0, RSTART + 1, RLENGTH - 1)
        match($0, /\[[^]]+\]\)/)
        arch = substr($0, RSTART + 1, RLENGTH - 3)
        sub(/:.*/, "", name)
        # The repo is like Ubuntu:24.04/noble-security, or
        # Debian-Security:13/stable-security. There can be more than one.
        security = /\/[^ ,]*-security[ ,]|Debian-Security:/
        add(old == "" ? "install" : "upgrade", $2, old, new, human(size[name "_" arch]), security)
        next
    }

    # Remv name [old]
    /^Remv / {
        add("remove", $2, substr($3, 2, length($3) - 2), "", "")
        next
    }

    # Kept back packages are listed under a heading, two spaces in
    /kept back:$|deferred due to phasing:$/ { in_kept = 1; next }
    in_kept && /^  / { for (i = 1; i <= NF; i++) kept = kept " " $i; kept_count += NF; next }
    { in_kept = 0 }

    function add(group, name, old, new, size, security) {
        rows++
        row_group[rows] = group
        row[rows] = name SUBSEP old SUBSEP new SUBSEP size SUBSEP security
        count[group]++
        fixes[group] += security
        if (length(name) > w1) w1 = length(name)
        if (length(old) > w2) w2 = length(old)
        if (length(new) > w3) w3 = length(new)
    }

    function show(group, title,   i, j, n, k, order, f, arrow, cut, dot) {
        if (!count[group]) return
        printf "%s%s: %s%s", bold, title, packages(count[group]), reset
        if (fixes[group]) printf ", %s● %d for security%s", red bold, fixes[group], reset
        print ""
        # Sorts the rows of the group by name, since apt gives them in the
        # order it installs them
        n = 0
        for (i = 1; i <= rows; i++) {
            if (row_group[i] != group) continue
            k = i
            for (j = n; j > 0 && row[order[j]] > row[k]; j--) order[j + 1] = order[j]
            order[j + 1] = k
            n++
        }
        for (i = 1; i <= n; i++) {
            split(row[order[i]], f, SUBSEP)
            dot = (f[5] == 1) ? red bold "●" reset : " "
            arrow = (f[2] != "" && f[3] != "") ? "→" : " "
            # The part of the new version that stays the same is plain,
            # the part that changes is bold green
            cut = changed_from(f[2], f[3])
            printf "%s %-*s  %-*s %s%s%s %s%s%s%s%*s  %8s\n", dot, w1, f[1], w2, f[2],
                dim, arrow, reset, substr(f[3], 1, cut - 1), green bold,
                substr(f[3], cut), reset, w3 - length(f[3]), "", f[4]
        }
        print ""
    }

    function packages(count) {
        return count (count == 1 ? " package" : " packages")
    }

    # Where the new version starts to differ from the old one. If that is in
    # the middle of a number, it goes back to the start of it, so 2.11 to
    # 2.12 marks "12", not just "2". But 1.27 to 1.27.3 marks only ".3".
    function changed_from(old, new,   i) {
        i = 1
        while (i <= length(old) && substr(old, i, 1) == substr(new, i, 1)) i++
        if (substr(new, i, 1) ~ /[[:alnum:]]/)
            while (i > 1 && substr(new, i - 1, 1) ~ /[[:alnum:]]/) i--
        return i
    }

    END {
        if (!rows && !kept_count) {
            print "Everything is up to date"
            exit
        }
        show("upgrade", "To upgrade")
        show("install", "To install")
        show("remove", "To remove")
        if (kept_count) printf "%sKept back: %s%s\n %s\n\n", bold, packages(kept_count), reset, kept
        printf "%sDownload size:%s %s\n", bold, reset, total ? human(total) : "nothing, all in the cache"
    }
    ' <(printf '%s\n' "$files") <(printf '%s\n' "$dry_run")
}

# A small /boot can fill up while a new kernel is installed: its initramfs
# is written next to the old ones and apt-get then fails with
# "cpio: write error: No space left on device". apt only removes old
# kernels after the upgrade, which is too late, so if /boot is short on
# space they are removed first. If that is not enough, it warns.
# It is given the dry run of the upgrade, to see if a new kernel comes.
check_boot_space() {
    local plan=$1 avail need

    mountpoint -q /boot 2>/dev/null || return 0
    grep -Eq '^Inst linux-image-' <<<"$plan" || return 0
    read -r avail need < <(boot_space) || return 0
    ((avail < need)) || return 0

    echo
    echo "/boot has only $(size "$avail") free, a new kernel needs about $(size "$need")"
    remove_unused "Removing old kernels and other unused packages to make room in /boot"

    read -r avail need < <(boot_space) || return 0
    if ((avail < need)); then
        warn "/boot has only $(size "$avail") free, a new kernel needs about $(size "$need"). The upgrade may fail with 'No space left on device'. Remove old kernels or set COMPRESS=xz in /etc/initramfs-tools/initramfs.conf"
    fi
}

# Prints the free space of /boot and the space a new kernel needs there,
# in bytes. That is two of the biggest initramfs, one for the new
# initramfs and about as much again for the new kernel and its files.
boot_space() {
    local avail biggest

    avail=$(df --output=avail -B1 /boot | awk 'NR == 2 {print $1}')
    biggest=$(stat -c %s /boot/initrd.img-* 2>/dev/null | sort -n | tail -1)
    [[ $avail =~ ^[0-9]+$ && $biggest =~ ^[0-9]+$ ]] || return 1

    echo "$avail $((biggest * 2))"
}

# Keeps copies of the packages apt no longer needs, for --revert, then
# removes them, under the given heading
remove_unused() {
    local label=$1 removing

    mapfile -t removing < <(LC_ALL=C apt-get -s autoremove --purge | awk '/^(Remv|Purg) / {print $2}')
    if ((${#removing[@]})); then
        step "Keeping copies of $(plural ${#removing[@]} package) to be removed" save_debs "${removing[@]}"
    fi
    clean "$label" apt_get autoremove --purge -y
}

# Finishes an install that was cut short. dpkg sets up what it had
# unpacked, then apt installs again what dpkg was in the middle of
# unpacking. Changed config files are kept, like in the upgrade.
finish_cut_install() {
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold
    apt_get install -f -y
}

update_debian() {
    local plan="" changing residual

    # An install that was cut short, like by a power cut, leaves dpkg
    # halfway, and apt refuses to do anything until that is finished.
    # Not while apt or dpkg runs, since that leaves the same files.
    if compgen -G '/var/lib/dpkg/updates/*' >/dev/null &&
        ! grep -qsxE 'dpkg|apt|apt-get|unattended-upgr' /proc/[0-9]*/comm; then
        step "Finishing an install that was cut short" finish_cut_install
    fi

    step "Refreshing package lists" apt_update
    step "Checking what will change" show_upgrades plan
    if [[ -z $plan ]]; then
        warn "apt could not plan the upgrade, so no copies are kept for --revert"
    fi
    check_boot_space "$plan"

    # The packages that will be upgraded or removed, from lines like
    # "Inst name [old version] (...)" and "Remv name [old version]"
    mapfile -t changing < <(awk '/^Inst [^ ]+ \[|^Remv / {print $2}' <<<"$plan")
    if ((${#changing[@]})); then
        step "Keeping copies of $(plural ${#changing[@]} package) for --revert" save_debs "${changing[@]}"
    fi

    step "Upgrading packages" upgrade_debs "$(grep -cE '^(Inst|Remv) ' <<<"$plan")"
    remove_unused "Removing unused packages"
    clean "Cleaning the package cache" apt_get autoclean -y

    # binary:Package adds the architecture where it matters, like
    # libfoo:i386. Without it, purging what is left of that one would
    # remove an installed libfoo:amd64 instead.
    mapfile -t residual < <(dpkg-query -f '${binary:Package}\t${db:Status-Abbrev}\n' -W |
        awk '$2 ~ /^rc/ {print $1}')

    if ((${#residual[@]})); then
        clean "Purging leftover config of $(plural ${#residual[@]} package)" \
            apt_get purge -y "${residual[@]}"
    fi
}

# Upgrades the packages, given how many will change. On a terminal, the
# hundreds of lines apt prints go only to the log, and a progress bar shows
# instead, with apt's warnings, errors and totals. If it fails, the last
# lines are shown too.
upgrade_debs() {
    local total=$1 out status=0
    local show='^(Get:|[WE]: |Waiting for |Fetched |[0-9]+ upgraded, )'

    if ((!on_terminal || !total)); then
        apt_get full-upgrade -y
        return
    fi

    # apt reports its progress on 3, which goes around the log through 4
    echo
    out=$(mktemp)
    {
        apt_get full-upgrade -y -o APT::Status-Fd=3 3>&4 4>&- 2>&1 |
            log_text | tee -a "$LOG_FILE" "$out" | sed -unE "/$show/p" >&4
    } 4>&1 | upgrade_progress "$total" || status=1

    if ((status)); then
        show_end "$out"
    fi
    rm -f "$out"
    return "$status"
}

# Turns apt's progress lines, like "dlstatus:7:42.8:Retrieving file 7 of 9"
# and "pmstatus:curl:61.5:Unpacking curl (amd64)", into one progress bar for
# the download and one for the install. apt only says how far it is in
# percent, so that is turned into a number of packages. It never says 100
# for the install, so the bar is filled at the end if there was no error.
# The totals are shown last, and other lines right away.
#
# While downloading, the name comes from the line apt prints just after the
# progress line, so the bar is drawn again then. Such a line looks like one
# of these, the second from a source with no parts like "noble/main":
#   Get:7 http://archive.ubuntu.com/ubuntu noble/main amd64 curl amd64 8.5.0-2 [227 kB]
#   Get:8 https://example.com/deb ./ kubectl 1.28.2-1.1 [10.3 MB]
upgrade_progress() {
    local total=$1 line kind="" last="" name on_bar=0 failed=0 totals=()
    local count=0 downloading=Downloading
    local status='^(dl|pm)status:([^:]*)(:[a-z0-9]+)?:([0-9]+)[.,]?[0-9]*:(.*)$'
    # A name, maybe a CPU, a version and a size
    local package=' ([a-z0-9][a-z0-9+.-]*)( [a-z0-9-]+)? [0-9][^ ]* \['

    while IFS= read -r line; do
        if [[ $line =~ $status ]]; then
            kind=${BASH_REMATCH[1]}
            count=$((BASH_REMATCH[4] * total / 100))
            name=$downloading
            if [[ $kind == pm ]]; then
                # Like "Unpacking curl", without the " (amd64)"
                name=${BASH_REMATCH[5]% (*}
            elif ((count == total)); then
                name=Downloaded
            fi
            if ((on_bar)) && [[ $kind != "$last" ]]; then
                echo
            fi
            progress "$count" "$total" "$name"
            last=$kind
            on_bar=1
        elif [[ $line == Get:* ]]; then
            if [[ $last == dl && $line =~ $package ]] && ((count < total)); then
                downloading="Downloading ${BASH_REMATCH[1]}"
                progress "$count" "$total" "$downloading"
                on_bar=1
            fi
        elif [[ $line == "Fetched "* || $line =~ ^[0-9]+\ upgraded ]]; then
            totals+=("$line")
        elif [[ $line != pm*:* && $line != dlstatus:* ]]; then
            ((on_bar)) && echo
            on_bar=0
            echo "$line"
            if [[ $line == "E: "* ]]; then
                failed=1
            fi
        fi
    done

    if [[ $last == pm ]] && ((!failed)); then
        progress "$total" "$total" ""
    fi
    ((on_bar)) && printf '\n\n'
    if ((${#totals[@]})); then
        printf '%s\n' "${totals[@]}"
    fi
}

# Keeps a copy of the installed version of each package in the run's
# packages folder, so --revert can put it back. As many are made at the
# same time as there are CPUs, up to 8. dpkg-repack is installed if it is
# missing, since save_deb often needs it. Which packages were only installed because others need
# them is noted too, so --revert can mark them that way again.
save_debs() {
    local dir=$undo_run/packages cpus results out missing

    mkdir -p "$dir"

    if [[ ! -f $dir/auto ]]; then
        apt-mark showauto >"$dir/auto"
    fi

    if ! have dpkg-repack; then
        echo "Installing dpkg-repack, to rebuild the packages that can't be downloaded anymore"
        # apt's notes, like debconf's about apt-utils, are only shown
        # if the install fails
        if ! out=$(apt_get install -y -qq dpkg-repack 2>&1); then
            echo "$out"
        fi
    fi

    cpus=$(nproc)
    results=$(mktemp -d)
    at_once $((cpus < 8 ? cpus : 8)) "$results" save_deb "$@"
    mapfile -t missing < <(cat "$results"/* | sort)
    rm -rf "$results"

    echo "Kept copies of $(plural $(($# - ${#missing[@]})) package) in $dir ($(size "$(du -s -B1 "$dir" | cut -f 1)") in all)"
    if ((${#missing[@]})); then
        printf '%s\n' "${missing[@]}" >>"$dir/missing"
        warn "Could not keep a copy of ${missing[*]}, so --revert can't put them back"
    fi
}

# Keeps a copy of one package for save_debs, and prints its name if that
# fails. The copy comes from apt's cache, or is downloaded, or is rebuilt
# from the installed files with dpkg-repack. An old version often can't be
# downloaded anymore, since the package sources only list the newest one.
# The rebuilt ones are packed lightly, which is much faster and takes only
# a bit more space.
save_deb() {
    local name=$1 dir=$undo_run/packages version arch file

    read -r version arch < <(dpkg-query -W -f '${Version} ${Architecture}\n' "$name" 2>/dev/null) || return 0
    file=${name%:*}_${version//:/%3a}_$arch.deb

    cp "/var/cache/apt/archives/$file" "$dir/" 2>/dev/null ||
        (cd "$dir" && apt-get download -qq "${name%:*}:$arch=$version") >/dev/null 2>&1 ||
        (cd "$dir" && dpkg-repack --deb-option=-Zxz --deb-option=-z1 "$name") >/dev/null 2>&1 ||
        echo "$name"
}

# Shows how far a long loop has come, on one line that is drawn again in
# place each time, like "━━━━━━━╸──────────────────────  25%  42/168  curl".
# The filled part grows in half steps. Only on a terminal. The log keeps
# only the last drawing of the line.
progress() {
    local done=$1 total=$2 name=$3 width=30 half filled bar empty name_width
    ((on_terminal)) || return 0

    # A shorter bar leaves room for long names on a normal 80 wide terminal
    if ((columns < 100)); then
        width=20
    fi
    half=$((done * width * 2 / total))
    filled=$(((half + 1) / 2))
    bar=$(fade "$main_color" "$filled")
    if ((half % 2)); then
        bar=${bar/%━"$nocolor"/╸$nocolor}
    fi

    # The name is only cut if the terminal has no room for it, since a line
    # that wraps can't be drawn again in place
    name_width=$((columns - width - 11 - 2 * ${#total}))
    name_width=$((name_width < 0 ? 0 : name_width))

    printf -v empty '%*s' $((width - filled)) ''
    # \e[K clears what is left of a longer name drawn before this one
    printf '\r%s%s%s %s%3d%%%s  %*d/%d  %s%.*s%s\e[K' \
        "$bar" "$dim" "${empty// /─}$nocolor" "$bold" $((done * 100 / total)) "$nocolor" \
        ${#total} "$done" "$total" "$dim" "$name_width" "$name" "$nocolor"
}

# Runs the command once for each of the given items, up to `limit` at the
# same time. Each one writes its answer to its own file in the results
# folder, named 0, 1, 2 and so on, so the answers can be read in order. A
# progress bar counts the ones that are done, since nothing else shows
# until then.
at_once() {
    local limit=$1 results=$2 command=$3 items=("${@:4}") i running=() names=()

    # An empty line keeps the bar from running into the step's heading,
    # which is in the same color. --list has no steps, and its parts start
    # with an empty line already.
    ((on_terminal && !list_only && ${#items[@]})) && echo
    for i in "${!items[@]}"; do
        "$command" "${items[i]}" >"$results/$i" &
        names[$!]=${items[i]%% *}
        show_running

        while ((${#running[@]} >= limit)); do
            wait -n
            show_running
        done
    done

    # The last ones still running
    while ((${#running[@]})); do
        wait -n
        show_running
    done
    wait

    if ((on_terminal && ${#items[@]})); then
        printf '\n\n'
    fi
}

# Finds which ones at_once is still running, and draws its bar with the
# name of the first of them, or with no name once all are done
show_running() {
    read -rd '' -a running <<<"$(jobs -rp)"
    progress $((i + 1 - ${#running[@]})) ${#items[@]} "${names[${running[0]:-0}]:-}"
}

# dnf and yum keep a history of what they change, and can undo each
# change, so the IDs of the ones this run makes are noted for --revert
update_rpm() {
    local manager first last

    manager=$(rpm_manager)
    first=$(last_transaction "$manager")
    step "Upgrading packages" "$manager" upgrade -y --refresh
    clean "Removing unused packages" "$manager" autoremove -y
    last=$(last_transaction "$manager")

    if [[ $last != "$first" ]]; then
        seq $((${first:-0} + 1)) "$last" >"$undo_run/transactions"
    fi

    clean "Cleaning the package cache" "$manager" clean all
}

# Prints dnf, or yum on older systems that don't have it
rpm_manager() {
    if have dnf; then
        echo dnf
    else
        echo yum
    fi
}

# Prints the ID of the newest dnf or yum transaction, like 42
last_transaction() {
    LC_ALL=C "$1" history info last 2>/dev/null | awk -F ': *' '/^Transaction ID/ {print $2}'
}

update_arch() {
    step "Upgrading packages" pacman -Syu --noconfirm

    local orphans
    mapfile -t orphans < <(pacman -Qtdq || true)

    if ((${#orphans[@]})); then
        clean "Removing $(plural ${#orphans[@]} "orphaned package")" \
            pacman -Rns --noconfirm "${orphans[@]}"
    fi

    if have paccache; then
        clean "Cleaning the package cache" paccache -rk1
    else
        clean "Cleaning the package cache" pacman -Sc --noconfirm
    fi
}

update_system() {
    if have apt-get; then
        update_debian
    elif have dnf || have yum; then
        update_rpm
    elif have pacman; then
        update_arch
    else
        problem "No supported package manager found"
        return 0
    fi

    if have dkms; then
        step "Checking DKMS modules" check_dkms
    fi
}

# Shows the packages that have a newer version out, for --list, and
# changes nothing. apt's package lists are refreshed first, with a
# progress bar instead of apt's own lines.
list_packages() {
    local plan status out

    if have apt-get; then
        LC_ALL=C apt_update -qq -o APT::Status-Fd=1 2>&1 | apt_progress || return 1
        show_upgrades plan
    elif have dnf || have yum; then
        # check-update ends with 100 when there are updates
        out=$(LC_ALL=C "$(rpm_manager)" -q check-update --refresh)
        status=$?
        ((status == 0 || status == 100)) || return 1
        rpm_changes <<<"$out" | show_changes "To upgrade" package
    elif have pacman; then
        # checkupdates looks at fresh package lists without touching the
        # real ones, and ends with 2 when there are no updates. pacman -Qu
        # only knows the lists from the last sync, and ends with 1.
        if have checkupdates; then
            out=$(checkupdates)
            status=$?
        else
            echo "From the package lists of the last sync, install pacman-contrib for fresh ones:"
            out=$(pacman -Qu)
            status=$(($? == 1 ? 2 : $?))
        fi
        ((status == 0 || status == 2)) || return 1
        # Lines look like "curl 8.5.0-1 -> 8.6.0-1"
        awk 'NF {print $1 "|" $2 "|" $4}' <<<"$out" | show_changes "To upgrade" package
    else
        echo "No supported package manager found"
        return 1
    fi
}

# Turns the lines of dnf or yum check-update on stdin, like "curl.x86_64
# 8.6.0-1.el9 baseos", into lines for show_changes. yum can break a long
# line in two after the name. A list of obsolete packages can follow, which
# is left out. Of a package with more than one version installed, like the
# kernel, the newest one counts.
rpm_changes() {
    awk 'NR == FNR {sub(/^0:/, "", $2); old[$1] = $2; next}
        /^Obsoleting/ {exit}
        NF == 1 && $1 ~ /\.[a-z0-9_]+$/ {name = $1; next}
        NF == 2 && name != "" {$0 = name " " $0}
        {name = ""}
        NF == 3 && $1 in old {
            shown = $1
            sub(/\.[^.]*$/, "", shown)
            print shown "|" old[$1] "|" $2
        }' <(rpm -qa --qf '%{NAME}.%{ARCH} %{EVR}\n' | sort -V) -
}

# Shows lines like "curl|8.5.0|8.6.0" from stdin, sorted, with the changed
# part marked like in the upgrade table, under a title like
# "To upgrade: 3 snaps"
show_changes() {
    local title=$1 kind=$2 lines line name old new name_width=0 old_width=0

    mapfile -t lines < <(grep . | sort)
    if ((${#lines[@]} == 0)); then
        echo "Everything is up to date"
        return 0
    fi

    for line in "${lines[@]}"; do
        IFS='|' read -r name old new <<<"$line"
        name_width=$((${#name} > name_width ? ${#name} : name_width))
        old_width=$((${#old} > old_width ? ${#old} : old_width))
    done

    printf '%s%s: %s%s\n' "$bold" "$title" "$(plural ${#lines[@]} "$kind")" "$nocolor"
    for line in "${lines[@]}"; do
        IFS='|' read -r name old new <<<"$line"
        printf '  %-*s  %-*s %s→%s %s\n' "$name_width" "$name" "$old_width" "$old" \
            "$dim" "$nocolor" "$(mark_change "$old" "$new")"
    done
}

# Turns apt's progress lines, like "dlstatus:7:42.8:Retrieving file 7 of
# 9", into the progress bar. Other lines, like errors or "Trying again in
# 30s", are shown as they are, on a line of their own.
apt_progress() {
    local line on_bar=0

    while IFS= read -r line; do
        if [[ $line =~ ^dlstatus:.*file\ ([0-9]+)\ of\ ([0-9]+) ]]; then
            progress "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "package lists"
            on_bar=$on_terminal
            continue
        fi
        if [[ $line == dlstatus:* ]]; then
            continue
        fi

        if ((on_bar)); then
            echo
        fi
        on_bar=0
        echo "$line"
    done

    if ((on_bar)); then
        printf '\n\n'
    fi
}

# Removes the old revisions snap keeps after a refresh. A snap you turned
# off with "snap disable" shows as disabled too, but has no active
# revision, so it is left alone.
remove_disabled_snaps() {
    local name revision

    while read -r name revision; do
        clean "Removing snap $name revision $revision" \
            snap remove "$name" --revision="$revision"
    done < <(snap list --all | awk '
        $NF !~ /disabled/ {active[$1] = 1; next}
        {name[++n] = $1; revision[n] = $3}
        END {for (i = 1; i <= n; i++) if (name[i] in active) print name[i], revision[i]}')
}

# Shows the snaps that have a newer version out, for --list. A new build
# can have the same version, and then the revision is shown too.
list_snaps() {
    local out

    if ! out=$(snap refresh --list 2>&1); then
        echo "$out"
        return 1
    fi

    # Lines of both lists start with the name, version and revision. snap
    # can print other things too, like that there are warnings to read.
    awk 'NR == FNR {if (FNR > 1) {old[$1] = $2; rev[$1] = $3}; next}
        $1 in old && $2 == old[$1] {print $1 "|" $2 " rev " rev[$1] "|" $2 " rev " $3; next}
        $1 in old {print $1 "|" old[$1] "|" $2}' <(snap list) - <<<"$out" |
        show_changes "To upgrade" snap
}

update_snaps() {
    step "Refreshing snaps" refresh_snaps
    remove_disabled_snaps
}

# snap says nothing until it is done when its output also goes to the log,
# so on a terminal what it is working on is asked twice a second, like
# "Download snap "firefox" (7500) from channel "latest/stable" (45.20%)",
# and shown next to a spinner
refresh_snaps() {
    local out pid status=0

    if ((!on_terminal)); then
        snap refresh
        return
    fi

    out=$(mktemp)
    snap refresh >"$out" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        LC_ALL=C snap tasks --last=refresh 2>/dev/null | sed -nE 's/^Doing .*  -  +//p' | head -n 1
        sleep 0.5
    done | spinner
    wait "$pid" || status=1

    cat "$out"
    rm -f "$out"
    return "$status"
}

update_flatpaks() {
    step "Updating flatpaks" flatpak update -y
    clean "Removing unused flatpak runtimes" flatpak uninstall --unused -y
}

# Shows the flatpaks that have a newer version out, for --list. Many don't
# say their version, or have a new build of the same one, and then the
# commit is shown too. The branch is shown if it is not stable, since more
# than one of a runtime can be installed, like 23.08 and 24.08.
list_flatpaks() {
    local out

    out=$(flatpak remote-ls --updates --columns=application,branch,version,commit) || return 1
    awk -F '\t' '{id = $1 FS $2; commit = substr($4, 1, 12)}
        NR == FNR {old[id] = $3; old_commit[id] = commit; next}
        !(id in old) {next}
        {
            from = old[id]
            to = $3
            if (from == "" || to == "" || from == to) {
                from = from (from == "" ? "" : " ") old_commit[id]
                to = to (to == "" ? "" : " ") commit
            }
            print $1 ($2 == "stable" ? "" : " " $2) "|" from "|" to
        }' <(flatpak list --columns=application,branch,version,active) - <<<"$out" |
        show_changes "To upgrade" flatpak
}

user_run() {
    su - "$TARGET_USER" -c "export PATH=\"$user_bin:\$PATH\"; $1"
}

# Runs a command that cleans something, as the user, if they have the tool
clean_tool() {
    user_has "$1" && clean "$TARGET_USER: $2" user_run "$2"
}

user_has() {
    user_run "command -v $1" >/dev/null 2>&1
}

# Updates a tool of the user with the given command, if they have it. The
# third argument is the command that prints its version, if that can tell
# what the update changed. The fourth is the name to show next to the
# version, if it is not the first word of that command.
update_tool() {
    user_has "$1" && step "$TARGET_USER: $2" run_update "$2" "${3:-}" "${4:-}"
}

# Runs the update, then says what it changed, like "pyenv 2.9.0 → 2.9.1".
# With no command for the version, it shows the last line of the update.
# updated is the counter of update_user_tools.
run_update() {
    local command=$1 version=$2 name=${3:-${2%% *}} before after

    before=$(user_version "$version")
    live user_run "$command" || return 1
    after=$(user_version "$version")

    if [[ -z $before || -z $after ]]; then
        if [[ -n $last_line ]]; then
            echo "$last_line"
        fi
    elif [[ $before == "$after" ]]; then
        echo "$name $after, the same as before"
    else
        echo "$name $before → $(mark_change "$before" "$after")"
        updated=$((updated + 1))
    fi
}

# Prints the version in what the command says, with the commit if it ends
# with one, like "0.5.3 8b5f1d2" for v, where the version rarely changes
user_version() {
    if [[ -n $1 ]]; then
        user_run "$1" 2>/dev/null </dev/null | grep -oE '[0-9]+(\.[0-9]+)+[^ ]*( [0-9a-f]{7,}$)?' | head -n 1
    fi
}

# Finds the home of the user whose toolchains and caches to look after, and
# the folders their tools are usually in
find_user() {
    if [[ -z $TARGET_USER ]]; then
        warn "Not touching toolchains or caches: no user to do it for, see --user"
        return 1
    fi

    user_home=$(getent passwd "$TARGET_USER" | cut -d: -f6)

    if [[ -z $user_home ]]; then
        problem "No such user: $TARGET_USER"
        return 1
    fi

    user_bin="$user_home/.nimble/bin:$user_home/.cargo/bin:$user_home/.local/bin"
    user_bin+=":$user_home/.pyenv/bin:/usr/local/go/bin"
}

update_user_tools() {
    local before=$steps updated=0
    local nims=$user_home/.choosenim/toolchains

    update_tool rustup "rustup update" "rustc --version"
    update_tool choosenim "choosenim update self" "choosenim --version"
    # The version of devel rarely changes, so its commit is looked at too.
    # For stable it is the newest one here, since devel can be in use.
    update_tool choosenim "choosenim update devel" \
        "$nims/nim-#devel/bin/nim --version | awk '/Version/ {v = \$4} /git hash/ {print v, substr(\$3, 1, 7)}'" "nim devel"
    update_tool choosenim "choosenim update stable" \
        "ls $nims | grep -E '^nim-[0-9.]+\$' | sort -V | tail -n 1" "nim stable"
    update_tool nimble "nimble -y install nimble" "nimble --version"
    update_tool v "v up" "v version"

    # "pyenv update" comes from a plugin. Without it, pyenv is a git clone.
    if grep -qx update < <(user_run "pyenv commands" 2>/dev/null); then
        update_tool pyenv "pyenv update" "pyenv --version"
    elif [[ -d $user_home/.pyenv/.git ]]; then
        update_tool git "git -C ~/.pyenv pull --ff-only" "pyenv --version"
    fi

    # uv can only update itself when it came from its own installer, which
    # leaves this file behind
    if [[ -f $user_home/.config/uv/uv-receipt.json ]]; then
        update_tool uv "uv self update" "uv --version"
    fi

    if ((steps == before)); then
        echo
        echo "No toolchains found for $TARGET_USER"
    fi
    note_change "$updated" toolchain
}

# Only cleans what is safe to lose: the go build cache is rebuilt as needed,
# and uv prune keeps what is still in use. The go module cache and the rest
# of the uv cache are left alone, so nothing has to be downloaded again.
clean_user_caches() {
    local before=$steps

    clean_tool go "go clean -cache"
    clean_tool uv "uv cache prune"
    clean_tool pip "pip cache purge"

    if ((steps == before)); then
        echo
        echo "No go, uv or pip found for $TARGET_USER"
    fi
}

# Shows which tools in the GitHub list have a newer release out. Each line
# of the list is the repo, like jesseduffield/lazygit, then the command if
# it is not named like the repo, then a pattern for the file to download
# if the right one is not picked. Anything after a # is left out. Up to 8
# tools are checked at the same time.
check_github_tools() {
    local lines line repo command pattern tools=() width=0 results i upgrade message color
    local messages=()

    mapfile -t lines < <(sed -E 's/#.*//; /^[[:space:]]*$/d' "$GITHUB_LIST")

    # The command goes first, so the tools can be sorted by it
    for line in "${lines[@]}"; do
        read -r repo command pattern <<<"$line"
        command=${command:-${repo#*/}}
        tools+=("$command $repo $pattern")
        if ((${#command} > width)); then
            width=${#command}
        fi
    done

    mapfile -t tools < <(printf '%s\n' "${tools[@]}" | grep . | sort)

    results=$(mktemp -d)
    at_once 8 "$results" check_github_tool "${tools[@]}"

    # Each answer is the upgrade to note, if any, then the line to show,
    # then the other copies of the tool
    for i in "${!tools[@]}"; do
        messages+=("$(sed -n 2p "$results/$i")")
    done
    for i in $(newer_first "${messages[@]}"); do
        {
            read -r upgrade
            read -r message
            if [[ -n $upgrade ]]; then
                github_upgrades+=("$upgrade")
            fi

            color=$(message_color "$message")
            printf '%-*s  %s%s%s\n' "$width" "${tools[i]%% *}" "$color" "$(mark_tag_change "$message" "$color")" "$nocolor"
            cat
        } <"$results/$i"
    done
    rm -rf "$results"

    show_counts "${messages[@]}"
}

# Checks one tool, given as its command, repo and pattern. The first line
# it prints is for upgrade_github_tools: a newer release with a file for
# this machine, with apt or dnf if the tool came from them but the release
# only has a plain file for it. It is empty if there is none. The second
# line is its version and if a newer one is out, like the Docker images
# get. Other copies of it are listed below, since only the first one, the
# one the user runs, is looked after.
check_github_tool() {
    local command repo pattern paths path version release latest
    local kind url sums from="" message upgrade=""

    read -r command repo pattern <<<"$1"
    mapfile -t paths < <(tool_paths "$command")
    path=${paths[0]:-}

    if [[ -z $path ]]; then
        message="not installed"
    elif ! version=$(tool_version "$path"); then
        message="could not check: it does not say its version"
    else
        mapfile -t release < <(latest_release "$repo")
        latest=${release[0]:-}

        if [[ -z $latest ]] && github_limit_reached; then
            message="could not check: GitHub's hourly limit is used up, try later or see SYSUPDATE_GITHUB_TOKEN"
        elif [[ -z $latest ]]; then
            message="could not check: no release found for $repo"
        elif ! version_newer "$latest" "$version"; then
            message="up to date ($version)"
        else
            message="$version → $latest"
            if ! same_major "$version" "$latest"; then
                message+=", a new major version"
            fi

            kind=$(package_kind "$path")
            url=$(printf '%s\n' "${release[@]:1}" | pick_asset "$pattern" "$kind")
            if [[ -z $url && $kind != file ]]; then
                url=$(printf '%s\n' "${release[@]:1}" | pick_asset "$pattern" file)
            fi
            sums=$(printf '%s\n' "${release[@]:1}" | checksums_url "$url")

            # A tool from apt or dnf whose release has only a plain file
            # is not put over the packaged one, but next to it. A distro's own
            # packages put nothing in /usr/local, so a tool there came from
            # a downloaded one, like hugo's .deb, and is upgraded in place.
            if [[ $kind != file && -n $url && $url != *.$kind && $path != /usr/local/* ]]; then
                from=$(package_manager "$kind")
                message+=" (came from $from, newer release on GitHub)"
            fi

            if [[ -n $url ]]; then
                upgrade="$command|$path|$version|$latest|$url|$sums|$from"
            else
                message+=" (no file for this machine, see --help)"
            fi
        fi
    fi

    printf '%s\n' "$upgrade" "$message"

    for path in "${paths[@]:1}"; do
        printf '    %salso at %s (%s), which is left alone%s\n' "$dim" "$path" \
            "$(tool_version "$path" || echo "no version")" "$nocolor"
    done
}

# Prints where the tool is, the way the user would find it: in their own
# folders first, then the system ones. Links are followed to the real
# file, and each file is printed once.
tool_paths() {
    local path

    PATH="${user_bin:+$user_bin:}$PATH" type -aP "$1" | while read -r path; do
        readlink -f "$path"
    done | awk '!seen[$0]++'
}

# Prints the version a program says it is, like 0.67.0. It is asked with
# --version, then -V, then version, since tools differ. Only an answer
# from a run that went fine counts: hugo fails on --version and prints its
# help, which has a time like 22:30:00.00 in it. The program runs as the
# owner of the file, so one in a user's home never runs as root. The owner
# is given by its number, since a file unpacked from an archive can belong
# to a number no user on this machine has.
tool_version() {
    local path=$1 uid gid flag out version

    read -r uid gid < <(stat -c '%u %g' "$path")
    for flag in --version -V version; do
        out=$(setpriv --reuid "$uid" --regid "$gid" --clear-groups -- \
            timeout 5 "$path" "$flag" </dev/null 2>&1) || continue
        version=$(grep -oE '[0-9]+(\.[0-9]+)+' <<<"$out" | head -n 1)

        if [[ -n $version ]]; then
            echo "$version"
            return 0
        fi
    done

    return 1
}

# Asks GitHub for the newest release of the repo. Prints its version, like
# 0.67.0 for the tag v0.67.0, then the address of each file in it.
latest_release() {
    local json

    json=$(curl -fsL --max-time 20 -K <(github_auth) \
        "https://api.github.com/repos/$1/releases/latest") || return 1

    grep -oE '"tag_name": *"[^"]*"' <<<"$json" | head -n 1 |
        grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
    grep -oE '"browser_download_url": *"[^"]*"' <<<"$json" | cut -d '"' -f 4
}

# Says if GitHub stopped answering because the checks for this hour are
# used up. Asking this does not count as a check.
github_limit_reached() {
    local json

    json=$(curl -fsL --max-time 20 -K <(github_auth) https://api.github.com/rate_limit) || return 1
    [[ ${json//[[:space:]]/} =~ \"rate\":\{[^}]*\"remaining\":0[,}] ]]
}

# GitHub only answers 60 questions an hour without a token, which a long
# list can use up. With SYSUPDATE_GITHUB_TOKEN set, prints the line that
# makes curl send it. It is given to curl as a config file, since on the
# command line every user on the machine could see it.
github_auth() {
    if [[ -n ${SYSUPDATE_GITHUB_TOKEN:-} ]]; then
        printf 'header = "Authorization: Bearer %s"\n' "$SYSUPDATE_GITHUB_TOKEN"
    fi
}

# Says how the program got there: from a .deb, from an .rpm, or as a file
package_kind() {
    if have dpkg && dpkg -S "$1" >/dev/null 2>&1; then
        echo deb
    elif have rpm && rpm -qf "$1" >/dev/null 2>&1; then
        echo rpm
    else
        echo file
    fi
}

# Prints the package manager that installs the given kind of package
package_manager() {
    if [[ $1 == deb ]]; then
        echo apt
    else
        rpm_manager
    fi
}

# Picks the file for this machine from the addresses on stdin. With a
# pattern, it is the first file whose name matches it. Without one, files
# for other systems or CPUs, checksums and sources are left out, and so
# are .deb and .rpm files unless the program came from one. Of the rest,
# the shortest name wins, which is usually the plain build, like gnu over
# musl or hugo over hugo_extended.
pick_asset() {
    local pattern=$1 kind=$2 arch url name lower best="" best_name=""

    case $(uname -m) in
    x86_64) arch='x86_64|amd64|x64' ;;
    aarch64) arch='aarch64|arm64' ;;
    armv7l) arch='armv7|armhf' ;;
    *) arch=$(uname -m) ;;
    esac

    while read -r url; do
        name=${url##*/}
        lower=${name,,}

        if [[ -n $pattern ]]; then
            if [[ $name =~ $pattern ]]; then
                echo "$url"
                return 0
            fi
            continue
        fi

        if [[ ! $lower =~ $arch ]] ||
            [[ $lower =~ darwin|macos|apple|windows|win32|win64|\.exe|freebsd|netbsd|openbsd|dragonfly|solaris|illumos|android ]] ||
            [[ $lower =~ \.(sha[0-9]+|md5|asc|sig|pem|sbom|json|txt|spec|dsc|changes)$|\.src\.rpm$ ]]; then
            continue
        fi

        case $lower in
        *.deb) [[ $kind == deb ]] || continue ;;
        *.rpm) [[ $kind == rpm ]] || continue ;;
        *) [[ $kind == file ]] || continue ;;
        esac

        if [[ -z $best || ${#name} -lt ${#best_name} ]]; then
            best=$url
            best_name=$name
        fi
    done

    [[ -n $best ]] && echo "$best"
}

# Picks the list of checksums for the file from the addresses on stdin:
# one just for it, like ripgrep's .tar.gz.sha256, or one for the whole
# release, like checksums.txt or SHA256SUMS. Prints nothing if there is
# none.
checksums_url() {
    local urls

    urls=$(cat)
    if [[ -z $1 ]]; then
        return 0
    fi

    grep -xF "$1.sha256" <<<"$urls" ||
        grep -iE '/[^/]*(sha256sums|checksums)(\.txt)?$' <<<"$urls" | head -n 1
}

# Offers to upgrade each tool that has a newer release out, asking before
# each one, so with no one to ask, like when run from cron, it does nothing
# unless --yes is given. A new major version can break things, so --yes
# never says yes to it, like with the Docker images. A tool that came from
# apt or dnf, whose release has no package for it, can be installed in
# /usr/local/bin, which comes first. --yes never does that, since the tool
# then comes from somewhere else.
upgrade_github_tools() {
    local upgrade command path version latest url sums from major
    local i=0 upgraded=0 question_number="" answer_all no_gap=0

    if ((${#github_upgrades[@]} == 0)); then
        return 0
    fi

    can_ask_each "GitHub tools" || return 0
    ask_all "${#github_upgrades[@]}" "Upgrade all, but ask about new major versions and tools from apt or dnf?"

    for upgrade in "${github_upgrades[@]}"; do
        IFS='|' read -r command path version latest url sums from <<<"$upgrade"
        i=$((i + 1))
        question_number=$i/${#github_upgrades[@]}

        if [[ -n $from ]]; then
            major=""
            same_major "$version" "$latest" || major=", a new major version,"
            if ((assume_yes)); then
                question_gap
                echo "Not installing $command $latest from GitHub: it came from $from, and --yes never changes that"
                continue
            fi
            ask_anyway "$command $version came from $from, a newer release is on GitHub. Install $latest$major in /usr/local/bin? The $from copy stays." || continue
            step "Installing $command $latest from GitHub" upgrade_github_tool "$command" "/usr/local/bin/$command" "$latest" "$url" "$sums" &&
                upgraded=$((upgraded + 1))
            continue
        fi

        if same_major "$version" "$latest"; then
            ask "Upgrade $command from $version to $latest?" || continue
        elif ((assume_yes)); then
            question_gap
            echo "Not upgrading $command to $latest: --yes never says yes to a new major version"
            continue
        else
            ask_anyway "Upgrade $command from $version to $latest, a new major version?" || continue
        fi

        step "Upgrading $command to $latest" upgrade_github_tool "$command" "$path" "$latest" "$url" "$sums" &&
            upgraded=$((upgraded + 1))
    done

    note_change "$upgraded" "GitHub tool"
}

# Downloads the release file into a folder of its own, installs it from
# there, and removes the folder. Others can read the folder, so a tool
# in a user's home can be tried out as that user.
upgrade_github_tool() {
    local dir status=0

    dir=$(mktemp -d)
    chmod 755 "$dir"
    install_release "$dir" "$@" || status=1
    rm -rf "$dir"

    return "$status"
}

# Checks the downloaded file against the release's checksums, then
# installs it: a .deb or .rpm with the package manager, anything else by
# taking the program out of it and putting it where the old one was.
install_release() {
    local dir=$1 command=$2 path=$3 latest=$4 url=$5 sums=$6 file=$1/${5##*/}

    echo "Downloading $url"
    curl -fsSL --max-time 600 -o "$file" "$url" || return 1
    check_sum "$file" "$url" "$sums" || return 1

    case $file in
    *.deb) save_debs "$(dpkg-deb -f "$file" Package)" && apt_get install -y "$file" ;;
    *.rpm) if have dnf; then dnf install -y "$file"; else rpm -U "$file"; fi ;;
    *) replace_tool "$dir" "$file" "$command" "$path" "$latest" ;;
    esac
}

# Checks the file against the release's checksums. A release with none,
# or none for this file, can't be checked, so the file is let through,
# but it says so. If there are checksums but they can't be downloaded,
# the file is not let through.
check_sum() {
    local file=$1 url=$2 sums=$3 name=${2##*/} list want got

    if [[ -z $sums ]]; then
        echo "The release has no checksums, so the download is not checked"
        return 0
    fi

    if ! list=$(curl -fsSL --max-time 30 "$sums"); then
        echo "Could not download ${sums##*/} to check the download, so it is not installed"
        return 1
    fi

    # Lines look like "<sum>  <name>" or "<sum> *<name>", or just the sum
    # in a file for this one file only, like ripgrep's .sha256 files
    want=$(awk -v n="$name" '{f = $NF; sub(/^\*/, "", f); sub(/^.*\//, "", f)} NF == 1 || f == n {print $1; exit}' <<<"$list" |
        grep -oiE '^[0-9a-f]{64}$') || {
        echo "No sha256 for $name in ${sums##*/}, so the download is not checked"
        return 0
    }

    got=$(sha256sum "$file" | cut -d ' ' -f 1)
    if [[ ${got,,} != "${want,,}" ]]; then
        echo "The download does not match its sha256 in ${sums##*/}"
        return 1
    fi

    echo "The download matches its sha256 in ${sums##*/}"
}

# Takes the program out of the downloaded file, makes sure it runs and
# says it is the new version, then puts it in place of the old one, with
# the same owner and permissions. It is moved over the old one, so a copy
# that is running right now keeps working. If there is no old one, it is
# owned by root.
replace_tool() {
    local dir=$1 file=$2 command=$3 path=$4 latest=$5 new version

    mkdir "$dir/out"
    case $file in
    *.tar.* | *.tgz | *.tbz | *.tbz2 | *.txz) tar -xf "$file" -C "$dir/out" || return 1 ;;
    *.zip) unzip -q "$file" -d "$dir/out" || return 1 ;;
    *.gz) gunzip -c "$file" >"$dir/out/$command" || return 1 ;;
    *) cp "$file" "$dir/out/$command" ;;
    esac

    # A plain file has to be made runnable. In an archive it already is,
    # which tells it apart from other files with its name, like the
    # shell completions.
    if [[ -f $dir/out/$command ]]; then
        chmod +x "$dir/out/$command"
    fi

    new=$(find "$dir/out" -type f -name "$command" -perm -u=x | head -n 1)
    if [[ -z $new ]]; then
        echo "There is no $command in ${file##*/}"
        return 1
    fi

    if [[ -e $path ]]; then
        chown --reference="$path" "$new"
        chmod --reference="$path" "$new"
    else
        chown root: "$new"
        chmod 755 "$new"
    fi

    version=$(tool_version "$new")
    if [[ $version != "$latest" ]]; then
        echo "The new $command says it is ${version:-no version}, not $latest, so it is not put in place"
        return 1
    fi

    if [[ -e $path ]]; then
        save_file "$path" "$command $(tool_version "$path" || echo "(no version)")"
    else
        save_new_file "$path" "$command $latest"
    fi
    cp -p "$new" "$path.new" && mv -f "$path.new" "$path" || return 1
    echo "Put $command $latest in $path"
}

docker_running() {
    if docker info >/dev/null 2>&1; then
        return 0
    fi

    problem "Docker is not running"
    return 1
}

prune_docker() {
    if ask "Delete stopped containers, dangling images, unused networks and the build cache?"; then
        prune_images=1
        clean "Deleting stopped containers" docker container prune -f
        clean "Deleting dangling images" docker image prune -f
        clean "Deleting unused networks" docker network prune -f
        clean "Trimming the build cache" docker builder prune -f
    fi

    if ((clean_docker_volumes)) && keeps_named_volumes && ask "Delete unused anonymous volumes?"; then
        clean "Deleting unused anonymous volumes" docker volume prune -f
    fi
}

# Docker older than 23.0, which is API 1.42, also deletes named volumes
# with "docker volume prune", so there it is skipped. The API version is
# the one the client and the server agreed on, so an old one on either
# side counts.
keeps_named_volumes() {
    local api

    api=$(docker version --format '{{.Client.APIVersion}}' 2>/dev/null)
    if [[ -n $api ]] && ! version_newer 1.42 "$api"; then
        return 0
    fi

    warn "Not deleting unused volumes: Docker older than 23.0 would delete named ones too"
    return 1
}

# Splits an image name like ghcr.io/owner/app:1.2 into image_registry,
# image_repo and image_tag. A name with no registry host in front, like
# grafana/grafana or nginx, lives on Docker Hub.
parse_image() {
    local image=${1%@*} first=${1%%/*}

    image_tag=latest
    if [[ ${image##*/} == *:* ]]; then
        image_tag=${image##*:}
        image=${image%:*}
    fi

    image_registry=docker.io
    image_repo=$image
    if [[ $image == */* && ($first == *.* || $first == *:* || $first == localhost) ]]; then
        image_registry=$first
        image_repo=${image#*/}
    fi

    if [[ $image_registry == docker.io || $image_registry == index.docker.io ]]; then
        image_registry=registry-1.docker.io
        if [[ $image_repo != */* ]]; then
            image_repo=library/$image_repo
        fi
    fi
}

# Registries let anyone read public images with a short lived token.
# Knocking on /v2/ without one tells us where to get it. Prints nothing
# if the registry does not ask for a token at all.
registry_token() {
    local header realm service

    header=$(curl -s -o /dev/null -D - --max-time 20 "https://$image_registry/v2/" |
        tr -d '\r' | grep -i '^www-authenticate: bearer')
    if [[ -z $header ]]; then
        return 0
    fi

    realm=$(sed -nE 's/.*realm="([^"]+)".*/\1/p' <<<"$header")
    service=$(sed -nE 's/.*service="?([^",]+)"?.*/\1/p' <<<"$header")

    curl -fs --max-time 20 -G "$realm" \
        --data-urlencode "service=$service" \
        --data-urlencode "scope=repository:$image_repo:pull" |
        sed -nE 's/.*"(access_)?token" *: *"([^"]+)".*/\2/p'
}

# Prints every tag of the image, one per line. Big repos send their tags
# in pages, with a "link" header pointing to the next one. We ask for one
# huge page first, since fetching grafana/loki's 28k tags 1000 at a time
# takes 40s. Registries that refuse pages that big, like public.ecr.aws,
# get asked again for pages of 1000.
registry_tags() {
    local token=$1 tags_url="https://$image_registry/v2/$image_repo/tags/list"
    local url="$tags_url?n=100000" out auth=() pages=0

    if [[ -n $token ]]; then
        auth=(-H "Authorization: Bearer $token")
    fi

    while [[ -n $url ]] && ((pages++ < 50)); do
        out=$(curl -sL --max-time 30 -D - "${auth[@]}" "$url") || return 1

        if ! grep -q '"tags"' <<<"$out"; then
            if [[ $url == "$tags_url?n=100000" ]]; then
                url="$tags_url?n=1000"
                continue
            fi
            return 1
        fi

        tr -d '\r\n ' <<<"$out" | grep -o '"tags":\[[^]]*\]' |
            sed 's/^"tags":\[//; s/\]$//' | tr ',' '\n' | tr -d '"'

        url=$(tr -d '\r' <<<"$out" | grep -i '^link:' |
            sed -nE 's/.*<([^>]+)>.*rel="?next.*/\1/p')
        if [[ -n $url && $url != http* ]]; then
            url="https://$image_registry$url"
        fi
    done
}

# Turns a version tag into a pattern that matches tags of the same shape,
# so 1.27.4-alpine3.24 is only compared with other X.Y.Z-alpineN.N tags.
# Fails for tags that are not versions, like latest or bookworm. Tags with
# one number, like 3 or 3-slim, also fail: they move to each new 3.x
# release on their own, so there is no newer tag to find.
tag_shape() {
    [[ $1 =~ ^v?[0-9]+\.[0-9] ]] || return 1

    printf '^%s$\n' "$(sed -E 's/\./\\./g; s/[0-9]+/[0-9]+/g' <<<"$1")"
}

# Ubuntu's LTS releases are the .04 of even years, like 22.04 and 24.04.
# If we are on one, only the next LTS is worth knowing about, not 24.10.
# Gets the tags on stdin and passes on the ones to compare with.
ubuntu_lts_tags() {
    local lts='^[0-9]*[02468]\.04$'

    if [[ $image_repo == *library/ubuntu && $image_tag =~ $lts ]]; then
        grep -E "$lts"
    else
        cat
    fi
}

# Prints the version each tag on stdin starts with, like 12.4.1 for
# 12.4.1-runtime-ubuntu22.04
tag_version() {
    sed -E 's/^(v?[0-9]+(\.[0-9]+)*).*/\1/'
}

# Picks the tag with the given version. It keeps the rest of the tag we
# have, like ubuntu22.04, if that tag is out. If not, it takes the one
# with the newest rest, since the tags come sorted.
version_tag() {
    local version=$1 rest=$2 tags=$3

    if grep -qxF "$version$rest" <<<"$tags"; then
        echo "$version$rest"
    else
        awk -v v="$version" 'index($0, v) == 1 && substr($0, length(v) + 1) !~ /^[0-9.]/' <<<"$tags" |
            tail -n 1
    fi
}

# Picks the newest of the given tags, both in the same major version as
# the tag we have and overall. Fails if we already have the newest.
# For upgrade_images, a newer tag in the same major is given on a second
# line, and a new major on a third.
#
# Only the version a tag starts with counts. So for CUDA's
# 12.4.1-runtime-ubuntu22.04, a newer CUDA is an upgrade, but the same
# CUDA on a newer Ubuntu is not.
#
# Some tags hold a second version, like netbox's v4.1-3.0.2: netbox 4.1
# in version 3.0.2 of its image. Both versions count there, so a fix of
# the image alone, like v4.5-3.4.0 to v4.5-3.4.2, is an upgrade too. A new
# major in either one can need manual steps, so the same major means the
# same first number in both.
newer_tags() {
    local tag=$1 tags version rest versions major same newest

    tags=$(printf '%s\n' "$tag" "$2" | sort -uV)
    version=$(tag_version <<<"$tag")
    rest=${tag#"$version"}
    major=$(grep -oE '[0-9]+' <<<"$version" | head -n 1)

    if [[ $rest =~ ^-v?([0-9]+)\. ]]; then
        same=$(grep -E "^v?$major\.[0-9.]*-v?${BASH_REMATCH[1]}\." <<<"$tags" | tail -n 1)
        newest=$(tail -n 1 <<<"$tags")
    else
        versions=$(tag_version <<<"$tags" | sort -uV)
        same=$(version_tag "$(grep -E "^v?$major\." <<<"$versions" | tail -n 1)" "$rest" "$tags")
        newest=$(version_tag "$(tail -n 1 <<<"$versions")" "$rest" "$tags")
    fi

    if [[ $same != "$tag" && $newest != "$same" ]]; then
        printf '%s\n' "$tag → $same ($newest also out)" "tag $same" "$newest"
    elif [[ $same != "$tag" ]]; then
        printf '%s\n' "$tag → $same" "tag $same"
    elif [[ $newest != "$tag" ]]; then
        printf '%s\n' "$tag → $newest, a new major version" "" "$newest"
    else
        return 1
    fi
}

# The digest of the image the registry has under our tag. Docker keeps
# the digest of every image it pulls, so if ours differs, a newer image
# is out under the same tag.
registry_digest() {
    local token=$1 auth=()

    if [[ -n $token ]]; then
        auth=(-H "Authorization: Bearer $token")
    fi

    curl -sIL --max-time 20 "${auth[@]}" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://$image_registry/v2/$image_repo/manifests/$image_tag" |
        tr -d '\r' | grep -i '^docker-content-digest:' | tail -n 1 | cut -d ' ' -f 2
}

# Prints what is out for one image. A version tag is first compared with
# newer tags. If there are none, or the tag is not a version (latest,
# bookworm-slim, 3-slim), the image is compared with the one the registry
# has under the same tag. That also catches rebuilds of the same version.
# A new major version being out is noted, but the rebuild is still checked,
# since images like ubuntu:24.04 are rebuilt often with security fixes.
check_image() {
    local token tags shape remote message="" action="" major="" note=""

    parse_image "$1"
    token=$(registry_token)

    if shape=$(tag_shape "$image_tag"); then
        if ! tags=$(registry_tags "$token") || [[ -z $tags ]]; then
            echo "could not check"
            return 0
        fi

        { read -r message; read -r action; read -r major; } < <(
            newer_tags "$image_tag" "$(grep -E "$shape" <<<"$tags" | ubuntu_lts_tags)")

        # A newer tag in our major, shown as "1.2 → 1.3"
        if [[ -n $action ]]; then
            printf '%s\n' "$message" "$action" "$major"
            return 0
        fi

        # Or only a new major, shown as "1.2 → 2.0, a new major version",
        # unless the image we have was rebuilt or can't be checked
        note=${major:+ ($major also out)}
    fi

    # Tags like grafana/loki's main-9e3d262 are a build of a branch at one
    # commit, not a release, so no version tag holds the same image
    if [[ $image_tag =~ ^(main|master|dev|develop)-[0-9a-f]{7,40}(-|$) ]]; then
        note=" (development build, not a release)"
    fi

    remote=$(registry_digest "$token")

    if [[ -z $remote ]]; then
        message="could not check$note"
    elif grep -qF "$remote" < <(docker image inspect --format '{{join .RepoDigests " "}}' "$1"); then
        message=${message:-up to date$note}
    else
        message="newer image out under the same tag$note"
        action=pull
    fi

    printf '%s\n' "$message" "$action" "$major"
}

# One line per container with the image it was made from, the ID of that
# image, its name and state. Containers started by Docker Compose also get
# their compose files, project, service and folder, so we know where they
# came from and how to recreate them.
#
# The image is written the way `docker images` shows it: a container may
# name it docker.io/library/nginx or just nginx, with no tag meaning latest.
list_containers() {
    local format='{{.Config.Image}}|{{.Image}}|{{.Name}}|{{.State.Status}}'

    format+='|{{index .Config.Labels "com.docker.compose.project.config_files"}}'
    format+='|{{index .Config.Labels "com.docker.compose.project"}}'
    format+='|{{index .Config.Labels "com.docker.compose.service"}}'
    format+='|{{index .Config.Labels "com.docker.compose.project.working_dir"}}'

    docker ps -aq | xargs -r docker inspect --format "$format" |
        sed 's/<no value>//g' |
        awk -F '|' -v OFS='|' '{
            sub(/^docker\.io\//, "", $1)
            sub(/^library\//, "", $1)
            if ($1 !~ /:[^\/]*$/) $1 = $1 ":latest"
            sub(/^\//, "", $3)
            print
        }'
}

# Ends the line of an image with the containers made from it, if any, like
# "used by web, db (exited)", after a gap that lines them up. The compose
# file each came from is shown when an upgrade is offered, to keep this list
# short. A container still running an older copy of the image, from before
# the last pull, is pointed out.
# A name pinned by digest, like nginx:1.27@sha256:..., may not be known to
# docker image inspect, and needs no such note anyway.
image_containers() {
    local name=$1 gap=$2 id ref image_id container state note used=""

    id=$(image_id "$name")

    while IFS='|' read -r ref image_id container state _; do
        if [[ $ref != "$name" ]]; then
            continue
        fi

        note=""
        if [[ $state != running ]]; then
            note=$state
        fi
        if [[ -n $id && $image_id != "$id" ]]; then
            note+="${note:+, }older copy: recreate it"
        fi
        used+="${used:+, }$cyan$bold$container$nocolor${note:+ $yellow($note)$nocolor}"
    done <<<"$docker_containers"

    if [[ -n $used ]]; then
        printf '%*s  %sused by%s %s' "$gap" "" "$dim" "$nocolor" "$used"
    fi
    echo
}

# Shows which images on this machine have a newer version out, and which
# containers use them. Nothing is pulled here: it only notes the upgrades
# it found, for upgrade_images to offer with --upgrade-images.
check_images() {
    local images i width=0 message_width=0 results message action major color pinned ref messages=()
    local pinned_message="pinned by digest, not checked"

    mapfile -t images < <(docker images --format '{{.Repository}}:{{.Tag}}' |
        grep -v '<none>' | sort -u)
    results=$(mktemp -d)

    at_once 8 "$results" check_image "${images[@]}"
    for i in "${!images[@]}"; do
        messages+=("$(sed -n 1p "$results/$i")")
        if ((${#images[i]} > width)); then
            width=${#images[i]}
        fi
        if ((${#messages[i]} > message_width)); then
            message_width=${#messages[i]}
        fi
    done

    docker_containers=$(list_containers)
    container_layers=$(list_container_layers)

    # Containers pinned to an image by its digest, like nginx@sha256:...,
    # are shown but not checked: a digest names one exact image, so there
    # is no newer one to find. Only the first 12 of the 64 characters of
    # the digest are shown, like docker does with image IDs.
    mapfile -t pinned < <(cut -d '|' -f 1 <<<"$docker_containers" | grep '@sha256:' | sort -u)
    for ref in "${pinned[@]}"; do
        if ((${#ref} - 52 > width)); then
            width=$((${#ref} - 52))
        fi
        if ((${#pinned_message} > message_width)); then
            message_width=${#pinned_message}
        fi
    done

    # Each answer is a line to show, then what an upgrade in the same major
    # would do and the new major, if any, which upgrade_images picks up later
    for i in $(newer_first "${messages[@]}"); do
        message="" action="" major=""
        { read -r message; read -r action; read -r major; } <"$results/$i"

        color=$(message_color "$message")
        printf '%-*s  %s%s%s' "$width" "${images[i]}" "$color" "$(mark_tag_change "$message" "$color")" "$nocolor"
        image_containers "${images[i]}" $((message_width - ${#message}))

        if [[ -z $action && -z $major ]]; then
            continue
        fi

        # An image no container uses, with a newer version of it already
        # here, is only left over, like from an upgrade before, so it is
        # not offered to upgrade. --unused-images offers to delete it.
        if image_in_use "${images[i]}" || ! newer_local_tag "${images[i]}" "${images[@]}" >/dev/null; then
            image_upgrades+=("${images[i]}|$action|$major")
        fi
    done

    for ref in "${pinned[@]}"; do
        printf '%-*s  %s%s%s' "$width" "${ref:0:${#ref}-52}" "$dim" "$pinned_message" "$nocolor"
        image_containers "$ref" $((message_width - ${#pinned_message}))
        messages+=("$pinned_message")
    done

    rm -rf "$results"

    show_counts "${messages[@]}"
}

# Prints the newest tag of the image's repository on this machine that is
# a newer version of the same shape, like v2.9.1 for homepage:v2.4.0 when
# both are here. Gets the image, then all the images. Fails if there is
# none.
newer_local_tag() {
    local repo=${1%:*} tag=${1##*:} shape newest="" image other

    shape=$(tag_shape "$tag") || return 1

    for image in "${@:2}"; do
        other=${image##*:}
        if [[ ${image%:*} == "$repo" && $other =~ $shape ]] && version_newer "$other" "${newest:-$tag}"; then
            newest=$other
        fi
    done

    [[ -n $newest ]] && echo "$newest"
}

# Puts the lines about GitHub tools or Docker images in the order to show
# them, by what message_rank says, and prints their numbers, from 0
newer_first() {
    local messages=("$@") i

    for i in "${!messages[@]}"; do
        echo "$(message_rank "${messages[i]}") $i"
    done | sort -n -k 1,1 -k 2,2 | cut -d ' ' -f 2
}

# Ends a list of GitHub tools or Docker images with how many there are of
# each kind, like "4 newer, 1 could not be checked, 2 up to date"
show_counts() {
    local names=("" "newer" "could not be checked" "not installed" "up to date" "pinned by digest")
    local counts=(0 0 0 0 0 0) message rank text=""

    for message in "$@"; do
        rank=$(message_rank "$message")
        counts[rank]=$((counts[rank] + 1))
    done

    for rank in 1 2 3 4 5; do
        if ((counts[rank])); then
            text+="${text:+, }$(rank_color "$rank")${counts[rank]} ${names[rank]}$nocolor"
        fi
    done
    if [[ -n $text ]]; then
        printf '\n%s\n' "$text"
    fi
}

# What a line about a GitHub tool or a Docker image says: 1 when a newer
# one is out, 2 when it could not be checked, 3 when it is not installed,
# 4 when it is up to date and 5 when it is pinned, so it was not checked
message_rank() {
    case $1 in
    "pinned by digest"*) echo 5 ;;
    "up to date"*) echo 4 ;;
    "not installed") echo 3 ;;
    "could not check"*) echo 2 ;;
    *) echo 1 ;;
    esac
}

# The color of such a line: yellow, dim or green
message_color() {
    rank_color "$(message_rank "$1")"
}

rank_color() {
    local colors=("" "$yellow" "$dim" "$dim" "$green" "$dim")

    echo "${colors[$1]}"
}

# In a line like "12.1.0 → 12.3.2 (13.0.1 also out)" or "1.2.0 → 2.0.0, a
# new major version", marks the part of the new tag that changes in bold
# green, then goes back to the given color for the rest. Other lines are
# printed as they are.
mark_tag_change() {
    local message=$1 color=$2 old new rest

    if [[ $message != *" → "* ]]; then
        printf '%s' "$message"
        return
    fi

    old=${message%% → *}
    rest=${message#* → }
    new=${rest%%[ ,]*}
    rest=${rest#"$new"}
    printf '%s → %s%s' "$old" "$(mark_change "$old" "$new")" "$color$rest"
}

# Prints the new version with the part that differs from the old one in
# bold green. If that is in the middle of a number, it goes back to the
# start of it, so 2.11 to 2.12 marks "12", not just "2". But 1.27 to
# 1.27.3 marks only ".3". The upgrade table does the same in awk.
mark_change() {
    local old=$1 new=$2 i=0

    while ((i < ${#old})) && [[ ${old:i:1} == "${new:i:1}" ]]; do
        i=$((i + 1))
    done
    if [[ ${new:i:1} == [[:alnum:]] ]]; then
        while ((i > 0)) && [[ ${new:i-1:1} == [[:alnum:]] ]]; do
            i=$((i - 1))
        done
    fi
    printf '%s%s%s%s' "${new:0:i}" "$green$bold" "${new:i}" "$nocolor"
}

# Puts the new tag on the image in the compose files. Fails if the tag is
# not written out in any of them, or set by a variable it can change. To go
# back, the same is done the other way, from the new tag to the old one.
set_image_tag() {
    local name=$1 tag=$2 env=$3 files=("${@:4}") escaped pattern i found=1

    # The image may be written with docker.io/ or docker.io/library/ in front
    escaped=${name//./\\.}
    pattern="(^|[[:space:]\"'])((docker\\.io/)?(library/)?)$escaped([[:space:]\"'#]|\$)"

    for i in "${!files[@]}"; do
        if grep -qE "$pattern" "${files[i]}"; then
            edit_file "${files[i]}" "s,$pattern,\\1\\2${name%:*}:$tag\\5,g"
            found=0
        fi
    done

    if ((found == 0)); then
        return 0
    fi
    set_tag_variable "$@"
}

# For a tag that comes from a variable, like netbox:${VERSION}, changes
# the variable: in the project's .env file if it is set there, or else its
# default in the compose file, like ${VERSION-v4.1-3.0.2}. Fails if it is
# set to another tag, or only in your shell, which we can't see.
set_tag_variable() {
    local name=$1 tag=$2 env=$3 files=("${@:4}") old escaped var i found=1

    escaped=${name%:*}
    escaped=${escaped//./\\.}
    var=$(cat "${files[@]}" |
        grep -oE "(^|[[:space:]\"'])(docker\\.io/)?(library/)?$escaped:\\\$\\{?[A-Za-z_][A-Za-z0-9_]*" | head -n 1)
    var=${var##*[\{\$]}
    if [[ -z $var ]]; then
        return 1
    fi

    old=${name##*:}
    old=${old//./\\.}

    if [[ -f $env ]] && grep -qE "^$var=" "$env"; then
        grep -qE "^$var=[\"']?$old([\"'[:space:]]|\$)" "$env" || return 1
        edit_file "$env" "s,^($var=[\"']?)$old([\"'[:space:]]|\$),\\1$tag\\2,"
        return 0
    fi

    for i in "${!files[@]}"; do
        if grep -qE "\\\$\\{$var:?-$old\\}" "${files[i]}"; then
            edit_file "${files[i]}" "s,(\\\$\\{$var:?-)$old\\},\\1$tag},g"
            found=0
        fi
    done

    return $found
}

# Runs a sed expression on a file. The file is written in place, so it
# keeps its owner and permissions. No copy of it is kept, not even for a
# moment, since a compose or .env file can hold passwords.
edit_file() {
    local file=$1 expression=$2 text

    # The x keeps the empty lines at the end, which $(...) would drop
    text=$(sed -E "$expression" "$file" && echo x) || return 1
    printf '%s' "${text%x}" >"$file"
}

# Asks which upgrade to make to the image, ending each question with
# `where`. Puts the new tag in the variable named first, or leaves it
# empty to pull the newer build of the tag we have. Returns 1 if the
# answer is no. Given what a third answer, d, does, like "delete it", that
# one can be picked too, and returns 2.
#
# When there is both an upgrade in the same major (or a rebuild) and a new
# major version, you pick one. A new major version can break things, so
# neither --yes nor a yes to all says yes to it.
# shellcheck disable=SC2034 # chosen is the caller's variable
choose_upgrade() {
    local -n chosen=$1
    local name=$2 action=$3 major=$4 where=$5 other=${6-} small=""

    # The newer tag in the same major. A rebuild keeps the tag we have.
    if [[ $action == "tag "* ]]; then
        small=${action#tag }
    fi

    if [[ -n $action && -n $major ]]; then
        pick "Upgrade $name$where to:" \
            "${small:-the newer build of ${name##*:}}" "$major, a new major version" "$other"
        case $? in
        1) chosen=$small ;;
        2) chosen=$major ;;
        3) return 2 ;;
        *) return 1 ;;
        esac
    # `|| return` passes on what ask returned: 1 for no, 2 for the third answer
    elif [[ -n $small ]]; then
        ask "Upgrade $name to $small$where?" "$other" || return
        chosen=$small
    elif [[ $action == pull ]]; then
        ask "Pull the newer $name$where?" "$other" || return
    elif ((assume_yes)); then
        question_gap
        echo "Not upgrading $name to $major$where: --yes never says yes to a new major version"
        return 1
    else
        ask_anyway "Upgrade $name to $major, a new major version$where?" "$other" || return
        chosen=$major
    fi
}

# Upgrades the services of one compose project that use the image. Compose
# labels each container with its project, files and folder, so we can run
# the same compose command you would. For a new tag, the compose files, or
# the .env file, are changed first, and changed back if the upgrade fails.
# Under the same tag, the tag is put back on the image the services ran.
#
# A file in the run's docker folder notes the new tag and the digest of the
# old image, so --revert can change the tag back and pull the exact image
# the services ran before. The files are not copied, since they can hold
# passwords. The image itself is not kept: it is removed once no container
# uses it. One built here is kept, since it couldn't be pulled again.
upgrade_project() {
    local name=$1 action=$2 major=$3 project=$4 services file_list files workdir file
    local tag="" info digest ran_id

    mapfile -t services < <(awk -F '|' -v n="$name" -v p="$project" \
        '$1 == n && $6 == p {print $7}' <<<"$docker_containers" | sort -u)
    IFS='|' read -r _ ran_id _ _ file_list _ _ workdir < <(awk -F '|' -v n="$name" -v p="$project" \
        '$1 == n && $6 == p' <<<"$docker_containers" | head -n 1)
    IFS=, read -ra files <<<"$file_list"

    for file in "${files[@]}"; do
        if [[ ! -f $file ]]; then
            echo "Skipping $project: $file is gone"
            return 0
        fi
    done

    choose_upgrade tag "$name" "$action" "$major" " for ${services[*]} in $project (${file_list//,/, })" || return 0

    if [[ -n $tag ]] && ! set_image_tag "$name" "$tag" "$workdir/.env" "${files[@]}"; then
        problem "Could not find $name in ${files[*]}, change it by hand"
        return 0
    fi

    # Of the image the services ran, not of the one the tag is on now: the
    # upgrade of another project may have moved the tag already
    digest=$(image_digest "$name" "$ran_id")

    if ! step "Pulling ${name%:*}:${tag:-${name##*:}} for $project" \
        compose_run "$project" "$workdir" "$file_list" pull "${services[@]}"; then
        # Under the same tag, nothing has changed yet
        if [[ -z $tag ]]; then
            return 0
        fi
    elif step "Recreating ${services[*]} in $project" \
        compose_run "$project" "$workdir" "$file_list" up -d "${services[@]}"; then
        upgraded_images[$name]=1
        if [[ -n $digest ]]; then
            mkdir -p "$undo_run/docker"
            info=$(mktemp "$undo_run/docker/XXXXXX")
            printf '%s|%s|%s|%s|%s|%s|%s\n' "$name" "$project" "$workdir" \
                "$file_list" "${services[*]}" "$digest" "$tag" >"$info"
            remove_replaced_image "$name" "$ran_id"
        else
            echo "$name was not pulled from a registry, so --revert can't put it back"
        fi
        return 0
    fi

    if [[ -n $tag ]]; then
        set_image_tag "${name%:*}:$tag" "${name##*:}" "$workdir/.env" "${files[@]}"
    elif ! docker tag "$ran_id" "$name"; then
        warn "Could not go back to the old $name for ${services[*]} in $project"
        return 0
    fi

    # --pull missing, since "pull_policy: always" in the compose file would
    # get the newer image again
    step "Going back to the old $name for ${services[*]} in $project" \
        compose_run "$project" "$workdir" "$file_list" up -d --pull missing "${services[@]}"
}

# Prints the name the registry knows the image by, like nginx@sha256:...,
# given its name and ID. Prints nothing for one built here, since it has no
# such name, or only one the registry doesn't know.
#
# Docker's containerd image store forgets that name once the tag moves to
# a newer image, but there the ID is the digest.
image_digest() {
    local name=$1 id=$2 digest

    if from_registry "$id"; then
        digest=$(docker image inspect --format '{{index .RepoDigests 0}}' "$id" 2>/dev/null)
        echo "${digest:-${name%:*}@$id}"
    fi
}

# Removes the image the services ran before their upgrade, or before
# --revert put them back, once no container uses it, so it is not left
# behind for the next run to find. After a change of tag it still has its
# name. After a pull under the same tag it is left with no tag, and is
# only removed if no other tag points to it either.
remove_replaced_image() {
    local name=$1 old_id=$2 docker_containers container_layers

    if [[ -z $old_id ]]; then
        return 0
    fi

    # image_in_use looks at these, so give it the containers as they are
    # now
    docker_containers=$(list_containers)
    container_layers=$(list_container_layers)
    if image_in_use "$old_id"; then
        return 0
    fi

    if [[ $(image_id "$name") == "$old_id" ]]; then
        clean "Deleting $name, no container uses it now" docker rmi "$name"
    elif [[ $(docker image inspect --format '{{len .RepoTags}}' "$old_id" 2>/dev/null) == 0 ]]; then
        clean "Deleting the old copy of $name" docker rmi "$old_id"
    fi
}

# Succeeds if a container uses the image, by its name or its ID. An image
# that a container's image is built on, with FROM, counts too: its layers
# are the first ones of that image. Deleting it would free no space, and
# one built here couldn't be pulled again to build the other.
image_in_use() {
    local id layers

    IFS='|' read -r id _ layers < <(image_facts "$1")
    used_by_container "$1" "$id" "$layers"
}

# The check of image_in_use, for an image whose ID and layers are already
# known
used_by_container() {
    local name=$1 id=$2 layers=$3

    if awk -F '|' -v n="$name" -v id="$id" '$1 == n || (id != "" && $2 == id) {found = 1}
        END {exit !found}' <<<"$docker_containers"; then
        return 0
    fi

    [[ -n $layers ]] &&
        awk -v l="$layers" 'index($0, l) == 1 {found = 1} END {exit !found}' <<<"$container_layers"
}

# One line per image a container is made from, with its layers, for
# used_by_container
list_container_layers() {
    local ids

    mapfile -t ids < <(cut -d '|' -f 2 <<<"$docker_containers" | grep . | sort -u)
    if ((${#ids[@]})); then
        image_layers "${ids[@]}"
    fi
}

# Prints the ID of the image, or nothing if it is not here
image_id() {
    docker image inspect --format '{{.Id}}' "$1" 2>/dev/null
}

# Prints the layers of each image on one line, each followed by a space
image_layers() {
    docker image inspect --format '{{range .RootFS.Layers}}{{.}} {{end}}' "$@" 2>/dev/null
}

# Prints a line for each image, like "sha256:...|1|sha256:... sha256:... ":
# its ID, how many registries it was pulled from, and its layers. It asks
# Docker about all of them at once, which is a lot faster than one by one.
#
# Docker's newer containerd image store notes in Identity where an image
# came from. It also gives every image a digest, even one built here, so
# only where there is no Identity, like on the classic image store, the
# digests from a registry are counted. Older Docker doesn't know Identity
# at all and prints nothing, so it is asked again without it.
image_facts() {
    local pulls='{{len .RepoDigests}}' layers='{{range .RootFS.Layers}}{{.}} {{end}}'

    docker image inspect --format \
        "{{.ID}}|{{if .Identity}}{{len .Identity.Pull}}{{else}}$pulls{{end}}|$layers" "$@" 2>/dev/null |
        grep . ||
        docker image inspect --format "{{.ID}}|$pulls|$layers" "$@" 2>/dev/null
}

# Runs docker compose for the project the way it was started: from its
# folder and with its compose files, given as a list split by commas, like
# Docker Compose writes them in the container's labels
compose_run() {
    local project=$1 workdir=$2 files file args=()

    IFS=, read -ra files <<<"$3"
    for file in "${files[@]}"; do
        args+=(-f "$file")
    done

    docker compose --progress plain -p "$project" --project-directory "$workdir" "${args[@]}" "${@:4}"
}

# Offers to upgrade what uses the images that have a newer version out.
# Only Docker Compose services are upgraded: a container started by hand
# can't be made again with the same options. Images no container uses are
# upgraded on their own, after the services. It asks before each one, so
# with no one to ask, like when run from cron, it does nothing unless --yes
# is given.
upgrade_images() {
    local upgrade name action major projects project skipped container unused=()
    local count answer_all no_gap=0

    if ((${#image_upgrades[@]} == 0)); then
        return 0
    fi

    can_ask_each "images" || return 0

    # Each project is asked about on its own, also when they share an image
    count=$(awk -F '|' 'NR == FNR {newer[$1]; next} $1 in newer && $6 != "" {print $1, $6}' \
        <(printf '%s\n' "${image_upgrades[@]}") <(echo "$docker_containers") | sort -u | wc -l)
    ask_all "$count" "Upgrade all services, but ask about new major versions?"

    for upgrade in "${image_upgrades[@]}"; do
        IFS='|' read -r name action major <<<"$upgrade"

        # The upgrades before this one may have changed which containers
        # use which image, so look again
        docker_containers=$(list_containers)

        mapfile -t skipped < <(awk -F '|' -v n="$name" \
            '$1 == n && $6 == "" {print $3}' <<<"$docker_containers")
        for container in "${skipped[@]}"; do
            echo "Skipping $container: it was not started by Docker Compose"
        done

        mapfile -t projects < <(awk -F '|' -v n="$name" \
            '$1 == n && $6 != "" {print $6}' <<<"$docker_containers" | sort -u)
        for project in "${projects[@]}"; do
            upgrade_project "$name" "$action" "$major" "$project"
        done

        if ((${#skipped[@]} + ${#projects[@]} == 0)); then
            unused+=("$upgrade")
        fi
    done

    upgrade_unused_images "${unused[@]}"
    note_change "${#upgraded_images[@]}" "Docker image"
}

# Offers to upgrade the images no container uses, given the way they are
# in image_upgrades
upgrade_unused_images() {
    local upgrade name action major container id left=()
    local i=0 question_number="" answer_all no_gap=1

    docker_containers=$(list_containers)
    for upgrade in "$@"; do
        # A container can use the image under another name, like when its
        # compose file pins it by digest, so check its ID too
        name=${upgrade%%|*}
        id=$(image_id "$name")
        container=$(awk -F '|' -v id="$id" '$2 == id {print $3}' <<<"$docker_containers" | head -n 1)
        if [[ -n $container ]]; then
            echo "Skipping $name: $container uses it under another name, like its digest"
        else
            left+=("$upgrade")
        fi
    done

    if ((${#left[@]} == 0)); then
        return 0
    fi

    echo
    echo "No container uses these. An upgrade deletes the old image, d only deletes it."
    ask_all "${#left[@]}" "Upgrade all, but ask about new major versions? d deletes all." "delete it"
    for upgrade in "${left[@]}"; do
        IFS='|' read -r name action major <<<"$upgrade"
        i=$((i + 1))
        question_number=$i/${#left[@]}
        upgrade_unused_image "$name" "$action" "$major"
    done
}

# Upgrades an image no container uses: pulls the newer one, then removes
# the old one, since nothing needs it anymore. After a pull under the same
# tag the old copy is left with no tag, and is removed unless another tag
# still points to it. If you don't need the image anymore, it only deletes
# it instead.
upgrade_unused_image() {
    local name=$1 action=$2 major=$3 tag="" old_id new

    choose_upgrade tag "$name" "$action" "$major" "" "delete it"
    case $? in
    1) return 0 ;;
    2)
        clean "Deleting $name" docker rmi "$name"
        return 0
        ;;
    esac

    old_id=$(image_id "$name")
    new=${name%:*}:${tag:-${name##*:}}

    step "Pulling $new" docker pull "$new" || return 0
    pulled_images+=("$new")
    upgraded_images[$name]=1

    if [[ -n $tag ]]; then
        clean "Deleting $name" docker rmi "$name"
    elif [[ $(docker image inspect --format '{{len .RepoTags}}' "$old_id" 2>/dev/null) == 0 ]]; then
        clean "Deleting the old copy of $name" docker rmi "$old_id"
    fi
}

# Lists the images no container uses, with how big and old they are, and
# notes them for remove_unused_images. With --upgrade-images, the ones it
# asked about or pulled are left out, since you were just asked about them.
find_unused_images() {
    local images image ids skip=() name id details pulls layers newer width=0 unused
    local -A facts=()

    if ((upgrade_docker_images)); then
        skip=("${image_upgrades[@]%%|*}" "${pulled_images[@]}")
    fi

    # Each image as its name, its ID, and how big and old it is. Some are
    # built with a made up date, like 1970, so that the same files always
    # give the same image. No real one is 20 years old, so the age is left
    # out then.
    mapfile -t images < <(docker images --no-trunc \
        --format '{{.Repository}}:{{.Tag}}|{{.ID}}|{{.Size}}, made {{.CreatedSince}}' |
        sed -E 's/, made (([2-9][0-9]|[0-9]{3,}) years ago|N\/A)$//' |
        grep -v '<none>' | sort -u -t '|' -k 1,1)

    mapfile -t ids < <(printf '%s\n' "${images[@]}" | cut -d '|' -f 2)
    while IFS='|' read -r id pulls layers; do
        facts[$id]="$pulls|$layers"
    done < <(image_facts "${ids[@]}")

    # The containers as they are now, after the upgrades
    docker_containers=$(list_containers)
    container_layers=$(list_container_layers)

    for image in "${images[@]}"; do
        IFS='|' read -r name id details <<<"$image"
        # No facts means the image is gone since it was listed
        if [[ -z ${facts[$id]:-} || " ${skip[*]} " == *" $name "* ]]; then
            continue
        fi

        IFS='|' read -r pulls layers <<<"${facts[$id]}"
        if used_by_container "$name" "$id" "$layers"; then
            continue
        fi

        if ((pulls == 0)); then
            details+=", built here: can't be pulled again"
        fi
        if newer=$(newer_local_tag "$name" "${images[@]%%|*}"); then
            details+=", older than $newer, which is here"
        fi
        unused_images+=("$name|$details")

        if ((${#name} > width)); then
            width=${#name}
        fi
    done

    if ((${#unused_images[@]} == 0)); then
        echo "Every image is used by a container"
    fi
    for unused in "${unused_images[@]}"; do
        printf '%-*s  %s%s%s\n' "$width" "${unused%%|*}" "$dim" "${unused#*|}" "$nocolor"
    done
}

# Succeeds if the image is here and was pulled from a registry
from_registry() {
    local pulls

    IFS='|' read -r _ pulls _ < <(image_facts "$1")
    [[ ${pulls:-0} != 0 ]]
}

# Asks before deleting each image no container uses. --yes never deletes
# one, since an image built here can't be pulled again.
remove_unused_images() {
    local unused name i=0 question_number="" answer_all no_gap=0 ask

    if ((${#unused_images[@]} == 0)); then
        return 0
    fi

    if ((assume_yes)); then
        echo
        echo "Not deleting unused images: --yes never deletes an image no container uses"
        return 0
    fi
    if [[ ! -t 0 ]]; then
        warn "Not deleting unused images: there is no terminal to ask before each one"
        return 0
    fi

    ask_all "${#unused_images[@]}" "Delete all, but ask about the ones built here?"

    for unused in "${unused_images[@]}"; do
        name=${unused%%|*}
        ask=ask
        if [[ $unused == *"built here"* ]]; then
            ask=ask_anyway
        fi
        i=$((i + 1))
        question_number=$i/${#unused_images[@]}
        if "$ask" "Delete $name (${unused#*|})?"; then
            clean "Deleting $name" docker rmi "$name"
        fi
    done
}

# Kernel modules like the NVIDIA driver are built by DKMS for each kernel.
# If one did not build for the newest kernel, booting it can leave you
# without that driver, so say so before the reboot rather than after.
check_dkms() {
    local kernels=(/lib/modules/*) kernel status module missing=()

    kernel=$(printf '%s\n' "${kernels[@]##*/}" | sort -V | tail -n 1)
    status=$(dkms status)

    # Lines look like "nvidia/580.95, 6.8.0-45-generic, x86_64: installed"
    # (older dkms: "nvidia, 580.95, ...")
    while read -r module; do
        if ! grep -q ': installed' < <(grep -F ", $kernel," <<<"$status" | grep -E "^${module}[/,]"); then
            missing+=("$module")
        fi
    done < <(awk -F'[/,]' 'NF {print $1}' <<<"$status" | sort -u)

    if ((${#missing[@]})); then
        echo "Not built for kernel $kernel: ${missing[*]}"
        echo "Do not reboot until this is fixed, see: dkms status"
        return 1
    fi

    echo "All DKMS modules are built for kernel $kernel"
}

reboot_required() {
    if [[ -f /var/run/reboot-required ]]; then
        return 0
    fi

    if have needs-restarting; then
        ! needs-restarting -r >/dev/null 2>&1
    elif have dnf5 && dnf5 needs-restarting --help >/dev/null 2>&1; then
        ! dnf5 needs-restarting -r >/dev/null 2>&1
    elif have pacman; then
        # A kernel update on Arch removes the modules of the old kernel, so
        # they are gone if that is the one running. In a container there are
        # no kernels at all, and nothing to reboot for.
        [[ ! -d /usr/lib/modules/$(uname -r)/kernel ]] &&
            compgen -G "/usr/lib/modules/*/kernel" >/dev/null
    else
        return 1
    fi
}

# Asks when to reboot: pick one of a few common times, or type one in
# words like `at` takes: now, 18:30, +30 (minutes), +2 hours or tomorrow
# 04:00. An empty answer or n means no reboot. The answer goes in
# reboot_at, in the form shutdown takes. With --reboot the answer is given
# ahead. Without it, with --yes or no terminal to ask, like when run from
# cron, there is no reboot.
ask_reboot() {
    local question="$cyan$bold$reverse ? $nocolor When to reboot?"
    local picks=(now +5 +60 03:00) answer

    echo
    if [[ -n $reboot_when ]]; then
        echo "$question $reboot_when (--reboot)"
        reboot_at=$(shutdown_time "$reboot_when") || warn "Not rebooting: $reboot_when has passed"
        return 0
    fi

    if ((assume_yes)); then
        echo "$question skipped (--yes)"
        return 0
    fi

    if [[ ! -t 0 ]]; then
        echo "$question skipped (no terminal to ask)"
        return 0
    fi

    printf '%s\n' "$question" \
        "    1) now" \
        "    2) in 5 minutes" \
        "    3) in 1 hour" \
        "    4) at 03:00 at night" \
        "    or type a time, like 18:30, +45 (minutes) or tomorrow 04:00"
    read -rp "    [1-4, a time, or Enter to skip] " answer || answer=
    while [[ -n $answer && $answer != [nN] ]]; do
        if [[ $answer == [1-4] ]]; then
            answer=${picks[answer - 1]}
        fi
        # A plain number like 5 is a wrong pick, not 05:00 as date reads it
        if [[ ! $answer =~ ^[0-9]+$ ]] && reboot_at=$(shutdown_time "$answer"); then
            return 0
        fi
        read -rp "    Not a time I can read or it has passed, try again: " answer || answer=
    done
}

# Turns a time like now, 18:30, +30 or tomorrow 04:00 into minutes from
# now, like +90, which shutdown takes for any time ahead. A time of day
# that has passed today means tomorrow, like with `at`. Fails for a time
# it can't read, or one that has passed.
shutdown_time() {
    local when=$1 now at

    # +30 means 30 minutes, like with shutdown
    if [[ $when =~ ^\+[0-9]+$ ]]; then
        when+=" minutes"
    fi

    now=$(date +%s)
    at=$(date -d "$when" +%s 2>/dev/null) || return 1
    if ((at < now)); then
        at=$(date -d "$when tomorrow" +%s 2>/dev/null) || return 1
    fi
    if ((at < now)); then
        return 1
    fi

    echo "+$(((at - now + 59) / 60))"
}

# Updates sysupdate itself from GitHub, where it is installed from. The
# files are compared, so a change is found even if VERSION was not bumped,
# and VERSION keeps an older copy from replacing a newer one. A copy in a
# git checkout is left to git, so a working copy is never overwritten.
update_self() {
    local path new remote

    path=$(readlink -f "$0")
    if [[ -e ${path%/*}/.git ]]; then
        echo
        echo "Not updating $path: it is in a git checkout, use git pull"
        return 0
    fi

    new=$(mktemp)
    if ! curl -fsSL --max-time 30 -o "$new" "$SELF_URL"; then
        problem "Could not download sysupdate from $SELF_URL"
        rm -f "$new"
        return 1
    fi
    remote=$(sed -n 's/^VERSION=//p' "$new")

    if cmp -s "$new" "$path"; then
        echo
        echo "sysupdate is up to date ($VERSION)"
    elif [[ -z $remote ]]; then
        problem "What $SELF_URL sent is not sysupdate"
    elif version_newer "$VERSION" "$remote"; then
        echo
        echo "This copy ($VERSION) is newer than the one on GitHub ($remote), so it is kept"
    elif [[ $remote == "$VERSION" ]]; then
        # One of them was changed without a new version, like a copy
        # changed by hand, and there is no telling which one is newer
        if ask "Replace sysupdate $VERSION with the one on GitHub, which is also $remote but not the same?"; then
            step "Replacing sysupdate with the one on GitHub" replace_self "$new" "$path" &&
                part_changed[sections]="replaced with the one on GitHub"
        fi
    elif ask "Upgrade sysupdate from $VERSION to $remote?"; then
        step "Upgrading sysupdate to $remote" replace_self "$new" "$path" &&
            part_changed[sections]="$VERSION → $remote"
    fi

    rm -f "$new"
}

# Puts the new copy in place of the old one, with the same owner and
# permissions, if bash finds no mistakes in it. Bash reads a script as it
# runs it, so the new copy is moved over the old file rather than written
# into it, and this run goes on with the old one.
replace_self() {
    local new=$1 path=$2

    if ! bash -n "$new"; then
        echo "The new copy has mistakes in it, so it is not put in place"
        return 1
    fi

    save_file "$path" "sysupdate $VERSION"
    cp "$new" "$path.new" &&
        chown --reference="$path" "$path.new" &&
        chmod --reference="$path" "$path.new" &&
        mv -f "$path.new" "$path" || return 1

    echo "Put the new sysupdate in $path, it is used from the next run"
}

# Puts back what the last run changed, asking before each part. What is
# put back is removed from the run's folder, and so is the folder once it
# is empty, so the next --revert goes one run further back.
revert() {
    local started run file when
    started=$(uptime_seconds)

    header

    run=$(saved_runs | tail -n 1)
    if [[ -z $run ]]; then
        echo
        echo "Nothing to revert: no run has saved anything in $UNDO_DIR"
        return 0
    fi

    section "Revert"
    echo
    # Its folder is named like 2026-09-12_04-00-13
    when=${run##*/}
    echo "Putting back what the run of ${when:0:10} ${when:11:2}:${when:14:2} changed"

    if [[ -d $run/packages ]]; then
        revert_debs "$run/packages"
    fi

    if [[ -f $run/transactions ]]; then
        revert_transactions "$run/transactions"
    fi

    if [[ -f $run/files.list ]]; then
        revert_files "$run"
    fi

    for file in "$run"/docker/*; do
        if [[ -f $file ]]; then
            revert_compose "$file"
        fi
    done

    find "$run" -depth -type d -empty -delete
    if [[ -d $run ]]; then
        echo
        echo "What was not put back is kept in $run"
    fi

    summary
    finished "$started"
    return $((failures > 0))
}

# Shows the packages the run upgraded or removed, with the version they
# have now and the one they go back to, and asks before putting them back.
# They are put back all at once, so packages that need each other's exact
# version, like nginx and nginx-common, go back together.
revert_debs() {
    local dir=$1 debs deb name version

    debs=("$dir"/*.deb)
    if [[ ! -f ${debs[0]} ]]; then
        rm -rf "$dir"
        return 0
    fi

    echo
    for deb in "${debs[@]}"; do
        dpkg-deb -f "$deb" Package Version | cut -d ' ' -f 2 | paste -sd ' '
    done | while read -r name version; do
        echo "$name|$(dpkg-query -W -f '${Version}' "$name" 2>/dev/null || echo "(removed)")|$version"
    done | show_changes "To put back" package

    if [[ -f $dir/missing ]]; then
        warn "No copy was kept of $(paste -sd ' ' "$dir/missing"), so they can't be put back"
    fi

    ask "Put back $(plural ${#debs[@]} package)?" || return 0
    if step "Putting back $(plural ${#debs[@]} package)" put_back_debs "$dir" "${debs[@]}"; then
        rm -rf "$dir"
    fi
}

# Installs the kept packages. apt marks what it is asked to install as
# installed by hand, so the ones that were only there because others need
# them are marked that way again, and autoremove can still remove them.
put_back_debs() {
    local dir=$1 auto

    apt_get install -y --allow-downgrades "${@:2}" || return 1

    mapfile -t auto < <(for deb in "${@:2}"; do dpkg-deb -f "$deb" Package; done | grep -Fx -f "$dir/auto")
    if ((${#auto[@]})); then
        apt-mark auto "${auto[@]}" >/dev/null
    fi

    echo
    echo "The next run upgrades them again. To keep one where it is: apt-mark hold NAME"
}

# Shows what each dnf or yum transaction the run made changed, and asks
# before undoing it, newest first. To undo, dnf needs the old versions
# from the package sources. RHEL and the like keep them, Fedora does not,
# so there it can fail. The ones left are written back to the list.
revert_transactions() {
    local file=$1 manager ids id left=()

    manager=$(rpm_manager)
    mapfile -t ids < <(tac "$file")
    for id in "${ids[@]}"; do
        echo
        LC_ALL=C "$manager" history info "$id" | sed -n '/^Packages Altered:/I,$p'

        if ! ask "Undo $manager transaction $id?" ||
            ! step "Undoing $manager transaction $id" "$manager" history undo -y "$id"; then
            left+=("$id")
        fi
    done

    if ((${#left[@]})); then
        printf '%s\n' "${left[@]}" | tac >"$file"
    else
        rm "$file"
    fi
}

# Asks before putting back each file the run replaced, or removing each
# one it added. The ones left are written back to the list.
revert_files() {
    local run=$1 lines line path what left=()

    mapfile -t lines <"$run/files.list"
    for line in "${lines[@]}"; do
        IFS='|' read -r path what <<<"$line"

        # A file with no copy was added by the run
        if [[ ! -e $run/files$path ]]; then
            if ask "Remove $what in $path, which the run added?" &&
                step "Removing $what" rm -fv "$path"; then
                continue
            fi
            left+=("$line")
        elif ask "Put back $what in $path?" &&
            step "Putting back $what" put_back "$run/files$path" "$path"; then
            rm "$run/files$path"
        else
            left+=("$line")
        fi
    done

    if ((${#left[@]})); then
        printf '%s\n' "${left[@]}" >"$run/files.list"
    else
        rm "$run/files.list"
    fi
}

# Moves the copy over the file, so a copy that is running right now keeps
# working, like when it was replaced
put_back() {
    cp -p "$1" "$2.new" && mv -f "$2.new" "$2" || return 1
    echo "Put back $2"
}

# Asks before putting back the image a compose project was upgraded from:
# the new tag is changed back to the old one in its compose or .env file,
# the old image is pulled by its digest and given its name again, and the
# services are recreated with it. The newer image they ran is removed once
# no container uses it.
revert_compose() {
    local info=$1 name project workdir file_list files services digest tag newer newer_id

    IFS='|' read -r name project workdir file_list services digest tag <"$info"
    IFS=, read -ra files <<<"$file_list"

    ask "Put back $name for $services in $project?" || return 0

    IFS='|' read -r newer newer_id _ < <(list_containers |
        awk -F '|' -v p="$project" -v s="${services%% *}" '$6 == p && $7 == s' | head -n 1)

    if [[ -n $tag ]] && ! set_image_tag "${name%:*}:$tag" "${name##*:}" "$workdir/.env" "${files[@]}"; then
        problem "Could not find ${name%:*}:$tag in ${files[*]}, change it back to $name by hand"
        return 0
    fi

    # --pull missing, for the same reason as in upgrade_project
    # shellcheck disable=SC2086 # services is a list of names
    if step "Putting back $name for $services in $project" \
        put_back_image "$digest" "$name" compose_run "$project" "$workdir" "$file_list" up -d --pull missing $services; then
        rm -f "$info"
        remove_replaced_image "$newer" "$newer_id"
    elif [[ -n $tag ]]; then
        # As it was, so the next --revert can try again
        set_image_tag "$name" "$tag" "$workdir/.env" "${files[@]}"
    fi
}

# Pulls the old image by its digest, which gets the exact image even when
# a newer one came under the same tag, like latest, then gives it its name
# again and runs the compose command
put_back_image() {
    local digest=$1 name=$2

    docker pull "$digest" && docker tag "$digest" "$name" && "${@:3}"
}

# Each run keeps a copy of what it changes in a folder of its own, named
# after when it started, so --revert can put it back. If a run started in
# the same second, its folder is there already, so wait for the next one.
# A run stopped with Ctrl-C can leave an empty folder, which is removed.
prepare_undo() {
    mkdir -p "$UNDO_DIR"
    chmod 700 "$UNDO_DIR"
    find "$UNDO_DIR" -mindepth 1 -maxdepth 1 -type d -empty -delete

    undo_run=$UNDO_DIR/$(date +%F_%H-%M-%S)
    until mkdir "$undo_run" 2>/dev/null; do
        sleep 1
        undo_run=$UNDO_DIR/$(date +%F_%H-%M-%S)
    done
}

# Keeps a copy of a file that is about to be replaced, in the same place
# under the run's files folder, and notes what it is, like "rg 14.1.1"
save_file() {
    local path=$1 what=$2

    mkdir -p "$undo_run/files${path%/*}"
    cp -p "$path" "$undo_run/files$path" || return 1
    printf '%s|%s\n' "$path" "$what" >>"$undo_run/files.list"
}

# Notes a file the run adds, so --revert can remove it
save_new_file() {
    printf '%s|%s\n' "$1" "$2" >>"$undo_run/files.list"
}

# Removes this run's folder if nothing was saved in it, and leaves the
# older runs alone, since this one changed nothing. A run that changed
# something and went fine removes the older runs, so only its own copies
# take space. After a run with problems, the run before it is kept too,
# but no more than that.
finish_undo() {
    local run keep=2

    if rmdir "$undo_run" 2>/dev/null; then
        return 0
    fi

    if ((failures == 0)); then
        keep=1
    fi

    saved_runs | head -n -"$keep" | while read -r run; do
        rm -rf "$run"
    done
}

# Prints the folder of each run that saved something, oldest first
saved_runs() {
    find "$UNDO_DIR" -mindepth 1 -maxdepth 1 -type d ! -empty 2>/dev/null | sort
}

# Starts the run with a box that says what machine this is, how the last
# run went and who made sysupdate, like:
# ╭────────────────────────────────────────────────────────────────────╮
# │ sysupdate 1.8.0 on myserver                       2026-09-12 04:00 │
# │ Ubuntu 24.04.3 LTS, up 12 days, kernel 6.8.0-49-generic            │
# │ last run 7 days ago, all went well                                 │
# ╰─ by Pouriya Jamshidi ─────── github.com/pouriyajamshidi/sysupdate ─╯
# prepare_log and find_last_run look for the "│ sysupdate" line to tell
# runs apart
header() {
    local os when title facts gap

    # Without what comes in brackets, like in "Debian GNU/Linux 13 (trixie)"
    os=$(sed -n 's/^PRETTY_NAME="\?\([^("]*[^( "]\).*$/\1/p' /etc/os-release 2>/dev/null)
    when=$(date '+%F %H:%M')
    title="sysupdate $VERSION on $HOSTNAME"
    facts="${os:-Linux}, up $(in_words "$(uptime_seconds)"), kernel $(uname -r)"
    gap=$((line_width - 4 - ${#title} - ${#when}))
    printf -v gap '%*s' $((gap > 1 ? gap : 1)) ""

    printf '%s╭%s╮%s\n' "$main_color" "$(line $((line_width - 2)) ─)" "$nocolor"
    box_line "$title$gap$when" \
        "$main_color${bold}sysupdate$nocolor $dim$VERSION$nocolor on $bold$HOSTNAME$nocolor$gap$dim$when$nocolor"
    box_line "$facts"
    if [[ -n $last_run ]]; then
        box_line "$last_run" "$dim$last_run$nocolor"
    fi
    signature
}

# Prints the bottom of the box, with who made sysupdate and where it lives.
# The address can be clicked in terminals that know links. On a narrow
# terminal the name is left out, and then the address too.
signature() {
    local by="─ by $AUTHOR " address="github.com/$REPO" link width

    link="$cyan$address$nocolor"
    if ((has_tab_title)); then
        link=$'\e]8;;'"https://$address"$'\a'"$link"$'\e]8;;\a'
    fi

    width=$((line_width - 6 - ${#address}))
    if ((width < 0)); then
        printf '%s╰%s╯%s\n' "$main_color" "$(line $((line_width - 2)) ─)" "$nocolor"
    elif ((width < ${#by})); then
        printf '%s╰%s %s %s─╯%s\n' "$main_color" "$(line $((width + 1)) ─)" "$link" "$main_color" "$nocolor"
    else
        printf '%s╰─ %sby %s %s%s %s %s─╯%s\n' "$main_color" "$nocolor$dim" "$nocolor$bold$AUTHOR$nocolor" \
            "$main_color" "$(line $((width + 1 - ${#by})) ─)" "$link" "$main_color" "$nocolor"
    fi
}

# Prints a line of the box, given its text, and the same text with colors
# if it has any. Text too long for the box is cut, and loses its colors.
box_line() {
    local text=$1 colored=${2:-$1} width=$((line_width - 4))

    if ((${#text} > width)); then
        text=${text:0:width}
        colored=$text
    fi
    printf '%s│%s %s%*s %s│%s\n' "$main_color" "$nocolor" "$colored" $((width - ${#text})) "" "$main_color" "$nocolor"
}

# Ends the run with a green or red FINISHED band, with how long it took,
# how many problems there were and how much space was freed
finished() {
    local rest

    rest=" in $(duration $(($(uptime_seconds) - $1)))"

    if ((failures)); then
        rest+=" with $(plural "$failures" problem)"
    fi
    if ((freed_total)); then
        rest+=", freed $(size "$freed_total")"
    fi

    echo
    if ((failures)); then
        band "$red" " ✗ FINISHED " "$rest"
    else
        band "$green" " ✓ FINISHED " "$rest"
    fi
}

run() {
    local started part
    started=$(uptime_seconds)

    header
    prepare_undo

    # Which parts there are to run is found out first, so each one can say
    # how far the run is
    ((update_sysupdate)) && parts+=(self_part)
    ((update_packages)) && parts+=(packages_part)
    ((update_snaps)) && have snap && parts+=(snaps_part)
    ((update_flatpaks)) && have flatpak && parts+=(flatpaks_part)
    ((trim_journal)) && have journalctl && parts+=(journal_part)
    if ((update_toolchains || clean_caches)) && find_user; then
        ((update_toolchains)) && parts+=(toolchains_part)
        ((clean_caches)) && parts+=(caches_part)
    fi
    ((update_github)) && parts+=(github_part)
    ((clean_docker || check_docker_images || delete_unused_images)) && have docker && parts+=(docker_part)

    for part in "${parts[@]}"; do
        "$part"
    done

    finish_undo
    summary

    if reboot_required; then
        warn "A reboot is required"
        ask_reboot
    fi

    finished "$started"

    # Done last, so a reboot now does not cut the run short
    if [[ -n $reboot_at ]]; then
        echo
        shutdown -r "$reboot_at"
    fi

    return $((failures > 0))
}

self_part() {
    section "sysupdate"
    update_self
}

packages_part() {
    section "System packages"
    count_changes package update_system
}

snaps_part() {
    section "Snaps"
    count_changes snap update_snaps
}

flatpaks_part() {
    section "Flatpaks"
    count_changes flatpak update_flatpaks
}

journal_part() {
    section "Journal"
    clean "Trimming the journal to $JOURNAL_KEEP" \
        journalctl --vacuum-time="$JOURNAL_KEEP"
}

toolchains_part() {
    section "Toolchains"
    update_user_tools
}

caches_part() {
    section "Caches"
    clean_user_caches
}

github_part() {
    section "GitHub tools"

    # Tools in the user's home are only found if we know the user
    if [[ -n $TARGET_USER && -z $user_bin ]]; then
        find_user
    fi

    if [[ -f $GITHUB_LIST ]]; then
        step "Looking for newer GitHub releases" check_github_tools
        upgrade_github_tools
    else
        echo
        echo "No list of tools at $GITHUB_LIST, see --help"
    fi
}

docker_part() {
    section "Docker"
    docker_running || return

    if ((clean_docker)); then
        prune_docker
    fi

    if ((check_docker_images)); then
        step "Looking for newer Docker images" check_images
    fi

    if ((upgrade_docker_images)); then
        upgrade_images
    fi

    if ((delete_unused_images)); then
        step "Looking for images no container uses" find_unused_images
        remove_unused_images
    fi

    # Upgrades that pull a newer image under the same tag leave the
    # old one behind with no tag. The prune above ran too early to
    # catch it, so if it was allowed, do it again.
    if ((prune_images)) && [[ -n $(docker images -qf dangling=true) ]]; then
        clean "Deleting images the upgrades left behind" docker image prune -f
    fi
}

# For --list: shows what has a newer version out, like apt list
# --upgradable, for everything sysupdate can update, and changes nothing
list_updates() {
    local started part
    started=$(uptime_seconds)

    header

    parts=(list_packages_part)
    have snap && parts+=(list_snaps_part)
    have flatpak && parts+=(list_flatpaks_part)
    [[ -f $GITHUB_LIST ]] && parts+=(list_github_part)
    have docker && parts+=(list_docker_part)

    for part in "${parts[@]}"; do
        "$part"
    done

    finished "$started"
    return $((failures > 0))
}

list_packages_part() {
    section "System packages"
    echo
    list_packages || problem "Could not check the system packages"
}

list_snaps_part() {
    section "Snaps"
    echo
    list_snaps || problem "Could not check the snaps"
}

list_flatpaks_part() {
    section "Flatpaks"
    echo
    list_flatpaks || problem "Could not check the flatpaks"
}

list_github_part() {
    section "GitHub tools"
    # Tools in the user's home are only found if we know the user
    if [[ -n $TARGET_USER ]]; then
        find_user
    fi
    echo
    check_github_tools
}

list_docker_part() {
    section "Docker images"
    if docker_running; then
        echo
        check_images
    fi
}

# Makes sure only root can write to the log, and keeps it from growing
# forever by keeping only the last 100 runs.
prepare_log() {
    local keep=100 start run_start='^(sysupdate - |│ sysupdate )'

    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"

    # Each run starts with the top of a box, then "│ sysupdate". Older runs
    # start with a line of ━, then "sysupdate - <date>".
    start=$(grep -naE "$run_start" "$LOG_FILE" | tail -n "$keep" | head -n 1 | cut -d: -f1)

    if ((${start:-0} > 2)); then
        tail -n +"$((start - 1))" "$LOG_FILE" >"$LOG_FILE.tmp"
        mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi

    chmod 644 "$LOG_FILE"
}

# Prints when the last run in the log was and how it went, like "last run 4
# days ago, all went well", or nothing if there is none. A run with no
# summary did nothing, like one with --list, so it does not count. One that
# never got to its end was stopped, or is one the machine went down in.
find_last_run() {
    local date result

    read -r date result < <(awk '
        /^(sysupdate - |│ sysupdate )/ {
            if (run) last = run
            match($0, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]/)
            date = substr($0, RSTART, 10) "T" substr($0, RSTART + 11, 5)
            run = date " did not finish"
            summary = 0
        }
        /^ SUMMARY / {summary = 1}
        /^Nothing to revert/ {run = ""}
        /^ [✓✗]+ FINISHED / {run = summary ? date (/✓/ ? " all went well" : " had problems") : ""}
        END {print run ? run : last}' "$LOG_FILE")

    date=$(date -d "$date" +%s 2>/dev/null) || return 0
    if [[ -n $result ]]; then
        echo "last run $(in_words $(($(date +%s) - date))) ago, $result"
    fi
}

# Makes what is printed fit for the log: no colors or other codes for the
# terminal, and only the last drawing of a progress bar. A bar goes back to
# the start of its line with \r, or with \e[1G like choosenim's. dpkg ends
# its lines with \r\n, so that \r is taken off first. More can be given
# for sed to do.
log_text() {
    sed -u -e 's/\r$//; s/.*\(\r\|\x1b\[1G\)//; s/\x1b\[[0-9;?]*[a-zA-Z]//g' \
        -e 's/\x1b\][^\x07]*\x07//g; s/\x1b(B//g' "$@"
}

main() {
    local picked

    while (($#)); do
        case $1 in
        -a | --all)
            update_sysupdate=1
            update_packages=1
            update_snaps=1
            update_flatpaks=1
            trim_journal=1
            update_toolchains=1
            clean_caches=1
            update_github=1
            clean_docker=1
            clean_docker_volumes=1
            check_docker_images=1
            upgrade_docker_images=1
            delete_unused_images=1
            shift
            ;;
        -s | --system)
            update_packages=1
            shift
            ;;
        --self)
            update_sysupdate=1
            shift
            ;;
        --revert)
            revert_last=1
            shift
            ;;
        -l | --list)
            list_only=1
            shift
            ;;
        --snaps)
            update_snaps=1
            shift
            ;;
        --flatpaks)
            update_flatpaks=1
            shift
            ;;
        --journal)
            trim_journal=1
            shift
            ;;
        -t | --toolchains)
            update_toolchains=1
            shift
            ;;
        -c | --caches)
            clean_caches=1
            shift
            ;;
        -g | --github)
            update_github=1
            shift
            ;;
        -u | --user)
            if [[ -z ${2:-} ]]; then
                echo "$1 needs a user name" >&2
                exit 1
            fi
            TARGET_USER=$2
            shift 2
            ;;
        -d | --docker)
            clean_docker=1
            shift
            ;;
        --docker-volumes)
            clean_docker=1
            clean_docker_volumes=1
            shift
            ;;
        -i | --images)
            check_docker_images=1
            shift
            ;;
        --upgrade-images)
            check_docker_images=1
            upgrade_docker_images=1
            shift
            ;;
        --unused-images)
            delete_unused_images=1
            shift
            ;;
        -y | --yes)
            assume_yes=1
            shift
            ;;
        --reboot)
            if [[ -z ${2:-} ]] || ! shutdown_time "$2" >/dev/null; then
                echo "$1 needs a time, like now, 04:00, +30 or tomorrow 04:00" >&2
                exit 1
            fi
            reboot_when=$2
            shift 2
            ;;
        -v | --version)
            echo "sysupdate $VERSION"
            exit 0
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        esac
    done

    picked=$((update_sysupdate + update_packages + update_snaps + update_flatpaks + trim_journal + update_toolchains + clean_caches + update_github + clean_docker + check_docker_images + delete_unused_images))

    if ((revert_last + list_only + (picked > 0) > 1)); then
        echo "--revert and --list run on their own, with no other things to run" >&2
        exit 1
    fi

    if ((!revert_last && !list_only && !picked)); then
        echo "Nothing to do, pick what to run" >&2
        usage >&2
        exit 1
    fi

    if ((EUID != 0)); then
        echo "sysupdate must be run as root" >&2
        exit 1
    fi

    # Only one run at a time, so a cron run and one by hand don't clash
    exec 9>/run/sysupdate.lock
    if ! flock -n 9; then
        echo "sysupdate is already running, follow it with: tail -f $LOG_FILE" >&2
        exit 1
    fi

    prepare_log
    last_run=$(find_last_run)

    # If the terminal goes away, like when an SSH connection drops, keep
    # going instead of stopping halfway through an upgrade, which can
    # leave packages half installed. tee keeps writing the log even when
    # it can't write to the screen anymore. With no terminal, questions
    # are answered as if run from cron.
    trap '' HUP

    # The title the terminal's tab had is saved, and put back at the end,
    # also after Ctrl-C
    if ((has_tab_title)); then
        printf '\e[22;0t'
        trap 'printf "\e[23;0t" 2>/dev/null' EXIT
    fi

    # The Enter typed after an answer is not part of the output, so the log
    # needs a line break before a question that follows another one.
    {
        if ((revert_last)); then
            revert
        elif ((list_only)); then
            list_updates
        else
            run
        fi
    } 2>&1 | tee --output-error=warn >(log_text -e 's/\([]:]\) \( ?  \)/\1\n\2/g' >>"$LOG_FILE")
    exit "${PIPESTATUS[0]}"
}

main "$@"
