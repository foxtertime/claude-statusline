#!/usr/bin/env bash
# claude-statusline — status line for Claude Code.
#
# Reads the session JSON from stdin and prints:
#   1. directory │ git branch, working tree state, worktree, pull request
#      │ last commit
#   2. model (context size) (effort) fast @agent │ context usage bar
#      │ session cost, duration, lines │ prompt cache │ vim mode │ session name
#   3+ one row per usage limit reported by Claude Code: 5-hour, 7-day,
#      gateway spend limit
# Everything but the directory and the model appears only when Claude Code
# sends the data. Lines 1 and 2 shrink to fit COLUMNS.
#
# Input schema: https://code.claude.com/docs/en/statusline#available-data
# Requires: bash 3.2+, jq. Optional: git.
#
# Configuration (environment variables, see README):
#   STATUSLINE_LANG       ru | en, default from the locale
#   STATUSLINE_BAR_WIDTH  5..60, default 20
#   STATUSLINE_WARN       percent where bars turn yellow, default 50
#   STATUSLINE_CRIT       percent where bars turn red, default 80
#   STATUSLINE_HIDE       comma-separated segments to hide
#   STATUSLINE_RESET      absolute | relative — how reset times are shown
#   STATUSLINE_GIT_CACHE  seconds to reuse git state for, default 0 (off)
#   STATUSLINE_THEME      dark | light, default dark
#   STATUSLINE_COLOR_<ROLE>  SGR code overriding one role, e.g. "1;34"
#   STATUSLINE_ASCII      1 to draw with ASCII characters only
#   STATUSLINE_PADDING    the statusLine.padding value from settings.json
#   STATUSLINE_LAYOUT     order of line-2 segments, "/" starts a new line;
#                         or "compact" for a single line

set -u

VERSION="1.5.0"

SUBJECT_MAX=40
SESSION_MAX=30
BRANCH_MIN=8 # never truncate a branch name below this many characters
DIR_MIN=8    # columns a cut directory name keeps, "…/" and "…" included
# Claude Code shows COLUMNS - 4 - 2 * padding columns of a status line and
# cuts longer lines with an ellipsis (measured on Claude Code 2.1.327 at
# widths 80, 100 and 130 with padding 0-3).
WIDTH_MARGIN=4
MONTHS_RU=("" "янв" "фев" "мар" "апр" "май" "июн" "июл" "авг" "сен" "окт" "ноя" "дек")
MONTHS_EN=("" "Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec")

# --- configuration ----------------------------------------------------------
# A bad value must never break the line: anything invalid keeps the default.

# is_int <value> — non-negative integer of at most four digits
is_int() {
    case $1 in
        '' | *[!0-9]* | ?????*) return 1 ;;
    esac
}

# Language: explicit setting first, then the locale that governs dates, with
# the usual precedence LC_ALL > LC_TIME > LANG. Russian for ru*, else English.
LANG_CODE=en
case ${STATUSLINE_LANG:-} in
    ru | en) LANG_CODE=$STATUSLINE_LANG ;;
    *)
        case ${LC_ALL:-${LC_TIME:-${LANG:-}}} in
            ru | ru[_.@]*) LANG_CODE=ru ;;
        esac
        ;;
esac

BAR_WIDTH=20
if is_int "${STATUSLINE_BAR_WIDTH:-}" &&
    [ "$STATUSLINE_BAR_WIDTH" -ge 5 ] && [ "$STATUSLINE_BAR_WIDTH" -le 60 ]; then
    BAR_WIDTH=$STATUSLINE_BAR_WIDTH
fi

WARN_AT=50
CRIT_AT=80
is_int "${STATUSLINE_WARN:-}" && WARN_AT=$STATUSLINE_WARN
is_int "${STATUSLINE_CRIT:-}" && CRIT_AT=$STATUSLINE_CRIT
if [ "$WARN_AT" -gt "$CRIT_AT" ]; then
    WARN_AT=50
    CRIT_AT=80
fi

RESET_MODE=absolute
case ${STATUSLINE_RESET:-} in
    absolute | relative) RESET_MODE=$STATUSLINE_RESET ;;
esac

# Reusing git state only pays off in very large repositories, so it is opt-in.
GIT_CACHE_TTL=0
is_int "${STATUSLINE_GIT_CACHE:-}" && GIT_CACHE_TTL=$STATUSLINE_GIT_CACHE
GIT_CACHE_DIR="${XDG_CACHE_HOME:-${HOME:-/tmp}/.cache}/claude-statusline"

# statusLine.padding is not part of the input, so it is passed as an option.
PADDING=0
if is_int "${STATUSLINE_PADDING:-}" && [ "$STATUSLINE_PADDING" -le 40 ]; then
    PADDING=$STATUSLINE_PADDING
fi

# Claude Code exports the terminal size; 0 means "unknown, do not fit".
MAX_WIDTH=0
if is_int "${COLUMNS:-}" && [ "$COLUMNS" -ge 20 ]; then
    MAX_WIDTH=$((COLUMNS - WIDTH_MARGIN - 2 * PADDING))
    [ "$MAX_WIDTH" -lt 10 ] && MAX_WIDTH=10
fi

# Layout. Line-2 segments in the order given; "/" moves the following ones to
# a line of their own; segments not named follow in default order on the last
# line; unknown names are ignored. "compact" prints a single line.
LINE2_SEGMENTS="context cost cache vim session"
COMPACT=0
LAYOUT_GROUPS=("$LINE2_SEGMENTS")
parse_layout() {
    local spec=${STATUSLINE_LAYOUT:-} group name seen=" " groups=() list rest
    [ -n "$spec" ] || return 0
    if [ "$spec" = compact ]; then
        COMPACT=1
        return 0
    fi
    spec=${spec// /,}
    while :; do
        group=${spec%%/*}
        list=""
        # Word splitting only: a name like "*" must not match files.
        set -f
        for name in ${group//,/ }; do
            case " $LINE2_SEGMENTS " in *" $name "*) ;; *) continue ;; esac
            case $seen in *" $name "*) continue ;; esac
            seen="${seen}${name} "
            list="${list:+$list }$name"
        done
        set +f
        [ -n "$list" ] && groups+=("$list")
        [ "$group" = "$spec" ] && break
        spec=${spec#*/}
    done
    rest=""
    for name in $LINE2_SEGMENTS; do
        case $seen in *" $name "*) ;; *) rest="${rest:+$rest }$name" ;; esac
    done
    if [ "${#groups[@]}" -eq 0 ]; then
        groups=("$rest")
    elif [ -n "$rest" ]; then
        groups[${#groups[@]} - 1]="${groups[${#groups[@]} - 1]} $rest"
    fi
    LAYOUT_GROUPS=("${groups[@]}")
}
parse_layout

# Segments: git commit pr links worktree effort fast agent context tokens cost
#           cache vim session
#           limits current weekly spend
HIDE=",${STATUSLINE_HIDE:-},"
HIDE=${HIDE// /,}

# shown <segment>
shown() {
    case $HIDE in
        *",$1,"*) return 1 ;;
    esac
}

# --- labels -----------------------------------------------------------------

if [ "$LANG_CODE" = ru ]; then
    L_CTX="Контекст" L_CACHE="Кэш" L_COLD="остыл" L_WARM="тёплый"
    L_FAST="быстро" L_CLEAN="[чисто]" L_NO_GIT="[нет git]"
    L_CURRENT="Сейчас" L_WEEKLY="Неделя" L_SPEND="Расход"
    L_APPROVED="одобрен" L_CHANGES="правки" L_PENDING="ждёт" L_DRAFT="черновик"
    L_5H="5ч" L_7D="7д"
    L_WORKTREE="wt:" L_IN="через"
    # Units of time: "2 ч 10 мин"
    L_DAYS="д" L_HOURS="ч" L_MINUTES="мин" L_SECONDS="с" L_UNIT_SEP=" "
else
    L_CTX="Ctx" L_CACHE="Cache" L_COLD="cold" L_WARM="warm"
    L_FAST="fast" L_CLEAN="[clean]" L_NO_GIT="[no git]"
    L_CURRENT="Current" L_WEEKLY="Weekly" L_SPEND="Spend"
    L_APPROVED="approved" L_CHANGES="changes" L_PENDING="pending" L_DRAFT="draft"
    L_5H="5h" L_7D="7d"
    L_WORKTREE="wt:" L_IN="in"
    # Units of time: "2h 10m"
    L_DAYS="d" L_HOURS="h" L_MINUTES="m" L_SECONDS="s" L_UNIT_SEP=""
fi

# Limit labels are padded to the longest one plus a space.
LIMIT_LABEL_WIDTH=${#L_CURRENT}
[ "${#L_WEEKLY}" -gt "$LIMIT_LABEL_WIDTH" ] && LIMIT_LABEL_WIDTH=${#L_WEEKLY}
[ "${#L_SPEND}" -gt "$LIMIT_LABEL_WIDTH" ] && LIMIT_LABEL_WIDTH=${#L_SPEND}
LIMIT_LABEL_WIDTH=$((LIMIT_LABEL_WIDTH + 1))

# --- glyphs -----------------------------------------------------------------

if [ -n "${STATUSLINE_ASCII:-}" ] && [ "$STATUSLINE_ASCII" != 0 ]; then
    G_FULL="#" G_EMPTY="-" G_SEP="|" G_AHEAD="^" G_BEHIND="v" G_STASH="="
    G_ELLIPSIS="..." G_DOT="-" G_MINUS="-"
else
    G_FULL="━" G_EMPTY="─" G_SEP="│" G_AHEAD="↑" G_BEHIND="↓" G_STASH="≡"
    G_ELLIPSIS="…" G_DOT="·" G_MINUS="−"
fi

# --- colors -----------------------------------------------------------------
# Each role is an SGR code. OK, WARN and CRIT also have a bold variant, used
# for the branch name and mode markers.

ESC=$'\033'
R_DIR="1;36" R_MUTED="2;37" R_MODEL="1;35" R_TEXT="37"
R_OK="32" R_WARN="33" R_CRIT="31" R_ACCENT="1;36"

# Dim white is unreadable on a light background.
if [ "${STATUSLINE_THEME:-}" = light ]; then
    R_MUTED="90" R_TEXT="30"
fi

# STATUSLINE_COLOR_<ROLE> overrides one role; only digits and ";" are accepted.
for role in DIR MUTED MODEL TEXT OK WARN CRIT ACCENT; do
    var="STATUSLINE_COLOR_$role"
    value=${!var:-}
    case $value in
        '' | *[!0-9\;]* | ????????????????*) ;;
        *) printf -v "R_$role" '%s' "$value" ;;
    esac
done
unset role var value

C_RESET="${ESC}[0m"
C_DIR="${ESC}[${R_DIR}m"
C_DIM="${ESC}[${R_MUTED}m"
C_MODEL="${ESC}[${R_MODEL}m"
C_TEXT="${ESC}[${R_TEXT}m"
C_GREEN="${ESC}[${R_OK}m"
C_YELLOW="${ESC}[${R_WARN}m"
C_RED="${ESC}[${R_CRIT}m"
C_GREEN_B="${ESC}[1;${R_OK}m"
C_YELLOW_B="${ESC}[1;${R_WARN}m"
C_RED_B="${ESC}[1;${R_CRIT}m"
C_CYAN_B="${ESC}[${R_ACCENT}m"

# https://no-color.org
if [ -n "${NO_COLOR:-}" ]; then
    C_RESET="" C_DIR="" C_DIM="" C_MODEL="" C_TEXT=""
    C_GREEN="" C_YELLOW="" C_RED=""
    C_GREEN_B="" C_YELLOW_B="" C_RED_B="" C_CYAN_B=""
fi

SEP="${C_DIM} ${G_SEP} ${C_RESET}"

# OSC 8 hyperlinks follow the colors: off under NO_COLOR, or hidden as "links".
BEL=$'\a'
LINKS=1
if [ -n "${NO_COLOR:-}" ] || ! shown links; then
    LINKS=0
fi

# --- helpers ----------------------------------------------------------------
# Helpers return their result in REPLY to avoid a subshell per call: the
# script runs after every assistant message, so forks are the main cost.

# repeat <char> <count>
repeat() {
    local pad
    printf -v pad '%*s' "$2" ''
    REPLY=${pad// /$1}
}

# visible_len <string> — terminal columns, without colors and link targets.
# East Asian wide characters and emoji take two columns.
visible_len() {
    strip_escapes "$1"
    local plain=$REPLY
    local width=${#plain}
    wide_count "$plain"
    REPLY=$((width + REPLY))
}

# strip_escapes <string> — the text without color codes and link targets.
# Every color code in a line is one of ours, so they are removed as literal
# strings: an extglob pattern such as $ESC\[*([0-9;])m backtracks and cost
# about 25 ms per call on a full line 2.
strip_escapes() {
    local s=$1 c pre
    case $s in
        *"$ESC"*) ;;
        *)
            REPLY=$s
            return 0
            ;;
    esac
    for c in "$C_RESET" "$C_DIR" "$C_DIM" "$C_MODEL" "$C_TEXT" "$C_GREEN" \
        "$C_YELLOW" "$C_RED" "$C_GREEN_B" "$C_YELLOW_B" "$C_RED_B" "$C_CYAN_B"; do
        [ -n "$c" ] && s=${s//"$c"/}
    done
    # OSC 8 links: ESC ] 8 ; ; URL BEL text ESC ] 8 ; ; BEL
    while :; do
        case $s in
            *"$ESC]8;;"*) ;;
            *) break ;;
        esac
        pre=${s%%"$ESC]8;;"*}
        s=${s#*"$ESC]8;;"}
        s="${pre}${s#*"$BEL"}"
    done
    REPLY=$s
}

# wide_count <string> — how many wide characters it contains.
# Works on UTF-8 bytes in the C locale, because bash 3.2 cannot be trusted
# with characters here: its printf "'c" returns the first byte, and its
# bracket ranges compare by collation, so [ -~] can match non-ASCII.
# `local LC_ALL=C` is undone on return in every bash version we support.
wide_count() {
    local LC_ALL=C
    local s=$1 g
    s=${s//[$'\001'-$'\177']/}
    REPLY=0
    [ -z "$s" ] && return 0
    # Our own glyphs and two-byte sequences (Latin, Cyrillic...) are narrow.
    for g in ━ ─ │ … ↑ ↓ ≡ −; do
        s=${s//$g/}
    done
    s=${s//[$'\302'-$'\337'][$'\200'-$'\277']/}
    # Whole wide blocks are counted by deleting them, which is much faster
    # than the byte loop below: U+3000-9FFF (lead bytes E3-E9) except the
    # narrow U+303F, U+B000-CFFF Hangul (EB-EC), U+20000-3FFFF (F0 A0-BF).
    local before count=0
    s=${s//$'\343\200\277'/}
    before=${#s}
    s=${s//[$'\343'-$'\351'$'\353'$'\354'][$'\200'-$'\277'][$'\200'-$'\277']/}
    count=$(((before - ${#s}) / 3))
    before=${#s}
    s=${s//$'\360'[$'\240'-$'\277'][$'\200'-$'\277'][$'\200'-$'\277']/}
    count=$((count + (before - ${#s}) / 4))
    local i=0 j len=${#s} b cp n
    while [ "$i" -lt "$len" ]; do
        byte_at "$s" "$i"
        b=$REPLY
        if [ "$b" -ge 240 ]; then
            n=4 cp=$((b & 7))
        elif [ "$b" -ge 224 ]; then
            n=3 cp=$((b & 15))
        else
            i=$((i + 1))
            continue
        fi
        for ((j = 1; j < n; j++)); do
            byte_at "$s" $((i + j))
            cp=$(((cp << 6) | (REPLY & 63)))
        done
        [ "$cp" -ge 4352 ] && is_wide "$cp" && count=$((count + 1))
        i=$((i + n))
    done
    REPLY=$count
}

# byte_at <string> <index> — unsigned value of one byte (C locale only)
byte_at() {
    printf -v REPLY '%d' "'${1:$2:1}"
    # bash 3.2 returns a signed char.
    [ "$REPLY" -lt 0 ] && REPLY=$((REPLY + 256))
    return 0
}

# Wide code points scattered among narrow symbols (East_Asian_Width=W,
# mostly emoji presentation: ⌚ ⚡ ✅ ⭐ 🀄 🈁): decimal "first-last" pairs.
WIDE_SYMBOLS="8986-8987 9001-9002 9193-9196 9200-9200 9203-9203 9725-9726
    9748-9749 9800-9811 9855-9855 9875-9875 9889-9889 9898-9899 9917-9918
    9924-9925 9934-9934 9940-9940 9962-9962 9970-9971 9973-9973 9978-9978
    9981-9981 9989-9989 9994-9995 10024-10024 10060-10060 10062-10062
    10067-10069 10071-10071 10133-10135 10160-10160 10175-10175
    11035-11036 11088-11088 11093-11093"
WIDE_SYMBOLS_SMP="126980-126980 127183-127183 127374-127374 127377-127386
    127488-127490 127504-127547 127552-127560 127568-127569 127584-127589"

# in_ranges <code point> <"first-last" pairs>
in_ranges() {
    local pair
    for pair in $2; do
        [ "$1" -ge "${pair%-*}" ] && [ "$1" -le "${pair#*-}" ] && return 0
    done
    return 1
}

# is_wide <code point> — East Asian Wide/Fullwidth blocks and emoji
is_wide() {
    local c=$1
    [ "$c" -le 4447 ] && return 0 # 1100-115F Hangul Jamo
    if [ "$c" -ge 8986 ] && [ "$c" -le 11093 ]; then
        in_ranges "$c" "$WIDE_SYMBOLS" # 231A-2B55 symbols
        return
    fi
    if [ "$c" -ge 126980 ] && [ "$c" -le 127589 ]; then
        in_ranges "$c" "$WIDE_SYMBOLS_SMP" # 1F004-1F265 tiles, enclosed
        return
    fi
    [ "$c" -ge 11904 ] && [ "$c" -le 42191 ] &&
        [ "$c" -ne 12351 ] && return 0                     # 2E80-A4CF CJK, kana
    [ "$c" -ge 44032 ] && [ "$c" -le 55203 ] && return 0   # AC00-D7A3 Hangul
    [ "$c" -ge 63744 ] && [ "$c" -le 64255 ] && return 0   # F900-FAFF CJK compat
    [ "$c" -ge 65072 ] && [ "$c" -le 65103 ] && return 0   # FE30-FE4F
    [ "$c" -ge 65280 ] && [ "$c" -le 65376 ] && return 0   # FF00-FF60 fullwidth
    [ "$c" -ge 65504 ] && [ "$c" -le 65510 ] && return 0   # FFE0-FFE6
    [ "$c" -ge 127744 ] && [ "$c" -le 129791 ] && return 0 # 1F300-1FAFF emoji
    [ "$c" -ge 131072 ] && [ "$c" -le 262141 ] && return 0 # 20000-3FFFD CJK ext
    return 1
}

# link <url> <text> — text as an OSC 8 hyperlink; plain text if links are off
# or the URL is not http(s). Control characters are stripped from the URL so
# it cannot terminate the escape sequence early.
link() {
    local url=${1//[[:cntrl:]]/}
    REPLY=$2
    [ "$LINKS" -eq 1 ] || return 0
    case $url in
        https://* | http://*) REPLY="${ESC}]8;;${url}${BEL}${2}${ESC}]8;;${BEL}" ;;
    esac
}

# dir_url — file:// URL of the working directory for the line 1 link, in
# DIR_URL; empty when links are off or the path is not absolute. Computed once:
# render_location runs for every fitting level. Bytes outside the unreserved
# set are percent-encoded, so control characters cannot end the escape early.
DIR_URL=""
DIR_URL_DONE=0
dir_url() {
    [ "$DIR_URL_DONE" -eq 1 ] && return 0
    DIR_URL_DONE=1
    [ "$LINKS" -eq 1 ] || return 0
    local path=$cwd host=${HOSTNAME:-}
    case $path in /*) ;; *) return 0 ;; esac
    # The host lets a terminal tell a remote (SSH) path from a local one.
    case $host in *[!A-Za-z0-9.-]*) host="" ;; esac
    case $path in
        *[!A-Za-z0-9._~/-]*)
            local LC_ALL=C
            local i c out=""
            for ((i = 0; i < ${#path}; i++)); do
                c=${path:i:1}
                case $c in
                    [A-Za-z0-9._~/-]) out="${out}${c}" ;;
                    *)
                        byte_at "$path" "$i"
                        printf -v c '%%%02X' "$REPLY"
                        out="${out}${c}"
                        ;;
                esac
            done
            path=$out
            ;;
    esac
    DIR_URL="file://${host}${path}"
}

# short_path <path> <keep> — "…/proj/app": the last <keep> components
short_path() {
    local head=$1 tail="" i
    for ((i = 0; i < $2; i++)); do
        [ "${head%/*}" != "$head" ] || break
        tail="/${head##*/}${tail}"
        head=${head%/*}
    done
    if [ -z "$tail" ] || [ -z "$head" ] || [ "$head" = "~" ]; then
        REPLY=$1
    else
        REPLY="${G_ELLIPSIS}${tail}"
    fi
}

# level_color <percent> — green below WARN_AT, yellow below CRIT_AT, then red
level_color() {
    if [ "$1" -ge "$CRIT_AT" ]; then
        REPLY=$C_RED
    elif [ "$1" -ge "$WARN_AT" ]; then
        REPLY=$C_YELLOW
    else
        REPLY=$C_GREEN
    fi
}

# bar <percent> — colored bar of BAR_WIDTH cells
bar() {
    local pct=$1 width=${2:-$BAR_WIDTH} filled color
    filled=$(((pct * width + 50) / 100))
    [ "$filled" -gt "$width" ] && filled=$width
    [ "$filled" -lt 0 ] && filled=0
    level_color "$pct"
    color=$REPLY
    repeat "$G_FULL" "$filled"
    local full=$REPLY
    repeat "$G_EMPTY" "$((width - filled))"
    REPLY="${color}${full}${C_DIM}${REPLY}${C_RESET}"
}

# fmt_tokens <count> — 950, 125K, 1M, 1.5M
fmt_tokens() {
    local n=$1
    if [ "$n" -ge 1000000 ]; then
        local frac=$(((n % 1000000) / 100000))
        REPLY="$((n / 1000000))"
        [ "$frac" -gt 0 ] && REPLY="${REPLY}.${frac}"
        REPLY="${REPLY}M"
    elif [ "$n" -ge 1000 ]; then
        REPLY="$((n / 1000))K"
    else
        REPLY="$n"
    fi
}

# fmt_duration <seconds> — "45s", "38m", "1h 5m", "3d 4h" (ru: "38 мин", "1 ч 5 мин")
fmt_duration() {
    local s=$1 d h m u=$L_UNIT_SEP
    d=$((s / 86400)) h=$((s % 86400 / 3600)) m=$((s % 3600 / 60))
    if [ "$d" -gt 0 ]; then
        REPLY="${d}${u}${L_DAYS}"
        [ "$h" -gt 0 ] && REPLY="$REPLY ${h}${u}${L_HOURS}"
    elif [ "$h" -gt 0 ]; then
        REPLY="${h}${u}${L_HOURS}"
        [ "$m" -gt 0 ] && REPLY="$REPLY ${m}${u}${L_MINUTES}"
    elif [ "$m" -gt 0 ]; then
        REPLY="${m}${u}${L_MINUTES}"
    else
        REPLY="${s}${u}${L_SECONDS}"
    fi
}

# fmt_remaining <epoch> — "через 2 ч 10 мин" / "in 2h 10m"
fmt_remaining() {
    set_now
    local left=$(($1 - NOW))
    if [ "$left" -lt 60 ]; then
        REPLY="<1${L_UNIT_SEP}${L_MINUTES}"
    else
        fmt_duration "$left"
    fi
    REPLY="$L_IN $REPLY"
}

# fmt_reset <epoch> — when a window resets. Absolute: "19:30" if today,
# otherwise "10 мар, 19:30" / "Mar 10, 19:30". Relative: see fmt_remaining.
fmt_reset() {
    if [ "$RESET_MODE" = relative ]; then
        fmt_remaining "$1"
        return
    fi
    local ymd day mon hhmm
    REPLY=""
    format_time "$1" '%Y%m%d %d %m %H:%M' || return 0
    read -r ymd day mon hhmm <<<"$REPLY"
    if [ -z "$TODAY" ]; then
        set_now
        format_time "$NOW" '%Y%m%d' || return 0
        TODAY=$REPLY
    fi
    if [ "$ymd" = "$TODAY" ]; then
        REPLY=$hhmm
    elif [ "$LANG_CODE" = ru ]; then
        REPLY="$((10#$day)) ${MONTHS_RU[$((10#$mon))]}, $hhmm"
    else
        REPLY="${MONTHS_EN[$((10#$mon))]} $((10#$day)), $hhmm"
    fi
}

# bash 4.2+ formats times itself with printf '%(...)T'; bash 3.2 (macOS) has
# to run date. The underscore variable forces the fallback, for the tests.
BUILTIN_TIME=0
if [ "${BASH_VERSINFO[0]}" -gt 4 ] ||
    { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -ge 2 ]; }; then
    BUILTIN_TIME=1
fi
[ -n "${_STATUSLINE_FORCE_DATE:-}" ] && BUILTIN_TIME=0

# format_time <epoch> <strftime format> — local time, result in REPLY
format_time() {
    if [ "$BUILTIN_TIME" -eq 1 ]; then
        printf -v REPLY "%($2)T" "$1"
        return 0
    fi
    # GNU date takes -d @epoch, BSD/macOS date takes -r epoch.
    REPLY=$(date -d "@$1" "+$2" 2>/dev/null || date -r "$1" "+$2" 2>/dev/null)
}

# set_now — fill NOW with the current epoch, once per run, without a fork
# except on bash 3.2.
NOW="" TODAY=""
set_now() {
    [ -n "$NOW" ] && return 0
    if [ "$BUILTIN_TIME" -eq 1 ]; then
        NOW=${EPOCHSECONDS:-}
        [ -n "$NOW" ] || printf -v NOW '%(%s)T' -1
    else
        NOW=$(date +%s)
    fi
}

# --- demo -------------------------------------------------------------------

# demo_json — sample input that exercises every segment, for --demo.
# Timestamps are relative to now so the reset times stay meaningful.
demo_json() {
    set_now
    # HOME goes into a JSON string: escape what would end or break it.
    local home=${HOME:-/home/user}
    home=${home//\\/\\\\}
    home=${home//\"/\\\"}
    home=${home//$'\n'/\\n}
    home=${home//$'\t'/\\t}
    printf '%s' "{
        \"session_id\": \"demo\",
        \"session_name\": \"refactor auth middleware\",
        \"model\": {\"id\": \"claude-opus-5-5\", \"display_name\": \"Opus 5.5\"},
        \"workspace\": {
            \"current_dir\": \"${home}/projects/app\",
            \"git_worktree\": \"auth\",
            \"repo\": {\"host\": \"github.com\", \"owner\": \"example\", \"name\": \"app\"}
        },
        \"effort\": {\"level\": \"high\"},
        \"fast_mode\": true,
        \"agent\": {\"name\": \"reviewer\"},
        \"vim\": {\"mode\": \"NORMAL\"},
        \"context_window\": {
            \"used_percentage\": 62,
            \"total_input_tokens\": 620000,
            \"context_window_size\": 1000000
        },
        \"cost\": {
            \"total_cost_usd\": 3.42,
            \"total_duration_ms\": 2580000,
            \"total_lines_added\": 156,
            \"total_lines_removed\": 23
        },
        \"prompt_cache\": {
            \"caching_observed\": true, \"warm\": true,
            \"hit_ratio\": 0.91, \"expires_at\": $((NOW + 2400))
        },
        \"pr\": {
            \"number\": 42, \"review_state\": \"approved\",
            \"url\": \"https://github.com/example/app/pull/42\"
        },
        \"rate_limits\": {
            \"five_hour\": {\"used_percentage\": 34, \"resets_at\": $((NOW + 7800))},
            \"seven_day\": {\"used_percentage\": 71, \"resets_at\": $((NOW + 4 * 86400))},
            \"spend_limit\": {
                \"used_percentage\": 86, \"resets_at\": $((NOW + 12 * 86400)),
                \"used_usd\": 430, \"limit_usd\": 500
            }
        }
    }"
}

# demo_git — sample git state, so --demo never touches a real repository
demo_git() {
    git_branch="feature/auth"
    git_staged=2 git_modified=1 git_untracked=3 git_conflicted=0
    git_ahead=1 git_behind=0 git_stash=1
    shown commit || return 0
    git_subject="fix(auth): refresh expired tokens"
    if [ "$LANG_CODE" = ru ]; then git_age="2 часа назад"; else git_age="2 hours ago"; fi
}

# --- input ------------------------------------------------------------------

# Every field is optional: Claude Code omits or nulls most of them before the
# first API response. jq rounds the numbers so the rest is integer-only bash.
# read_input [json] — parse the given JSON, or stdin when none is given
read_input() {
    cwd="" model="" effort=""
    ctx_pct="" ctx_used="" ctx_size="" ctx_window=""
    five_pct="" five_reset="" week_pct="" week_reset=""
    spend_pct="" spend_reset="" spend_usd=""
    pr_number="" pr_url="" pr_state="" pr_kind=""
    cost_usd="" cost_secs="" lines_added="" lines_removed=""
    cache_state="" cache_hit="" cache_expires=""
    fast="" vim_mode="" agent="" session="" worktree=""
    session_id=""
    repo_host="" repo_owner="" repo_name=""

    local assignments program
    # shellcheck disable=SC2016  # $ctx, $rl, $spend are jq variables
    program='
        # Bash arithmetic is 64-bit, and jq prints large numbers in exponent
        # form (1e+30) that bash cannot parse: such values are dropped.
        def safe: type == "number" and . > -1e15 and . < 1e15;
        def int: if safe then round else "" end;
        def str: if type == "string" then . else "" end;
        # Free text shown as is: control characters would break the layout.
        def text: str | gsub("\\p{Cc}"; " ");
        def money:
            if type == "number" and . > 0 and . < 1e12
            then (. * 100 | round) as $cents
                | "\($cents / 100 | floor).\($cents % 100 + 100 | tostring | .[1:])"
            else "" end;
        # Whole dollars without cents ($500), the rest rounded to cents.
        def usd:
            if type == "number" and . >= 0 and . < 1e12
            then (. * 100 | round) as $cents
                | if $cents % 100 == 0 then "\($cents / 100 | floor)"
                  else "\($cents / 100 | floor).\($cents % 100 + 100 | tostring | .[1:])" end
            else "" end;
        # The window used_percentage is measured against: the auto-compact
        # window, or context_window_size when auto-compact is off. Claude
        # Code does not send it, so it is worked out from the tokens. An
        # integer percentage only puts it in an interval: take
        # context_window_size if it is in there, otherwise the roundest value.
        def window:
            .total_input_tokens? as $t | .used_percentage? as $p
            | (.context_window_size? | if safe and . > 0 then . else 1e15 end) as $cap
            | if ($t | safe) and ($p | safe) and $t > 0 and $p > 0 then
                ($t * 100 / $p) as $est
                | if $p != ($p | floor) then [$est, $cap] | min | round
                  else
                    ($t * 100 / ($p + 0.5)) as $lo
                    | ([$t * 100 / ($p - 0.5), $cap] | min) as $hi
                    | first(($cap, (100000, 50000, 10000, 1000 | ($est / . | round) * .))
                        | select(. > $lo and . <= $hi))
                      // ([$est, $cap] | min | round)
                  end
                | int
              else "" end;
        (.context_window? // {}) as $ctx
        | (.rate_limits? // {}) as $rl
        | ($rl.spend_limit? // {}) as $spend
        | @sh "cwd=\(.workspace?.current_dir? // .cwd? | str)",
          @sh "model=\(.model?.display_name? | text)",
          @sh "effort=\(.effort?.level? | text)",
          @sh "fast=\(if .fast_mode? == true then "1" else "" end)",
          @sh "vim_mode=\(.vim?.mode? | text)",
          @sh "agent=\(.agent?.name? | text)",
          @sh "session=\(.session_name? | text)",
          @sh "session_id=\(.session_id? | str)",
          @sh "repo_host=\(.workspace?.repo?.host? | str)",
          @sh "repo_owner=\(.workspace?.repo?.owner? | str)",
          @sh "repo_name=\(.workspace?.repo?.name? | str)",
          @sh "worktree=\(.workspace?.git_worktree? // .worktree?.name? | text)",
          @sh "ctx_pct=\($ctx.used_percentage? | int)",
          @sh "ctx_used=\($ctx.total_input_tokens? | int)",
          @sh "ctx_size=\($ctx.context_window_size? | int)",
          @sh "ctx_window=\($ctx | window)",
          @sh "five_pct=\($rl.five_hour?.used_percentage? | int)",
          @sh "five_reset=\($rl.five_hour?.resets_at? | int)",
          @sh "week_pct=\($rl.seven_day?.used_percentage? | int)",
          @sh "week_reset=\($rl.seven_day?.resets_at? | int)",
          @sh "spend_pct=\($spend.used_percentage? | int)",
          @sh "spend_reset=\($spend.resets_at? | int)",
          @sh "spend_usd=\(
              ($spend.used_usd? | usd) as $used | ($spend.limit_usd? | usd) as $limit
              | if $used != "" and $limit != "" then "$\($used) / $\($limit)" else "" end)",
          @sh "pr_number=\(.pr?.number? | int)",
          @sh "pr_url=\(.pr?.url? | str)",
          @sh "pr_state=\(.pr?.review_state? | str)",
          @sh "pr_kind=\(.pr?.kind? | str)",
          @sh "cost_usd=\(.cost?.total_cost_usd? | money)",
          @sh "cost_secs=\(.cost?.total_duration_ms? | if safe then . / 1000 | floor else "" end)",
          @sh "lines_added=\(.cost?.total_lines_added? | int)",
          @sh "lines_removed=\(.cost?.total_lines_removed? | int)",
          @sh "cache_state=\(
              if .prompt_cache?.caching_observed? != true then ""
              elif .prompt_cache?.warm? == true then "warm"
              else "cold" end)",
          @sh "cache_hit=\(.prompt_cache?.hit_ratio? | if safe then . * 100 | int else "" end)",
          @sh "cache_expires=\(.prompt_cache?.expires_at? | int)"
    '
    if [ $# -gt 0 ]; then
        assignments=$(printf '%s' "$1" | jq -r "$program" 2>/dev/null) || return 0
    else
        assignments=$(jq -r "$program" 2>/dev/null) || return 0
    fi
    # Safe: every value is quoted by jq's @sh.
    eval "$assignments"
}

# --- git --------------------------------------------------------------------

reset_git() {
    git_branch="" git_subject="" git_age=""
    git_staged=0 git_modified=0 git_untracked=0 git_conflicted=0
    git_ahead=0 git_behind=0 git_stash=0
}

# read_git — git state for cwd, from the cache when it is enabled and fresh
read_git() {
    reset_git
    shown git || return 0

    local cache=""
    if [ "$GIT_CACHE_TTL" -gt 0 ]; then
        # session_id becomes part of a file name: accept only a safe one.
        case $session_id in
            '' | *[!A-Za-z0-9_-]*) ;;
            *) cache="$GIT_CACHE_DIR/git-$session_id" ;;
        esac
    fi
    if [ -n "$cache" ]; then
        set_now
        load_git_cache "$cache" && return 0
        reset_git
    fi

    query_git
    [ -n "$cache" ] && save_git_cache "$cache"
    return 0
}

# The cache is one value per line: timestamp, directory, then the git state.
# It is read with `read`, never evaluated, and anything unexpected in it is
# treated as a miss.

# load_git_cache <file> — succeeds only on a fresh entry for the same cwd
load_git_cache() {
    local stamp dir n
    [ -r "$1" ] || return 1
    {
        IFS= read -r stamp && IFS= read -r dir &&
            IFS= read -r git_branch &&
            IFS= read -r git_staged && IFS= read -r git_modified &&
            IFS= read -r git_untracked && IFS= read -r git_conflicted &&
            IFS= read -r git_ahead && IFS= read -r git_behind &&
            IFS= read -r git_stash &&
            IFS= read -r git_age && IFS= read -r git_subject
    } <"$1" || return 1
    for n in "$stamp" "$git_staged" "$git_modified" "$git_untracked" \
        "$git_conflicted" "$git_ahead" "$git_behind" "$git_stash"; do
        case $n in
            '' | *[!0-9]*) return 1 ;;
        esac
    done
    [ "$dir" = "$cwd" ] && [ "$stamp" -le "$NOW" ] && [ $((NOW - stamp)) -lt "$GIT_CACHE_TTL" ]
}

# save_git_cache <file>
save_git_cache() {
    if [ ! -d "$GIT_CACHE_DIR" ]; then
        (umask 077 && mkdir -p "$GIT_CACHE_DIR") 2>/dev/null || return 0
    fi
    # First write of a session: sweep entries left by sessions long gone.
    [ -e "$1" ] || find "$GIT_CACHE_DIR" -name 'git-*' -mtime +7 -exec rm -f {} + 2>/dev/null
    printf '%s\n' "$NOW" "$cwd" "$git_branch" \
        "$git_staged" "$git_modified" "$git_untracked" "$git_conflicted" \
        "$git_ahead" "$git_behind" "$git_stash" \
        "$git_age" "$git_subject" 2>/dev/null >"$1"
}

# query_git — ask git: one status call, one log call
query_git() {
    [ -d "$cwd" ] || return 0

    # --no-optional-locks: never contend for index.lock with Claude's own git
    # commands running in the same repository.
    local status
    status=$(git --no-optional-locks -C "$cwd" status --porcelain=v2 --branch --show-stash 2>/dev/null) || return 0

    local line oid="" xy
    while IFS= read -r line; do
        case $line in
            "# branch.oid "*) oid=${line#\# branch.oid } ;;
            "# branch.head "*) git_branch=${line#\# branch.head } ;;
            "# branch.ab "*)
                line=${line#\# branch.ab +}
                git_ahead=${line%% *}
                git_behind=${line##*-}
                ;;
            "# stash "*) git_stash=${line#\# stash } ;;
            "u "*) git_conflicted=$((git_conflicted + 1)) ;;
            "? "*) git_untracked=$((git_untracked + 1)) ;;
            "1 "* | "2 "*)
                xy=${line:2:2}
                [ "${xy:0:1}" != "." ] && git_staged=$((git_staged + 1))
                [ "${xy:1:1}" != "." ] && git_modified=$((git_modified + 1))
                ;;
        esac
    done <<<"$status"

    [ "$git_branch" = "(detached)" ] && git_branch=${oid:0:7}

    shown commit || return 0
    local log
    log=$(git --no-optional-locks -C "$cwd" log -1 --format='%cr%x09%s' 2>/dev/null) || return 0
    git_age=${log%%$'\t'*}
    git_subject=${log#*$'\t'}
    # Anyone who can commit can put escape sequences in a subject.
    git_subject=${git_subject//[[:cntrl:]]/ }
    if [ "${#git_subject}" -gt "$SUBJECT_MAX" ]; then
        git_subject="${git_subject:0:$SUBJECT_MAX}${G_ELLIPSIS}"
    fi
}

# --- rendering --------------------------------------------------------------

# render_location <level> [overflow] [directory overflow]
# Level 0 is the full line; each next level gives up something to save width:
#   1  drop the last commit
#   2  shorten the path to its last two components
#   3  shorten the path to its last component
#   4  truncate the branch name by <overflow> columns
#   5  also drop the worktree name and the pull request
#   6  also drop ahead/behind and stash
# A directory overflow cuts the shortened path by that many columns, down to
# DIR_MIN; fit_location uses it after level 6.
render_location() {
    local level=$1 overflow=${2:-0} dir_overflow=${3:-0}
    local dir=${cwd:-?} branch=$git_branch
    dir=${dir//[[:cntrl:]]/ }
    if [ -n "${HOME:-}" ]; then
        case $dir in
            "$HOME") dir="~" ;;
            "$HOME"/*) dir="~${dir#"$HOME"}" ;;
        esac
    fi
    if [ "$level" -ge 2 ]; then
        short_path "$dir" $((level >= 3 ? 1 : 2))
        dir=$REPLY
    fi
    # The last component alone is too wide: cut it, keeping its start.
    visible_len "$dir"
    if [ "$dir_overflow" -gt 0 ] && [ "$REPLY" -gt "$DIR_MIN" ]; then
        local dir_width target keep
        visible_len "$dir"
        dir_width=$REPLY
        target=$((dir_width - dir_overflow))
        [ "$target" -lt "$DIR_MIN" ] && target=$DIR_MIN
        # Start from the share of characters that should fit, then step: a
        # mix of narrow and wide characters makes the first guess inexact.
        keep=$((${#dir} * target / dir_width))
        [ "$keep" -lt 1 ] && keep=1
        while [ "$keep" -gt 1 ]; do
            visible_len "${dir:0:keep}${G_ELLIPSIS}"
            [ "$REPLY" -le "$target" ] && break
            keep=$((keep - 1))
        done
        while :; do
            visible_len "${dir:0:keep+1}${G_ELLIPSIS}"
            [ "$REPLY" -le "$target" ] || break
            keep=$((keep + 1))
        done
        dir="${dir:0:keep}${G_ELLIPSIS}"
    fi
    if [ "$level" -ge 4 ] && [ "$overflow" -gt 0 ]; then
        local keep=$((${#branch} - overflow - 1))
        [ "$keep" -lt "$BRANCH_MIN" ] && keep=$BRANCH_MIN
        [ "$keep" -lt "${#branch}" ] && branch="${branch:0:keep}${G_ELLIPSIS}"
    fi
    dir_url
    [ -n "$DIR_URL" ] && dir="${ESC}]8;;${DIR_URL}${BEL}${dir}${ESC}]8;;${BEL}"
    local out="${C_DIR}${dir}${C_RESET}"
    if ! shown git; then
        REPLY=$out
        return
    fi
    out="${out}${SEP}"

    if [ -z "$git_branch" ]; then
        REPLY="${out}${C_DIM}${L_NO_GIT}${C_RESET}"
        return
    fi

    local color=$C_GREEN_B
    [ $((git_staged + git_modified)) -gt 0 ] && color=$C_YELLOW_B
    [ "$git_conflicted" -gt 0 ] && color=$C_RED_B
    branch_url
    link "$REPLY" "$branch"
    out="${out}${color}${REPLY}${C_RESET}"

    local tree=""
    [ "$git_conflicted" -gt 0 ] && tree="${tree} ${C_RED_B}!${git_conflicted}${C_RESET}"
    [ "$git_staged" -gt 0 ] && tree="${tree} ${C_GREEN}+${git_staged}${C_RESET}"
    [ "$git_modified" -gt 0 ] && tree="${tree} ${C_YELLOW}~${git_modified}${C_RESET}"
    [ "$git_untracked" -gt 0 ] && tree="${tree} ${C_DIM}?${git_untracked}${C_RESET}"
    out="${out}${tree:- ${C_DIM}${L_CLEAN}${C_RESET}}"

    if [ "$level" -lt 6 ]; then
        [ "$git_ahead" -gt 0 ] && out="${out} ${C_CYAN_B}${G_AHEAD}${git_ahead}${C_RESET}"
        [ "$git_behind" -gt 0 ] && out="${out} ${C_RED_B}${G_BEHIND}${git_behind}${C_RESET}"
        [ "$git_stash" -gt 0 ] && out="${out} ${C_DIM}${G_STASH}${git_stash}${C_RESET}"
    fi
    [ -n "$worktree" ] && shown worktree && [ "$level" -lt 5 ] &&
        out="${out} ${C_DIM}${L_WORKTREE}${worktree}${C_RESET}"
    if [ -n "$pr_number" ] && shown pr && [ "$level" -lt 5 ]; then
        render_pr
        out="${out} ${REPLY}"
    fi
    [ -n "$git_subject" ] && [ "$level" -lt 1 ] &&
        out="${out}${SEP}${C_DIM}${git_subject} ${G_DOT} ${git_age}${C_RESET}"
    REPLY=$out
}

# branch_url — where the branch name links to: the branch on GitHub, the
# repository root on other hosts (their branch URLs differ), nothing when
# Claude Code reports no origin remote. Anything that would need URL-encoding
# is left out rather than encoded.
branch_url() {
    REPLY=""
    case "${repo_host}/${repo_owner}/${repo_name}" in
        /* | */ | *//* | *[!A-Za-z0-9._/-]*) return 0 ;;
    esac
    REPLY="https://${repo_host}/${repo_owner}/${repo_name}"
    [ "$repo_host" = github.com ] || return 0
    case $git_branch in
        *[!A-Za-z0-9._/-]*) ;;
        *) REPLY="${REPLY}/tree/${git_branch}" ;;
    esac
}

# render_pr — "#123 approved", colored by review state and linked to the PR.
# GitLab merge requests are written "!123".
render_pr() {
    local color=$C_CYAN_B label="#${pr_number}"
    [ "$pr_kind" = mr ] && label="!${pr_number}"
    case $pr_state in
        approved) color=$C_GREEN && label="${label} ${L_APPROVED}" ;;
        changes_requested) color=$C_RED && label="${label} ${L_CHANGES}" ;;
        pending) color=$C_YELLOW && label="${label} ${L_PENDING}" ;;
        draft) color=$C_DIM && label="${label} ${L_DRAFT}" ;;
    esac
    link "$pr_url" "$label"
    REPLY="${color}${REPLY}${C_RESET}"
}

# fit_location — the fullest line 1 that fits MAX_WIDTH
fit_location() {
    local level line overflow branch_overflow=0
    for level in 0 1 2 3 4 5 6; do
        render_location "$level"
        [ "$MAX_WIDTH" -eq 0 ] && return
        line=$REPLY
        visible_len "$line"
        overflow=$((REPLY - MAX_WIDTH))
        # The branch is cut by this level's own overflow, measured with the
        # full branch: an overflow left over from the level before would cut
        # it by too little once the worktree and the PR are gone.
        if [ "$overflow" -gt 0 ] && [ "$level" -ge 4 ]; then
            branch_overflow=$overflow
            render_location "$level" "$branch_overflow"
            line=$REPLY
            visible_len "$line"
            overflow=$((REPLY - MAX_WIDTH))
        fi
        [ "$overflow" -le 0 ] && break
    done
    if [ "$overflow" -gt 0 ]; then
        render_location 6 "$branch_overflow" "$overflow"
        line=$REPLY
    fi
    REPLY=$line
}

# join_line <count> — the first <count> SEGMENTS joined with the separator
join_line() {
    local line=${SEGMENTS[0]} i
    for ((i = 1; i < $1; i++)); do
        line="${line}${SEP}${SEGMENTS[i]}"
    done
    REPLY=$line
}

# fits <line> — the line is no wider than MAX_WIDTH; the line stays in REPLY
fits() {
    visible_len "$1"
    local width=$REPLY
    REPLY=$1
    [ "$width" -le "$MAX_WIDTH" ]
}

# shrink_context <count> <use head forms> — before the context segment (the
# last of <count>) is dropped: without the token count, then (on line 2)
# with the model segment shedding agent, fast mode and effort, then with a
# shorter bar, down to 5 cells. Succeeds with the line in REPLY.
shrink_context() {
    local count=$1 head=${SEGMENTS[0]} form width
    context_form 0 "$BAR_WIDTH"
    SEGMENTS[CTX_INDEX]=$REPLY
    join_line "$count"
    fits "$REPLY" && return 0
    if [ "$2" -eq 1 ]; then
        for form in "${HEAD_FORMS[@]:1}"; do
            SEGMENTS[0]=$form
            join_line "$count"
            fits "$REPLY" && return 0
        done
    fi
    visible_len "$REPLY"
    width=$((BAR_WIDTH - (REPLY - MAX_WIDTH)))
    if [ "$width" -ge 5 ]; then
        context_form 0 "$width"
        SEGMENTS[CTX_INDEX]=$REPLY
        join_line "$count"
        fits "$REPLY" && return 0
    fi
    SEGMENTS[0]=$head
    return 1
}

# join_fit [use head forms] — join SEGMENTS with the separator, dropping
# segments from the end until the line fits MAX_WIDTH. The context segment
# (CTX_INDEX) shrinks before it is dropped. The first segment always stays;
# on line 2 it may still shrink through HEAD_FORMS.
join_fit() {
    local count=${#SEGMENTS[@]} line
    while :; do
        join_line "$count"
        line=$REPLY
        if [ "$MAX_WIDTH" -eq 0 ] || [ "$count" -le 1 ]; then
            break
        fi
        fits "$line" && break
        if [ "$((count - 1))" -eq "$CTX_INDEX" ] && shrink_context "$count" "${1:-0}"; then
            return 0
        fi
        count=$((count - 1))
    done
    # Down to the first segment and still too wide: try its shorter forms.
    if [ "$MAX_WIDTH" -gt 0 ] && [ "$count" -le 1 ] && ! fits "$line"; then
        if [ "${1:-0}" -eq 1 ]; then
            for line in "${HEAD_FORMS[@]}"; do
                visible_len "$line"
                [ "$REPLY" -le "$MAX_WIDTH" ] && break
            done
        elif [ "$CTX_INDEX" -eq 0 ]; then
            # The 5-cell bar is the shortest form, even if it does not fit.
            shrink_context 1 0 || context_form 0 5
            line=$REPLY
        elif [ "$FIRST_NAME" = session ]; then
            shrink_session
            line=$REPLY
        fi
    fi
    REPLY=$line
}

# shrink_session — the session segment cut with an ellipsis to MAX_WIDTH
shrink_session() {
    local name=$session keep
    keep=$((MAX_WIDTH - 1))
    while [ "$keep" -gt 0 ]; do
        name="${session:0:keep}${G_ELLIPSIS}"
        visible_len "$name"
        [ "$REPLY" -le "$MAX_WIDTH" ] && break
        keep=$((keep - 1))
    done
    REPLY="${C_DIM}${name}${C_RESET}"
}

# head_form <with effort> <with fast> <with agent> — the model segment
head_form() {
    local out="${C_MODEL}${model:-?}"
    if [ -n "$ctx_size" ]; then
        fmt_tokens "$ctx_size"
        out="${out} (${REPLY})"
    fi
    [ "$1" -eq 1 ] && [ -n "$effort" ] && shown effort && out="${out} (${effort})"
    out="${out}${C_RESET}"
    [ "$2" -eq 1 ] && [ -n "$fast" ] && shown fast && out="${out} ${C_YELLOW_B}${L_FAST}${C_RESET}"
    [ "$3" -eq 1 ] && [ -n "$agent" ] && shown agent && out="${out} ${C_CYAN_B}@${agent}${C_RESET}"
    REPLY=$out
}

# render_heads — HEAD_FORMS: the model segment, then shorter forms of it. It
# always stays; on a very narrow terminal it sheds the agent, then fast mode,
# then effort.
render_heads() {
    HEAD_FORMS=()
    head_form 1 1 1 && HEAD_FORMS+=("$REPLY")
    head_form 1 1 0 && HEAD_FORMS+=("$REPLY")
    head_form 1 0 0 && HEAD_FORMS+=("$REPLY")
    head_form 0 0 0 && HEAD_FORMS+=("$REPLY")
}

# context_form <with tokens> <bar width> — the context segment
context_form() {
    local out
    bar "$ctx_pct" "$2"
    out="${C_DIM}${L_CTX}${C_RESET} ${REPLY} ${C_TEXT}${ctx_pct}%"
    local window=${ctx_window:-$ctx_size}
    if [ "$1" -eq 1 ] && [ -n "$ctx_used" ] && [ -n "$window" ] && shown tokens; then
        fmt_tokens "$ctx_used"
        out="${out} (${REPLY} / "
        fmt_tokens "$window"
        out="${out}${REPLY})"
    fi
    REPLY="${out}${C_RESET}"
}

# render_segment <name> — one line-2 segment in REPLY, empty when it has no
# data or is hidden
render_segment() {
    local out
    REPLY=""
    case $1 in
        context)
            [ -n "$ctx_pct" ] && shown context || return 0
            context_form 1 "$BAR_WIDTH"
            ;;
        cost)
            shown cost && render_cost
            ;;
        cache)
            [ -n "$cache_state" ] && shown cache && render_cache
            ;;
        vim)
            [ -n "$vim_mode" ] && shown vim || return 0
            local color=$C_GREEN_B
            [ "$vim_mode" = NORMAL ] && color=$C_YELLOW_B
            REPLY="${color}${vim_mode}${C_RESET}"
            ;;
        session)
            [ -n "$session" ] && shown session || return 0
            local name=$session
            [ "${#name}" -gt "$SESSION_MAX" ] && name="${name:0:SESSION_MAX}${G_ELLIPSIS}"
            REPLY="${C_DIM}${name}${C_RESET}"
            ;;
    esac
    return 0
}

# render_lines — print line 2 and any extra layout lines
render_lines() {
    local g name
    render_heads
    for ((g = 0; g < ${#LAYOUT_GROUPS[@]}; g++)); do
        if [ "$g" -eq 0 ]; then
            SEGMENTS=("${HEAD_FORMS[0]}")
        else
            SEGMENTS=()
        fi
        CTX_INDEX=-1 FIRST_NAME=""
        for name in ${LAYOUT_GROUPS[g]}; do
            render_segment "$name"
            [ -n "$REPLY" ] || continue
            [ "$name" = context ] && CTX_INDEX=${#SEGMENTS[@]}
            [ "${#SEGMENTS[@]}" -eq 0 ] && FIRST_NAME=$name
            SEGMENTS+=("$REPLY")
        done
        [ "${#SEGMENTS[@]}" -gt 0 ] || continue
        join_fit $((g == 0 ? 1 : 0))
        printf '%s\n' "$REPLY"
    done
}

# compact_limit <label> <percent> — append "5h 34%" to SEGMENTS
compact_limit() {
    [ -n "$2" ] || return 0
    level_color "$2"
    SEGMENTS+=("${C_DIM}$1${C_RESET} ${REPLY}$2%${C_RESET}")
}

# render_compact — everything essential on one line: the shortest form of
# the location (last path component, branch and working tree state) │ model
# and effort │ context % │ limit percentages. Segments drop from the end.
render_compact() {
    CTX_INDEX=-1 FIRST_NAME=location
    render_location 6
    SEGMENTS=("$REPLY")
    head_form 1 0 0
    SEGMENTS+=("$REPLY")
    if [ -n "$ctx_pct" ] && shown context; then
        level_color "$ctx_pct"
        SEGMENTS+=("${C_DIM}${L_CTX}${C_RESET} ${REPLY}${ctx_pct}%${C_RESET}")
    fi
    if shown limits; then
        if shown current; then compact_limit "$L_5H" "$five_pct"; fi
        if shown weekly; then compact_limit "$L_7D" "$week_pct"; fi
        if shown spend; then compact_limit "$L_SPEND" "$spend_pct"; fi
    fi
    join_fit 0
    # Only the location is left and it is still too wide: cut the branch, as
    # line 1 does.
    if [ "$MAX_WIDTH" -gt 0 ] && ! fits "$REPLY"; then
        visible_len "$REPLY"
        local branch_overflow=$((REPLY - MAX_WIDTH))
        render_location 6 "$branch_overflow"
        if ! fits "$REPLY"; then
            visible_len "$REPLY"
            render_location 6 "$branch_overflow" $((REPLY - MAX_WIDTH))
        fi
    fi
    return 0
}

# render_cache — "Cache 91% · 19:30" while the prompt cache is warm (hit ratio
# and when it goes cold), "Cache cold" once it has expired
render_cache() {
    if [ "$cache_state" = cold ]; then
        REPLY="${C_DIM}${L_CACHE}${C_RESET} ${C_YELLOW}${L_COLD}${C_RESET}"
        return
    fi
    local out="${C_DIM}${L_CACHE}${C_RESET}"
    [ -n "$cache_hit" ] && out="${out} ${C_GREEN}${cache_hit}%${C_RESET}"
    if [ -n "$cache_expires" ]; then
        fmt_reset "$cache_expires"
        if [ -n "$REPLY" ]; then
            [ -n "$cache_hit" ] && out="${out}${C_DIM} ${G_DOT}${C_RESET}"
            out="${out} ${C_DIM}${REPLY}${C_RESET}"
        fi
    fi
    [ -z "${cache_hit}${cache_expires}" ] && out="${out} ${C_GREEN}${L_WARM}${C_RESET}"
    REPLY=$out
}

# render_cost — "$1.24 · 38m · +156 −23"; empty when there is nothing to show
render_cost() {
    local out="" dot="${C_DIM} ${G_DOT} ${C_RESET}"
    # The dollar figure is a list-price estimate; it means nothing on a
    # subscription, which is recognised by its rate-limit windows.
    if [ -n "$cost_usd" ] && [ -z "${five_pct}${week_pct}" ]; then
        out="${C_TEXT}\$${cost_usd}${C_RESET}"
    fi
    if [ "${cost_secs:-0}" -gt 0 ]; then
        fmt_duration "$cost_secs"
        out="${out:+${out}${dot}}${C_DIM}${REPLY}${C_RESET}"
    fi
    if [ $((${lines_added:-0} + ${lines_removed:-0})) -gt 0 ]; then
        out="${out:+${out}${dot}}${C_GREEN}+${lines_added:-0}${C_RESET} ${C_RED}${G_MINUS}${lines_removed:-0}${C_RESET}"
    fi
    REPLY=$out
}

# render_limit <level> <label> <percent> <reset text> [note] [bar width]
render_limit() {
    local level=$1 label=$2 pct=$3 reset=$4 note=${5:-} width=${6:-$BAR_WIDTH} out pad
    # Padded by hand: printf counts bytes, and the labels can be Cyrillic.
    printf -v pad '%*s' $((LIMIT_LABEL_WIDTH - ${#label})) ''
    bar "$pct" "$width"
    out="${C_DIM}${label}${pad}${C_RESET}${REPLY} ${C_DIM}${pct}%${C_RESET}"
    [ -n "$reset" ] && [ "$level" -lt 2 ] && out="${out}  ${C_DIM}${reset}${C_RESET}"
    [ -n "$note" ] && [ "$level" -lt 1 ] && out="${out}  ${C_DIM}${note}${C_RESET}"
    REPLY=$out
}

# fit_limit <label> <percent> <reset epoch> [note] — the fullest limit row
# that fits MAX_WIDTH: drop the note, then the reset time, then shorten the
# bar down to 5 cells. The reset time is formatted once: on bash 3.2 that
# costs a date process.
fit_limit() {
    local level line width reset=""
    if [ -n "$3" ]; then
        fmt_reset "$3"
        reset=$REPLY
    fi
    for level in 0 1 2; do
        render_limit "$level" "$1" "$2" "$reset" "${4:-}"
        [ "$MAX_WIDTH" -eq 0 ] && return
        line=$REPLY
        visible_len "$line"
        if [ "$REPLY" -le "$MAX_WIDTH" ]; then
            REPLY=$line
            return
        fi
    done
    width=$((BAR_WIDTH - (REPLY - MAX_WIDTH)))
    [ "$width" -lt 5 ] && width=5
    render_limit 2 "$1" "$2" "$reset" "${4:-}" "$width"
}

# --- main -------------------------------------------------------------------

main() {
    local demo=0
    case ${1:-} in
        -v | --version)
            echo "claude-statusline $VERSION"
            return 0
            ;;
        --demo) demo=1 ;;
    esac

    if ! command -v jq >/dev/null 2>&1; then
        if [ "$LANG_CODE" = ru ]; then
            echo "claude-statusline: jq не найден"
        else
            echo "claude-statusline: jq not found"
        fi
        return 0
    fi

    if [ "$demo" -eq 1 ]; then
        # demo_json runs in a subshell: without this its NOW would be lost and
        # read again later, a second off when the clock ticks in between.
        set_now
        read_input "$(demo_json)"
        reset_git
        shown git && demo_git
    else
        read_input
        read_git
    fi

    if [ "$COMPACT" -eq 1 ]; then
        render_compact
        printf '%s\n' "$REPLY"
        return 0
    fi

    fit_location
    printf '%s\n' "$REPLY"
    render_lines
    shown limits || return 0
    if [ -n "$five_pct" ] && shown current; then
        fit_limit "$L_CURRENT" "$five_pct" "$five_reset"
        printf '%s\n' "$REPLY"
    fi
    if [ -n "$week_pct" ] && shown weekly; then
        fit_limit "$L_WEEKLY" "$week_pct" "$week_reset"
        printf '%s\n' "$REPLY"
    fi
    # Present only behind a Claude apps gateway with a spend limit.
    if [ -n "$spend_pct" ] && shown spend; then
        fit_limit "$L_SPEND" "$spend_pct" "$spend_reset" "$spend_usd"
        printf '%s\n' "$REPLY"
    fi
}

main "$@"
