#!/usr/bin/env bash
# bb 0.5.0 — bash build system. Portable: bash 3.2+ (macOS /bin/bash), Linux.
set -e
set -o pipefail
shopt -s nullglob extglob

BB_VERSION=0.5.1-rc1
SELF=${BASH_SOURCE[0]}

# ── platform probe ───────────────────────────────────────────
if command -v sha256sum >/dev/null 2>&1; then HASH_CMD=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then HASH_CMD=(shasum -a 256)
else echo "bb: need sha256sum or shasum" >&2; exit 3; fi
if stat -c '%n' . >/dev/null 2>&1; then STAT_FMT=(-c '%n|%Y|%s|%i')
else STAT_FMT=(-f '%N|%m|%z|%i'); fi
JOBS=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
case $(uname -s 2>/dev/null) in
  Darwin) SHLIB_EXT=dylib; SHLIB_FLAG=-dynamiclib ;;
  *) SHLIB_EXT=so; SHLIB_FLAG=-shared ;;
esac

# ── ui ───────────────────────────────────────────────────────
if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
  C_R=$(printf '\033[31m'); C_G=$(printf '\033[32m'); C_Y=$(printf '\033[33m')
  C_B=$(printf '\033[36m'); C_D=$(printf '\033[2m'); C_1=$(printf '\033[1m'); C_0=$(printf '\033[0m')
else C_R=; C_G=; C_Y=; C_B=; C_D=; C_1=; C_0=; fi
die(){ printf '%sbb: error:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
warnx(){ printf '%sbb: warn:%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
say(){ printf '%s\n' "$*" >&2; }
info(){ if [ "$VERBOSE" = 1 ]; then printf '%sbb:%s %s\n' "$C_D" "$C_0" "$*" >&2; fi; }

# ── defaults ─────────────────────────────────────────────────
VERBOSE=0 DRY=0 KEEP=0 MODE=enforce DO_SCAN=1 TRACE_ON=0 PROFILE=release
ACTION=build GRAPH_DOT=0 OUTDIR=build ROOT= META= POLICY_FILE= PROJECT_NAME=
CC=${CC:-cc} CXX=${CXX:-c++} AR=${AR:-ar}
CSTD=c11 CXXSTD=c++17 WARN='-Wall -Wextra'
CPPFLAGS= CFLAGS= CXXFLAGS= LDFLAGS= LDLIBS=
ALLOW_DIRS="build .bb dist out"
profile(){ printf -v "PF_$1" '%s' "$2"; }
profile debug   '-O0 -g'
profile release '-O2 -DNDEBUG'
profile reldeb  '-O2 -g'
profile minsize '-Os -DNDEBUG'

# ── string→int index (no assoc arrays) ───────────────────────
_bb_key(){
  local LC_ALL=C s=$1 out= ch hex i
  for ((i=0; i<${#s}; i++)); do
    ch=${s:i:1}
    case $ch in
      [A-Za-z0-9]) out="$out$ch" ;;
      *) printf -v hex '%02x' "'$ch"; out="${out}_$hex" ;;
    esac
  done
  KEY=$out
}
_bb_hash(){ local h; h=$("${HASH_CMD[@]}" <<<"$1"); H=${h%% *}; }
_bb_q(){ local s=${1//\'/\'\\\'\'}; Q="'$s'"; }

# node registry: every attribute is an integer-indexed array
NN=0
ID=(); KIND=(); NDIR=(); NAME=(); NFILE=(); NLINE=(); SRCS=(); DEPS=(); ODEPS=()
INCS=(); XINC=(); DEFS=(); NFLAGS=(); CMD=(); OUTS=(); TYPE=(); ALWAYS=()
OBJS=(); LANG=(); HDRD=(); HDONE=(); INPUTS=(); DEPFILE=(); NH=(); DIRTY=()
MARK=(); INDEG=(); STATE=(); CHILDREN=(); REASON=(); PIDOF=(); TSTART=()
TOPIDX=()
ORDER=(); TOPO=(); TESTS=(); QUEUE=(); RUN=(); STACK=(); FINDINGS=(); TRACE=()
FPATH=(); FHASH=(); FSIG=(); NF=0
SCAN_FILES=0 SCAN_SUPP=0 N_CRIT=0 N_HIGH=0 N_WARN=0

node_ix(){ _bb_key "$1"; local n="NIX_$KEY"; if [ -n "${!n+1}" ]; then NI=${!n}; else NI=-1; fi; }
file_ix(){
  _bb_key "$1"; local n="FIX_$KEY"
  if [ -n "${!n+1}" ]; then FI=${!n}; return; fi
  FI=$NF; NF=$((NF+1)); FPATH[FI]=$1; FHASH[FI]=; FSIG[FI]=
  printf -v "$n" '%s' "$FI"
}
short_add(){ _bb_key "$2"; local n="SH_$KEY"; printf -v "$n" '%s%s ' "${!n-}" "$1"; }
short_get(){ _bb_key "$1"; local n="SH_$KEY"; SHV=${!n-}; }

_bb_abs(){
  local p=$1 base=$2 part oIFS=$IFS
  case $p in /*) ;; *) p="$base/$p";; esac
  local -a parts out; IFS=/; read -r -a parts <<<"$p"; IFS=$oIFS
  out=()
  for part in ${parts[@]+"${parts[@]}"}; do
    case $part in
      ''|.) ;;
      ..) if [ ${#out[@]} -gt 0 ]; then unset "out[$(( ${#out[@]} - 1 ))]"; fi ;;
      *) out+=("$part") ;;
    esac
  done
  IFS=/; ABS="/${out[*]}"; IFS=$oIFS
}
relto_root(){ _bb_abs "$1" "$ROOT"; REL=${ABS#"$ROOT"/}; }
joinpath(){ if [ -n "$1" ]; then JP="$1/$2"; else JP="$2"; fi; }

now_us(){
  if [ -n "${EPOCHREALTIME:-}" ]; then T=${EPOCHREALTIME/./}; else T=$(( $(date +%s) * 1000000 )); fi
}

# ══ POLICY SCANNER ═══════════════════════════════════════════
init_rules(){
  local id
  for id in BB001 BB002 BB003 BB004 BB020 BB021 BB025 BB027; do printf -v "SEV_$id" '%s' critical; done
  for id in BB010 BB011 BB012 BB013 BB022 BB023 BB024 BB026 BB029 BB031; do printf -v "SEV_$id" '%s' high; done
  for id in BB028 BB030; do printf -v "SEV_$id" '%s' warn; done
  MSG_BB001="destructive path targets root or a system/user tree"
  MSG_BB002="raw disk/device operation"
  MSG_BB003="system power/session control"
  MSG_BB004="network payload piped into a shell"
  MSG_BB010="unquoted expansion in rm -rf: empty var becomes 'rm -rf /'"
  MSG_BB011="rm escapes the project via '..'"
  MSG_BB012="recursive delete outside the build tree; use bb_rm"
  MSG_BB013="rm -rf on a bare glob"
  MSG_BB020="filesystem formatting / partitioning tool"
  MSG_BB021="host shutdown or reboot"
  MSG_BB022="dd writing to a device node"
  MSG_BB023="privilege escalation inside a build script"
  MSG_BB024="recursive permission change on a system path"
  MSG_BB025="remote code execution pattern"
  MSG_BB026="dynamic construction defeats static scanning (unscannable)"
  MSG_BB027="fork bomb"
  MSG_BB028="destructive VCS operation"
  MSG_BB029="redirect into a device node"
  MSG_BB030="broad process kill"
  MSG_BB031="account / firewall / cron mutation"
}
policy_load(){
  local f=$1 line k v extra
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}; line=$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [ -n "$line" ] || continue
    read -r k v extra <<<"$line"
    case $k in
      mode) MODE=$v ;;
      disable) printf -v "OFF_$v" '%s' 1 ;;
      severity)
        case $v in BB[0-9][0-9][0-9]) ;; *) warnx "policy: invalid rule '$v'"; continue ;; esac
        case $extra in critical|high|warn) printf -v "SEV_$v" '%s' "$extra" ;;
          *) warnx "policy: invalid severity '$extra' for $v" ;; esac ;;
      allow_dirs) ALLOW_DIRS=$v ;;
      *) warnx "policy: unknown directive '$k'" ;;
    esac
  done <"$f"
}
_bb_commands(){
  local text=$1 n=${#text} i=0 ch nx q='' cur='' cmt='' line=1 esc=0 depth=0
  while [ $i -lt $n ]; do
    ch=${text:i:1}; nx=${text:i+1:1}
    if [ $esc = 1 ]; then
      if [ "$ch" = $'\n' ]; then line=$((line+1)); cur="$cur "; else cur="$cur\\$ch"; fi
      esc=0; i=$((i+1)); continue
    fi
    if [ "$ch" = '\' ] && [ "$q" != "'" ]; then esc=1; i=$((i+1)); continue; fi
    if [ -n "$q" ]; then
      cur="$cur$ch"; [ "$ch" = "$q" ] && q=''
      [ "$ch" = $'\n' ] && line=$((line+1)); i=$((i+1)); continue
    fi
    if [ $depth -gt 0 ]; then
      cur="$cur$ch"
      [ "$ch" = '(' ] && depth=$((depth+1))
      [ "$ch" = ')' ] && depth=$((depth-1))
      [ "$ch" = $'\n' ] && line=$((line+1)); i=$((i+1)); continue
    fi
    case $ch in
      '$') if [ "$nx" = '(' ]; then depth=1; cur="$cur\$("; i=$((i+2)); continue; fi; cur="$cur$ch" ;;
      "'"|'"') q=$ch; cur="$cur$ch" ;;
      '#') while [ $i -lt $n ] && [ "${text:i:1}" != $'\n' ]; do cmt="$cmt${text:i:1}"; i=$((i+1)); done; continue ;;
      ';'|'&'|'|') [ "$nx" = "$ch" ] && i=$((i+1))
                   printf '%s\x1f%s\x1f%s\n' "$line" "$cmt" "$cur"; cur=''; cmt='' ;;
      $'\n') printf '%s\x1f%s\x1f%s\n' "$line" "$cmt" "$cur"; cur=''; cmt=''; line=$((line+1)) ;;
      *) cur="$cur$ch" ;;
    esac
    i=$((i+1))
  done
  printf '%s\x1f%s\x1f%s\n' "$line" "$cmt" "$cur"
}
_bb_report(){
  local id=$1 file=$2 line=$3 cmd=$4
  local on="OFF_$id" sn="SEV_$id" mn="MSG_$id"
  [ -n "${!on-}" ] && return 0
  local sev=${!sn-warn}
  case $sev in critical) N_CRIT=$((N_CRIT+1));; high) N_HIGH=$((N_HIGH+1));; *) N_WARN=$((N_WARN+1));; esac
  FINDINGS+=("$sev"$'\x1f'"$id"$'\x1f'"$file"$'\x1f'"$line"$'\x1f'"${!mn-}"$'\x1f'"$cmd")
  return 0
}
_bb_check_rm(){
  local file=$1 line=$2 cmd=$3
  local -a tok targets; read -r -a tok <<<"$cmd"
  local rec=0 frc=0 i=1 t quoted tgt ok d
  targets=()
  while [ $i -lt ${#tok[@]} ]; do
    t=${tok[i]}
    case $t in
      --recursive) rec=1 ;;
      --force) frc=1 ;;
      --) i=$((i+1)); while [ $i -lt ${#tok[@]} ]; do targets+=("${tok[i]}"); i=$((i+1)); done; break ;;
      -?*) case $t in *[rR]*) rec=1;; esac; case $t in *f*) frc=1;; esac ;;
      *) targets+=("$t") ;;
    esac
    i=$((i+1))
  done
  for t in ${targets[@]+"${targets[@]}"}; do
    quoted=0; case $t in \"*\"|\'*\') quoted=1;; esac
    tgt=${t//[\"\']/}
    case $tgt in
      /|/\*|/.|//) _bb_report BB001 "$file" "$line" "$cmd"; continue ;;
      '~'|'~/'*|'$HOME'|'${HOME}'|'$HOME/'*|'${HOME}/'*) _bb_report BB001 "$file" "$line" "$cmd"; continue ;;
      /bin*|/boot*|/dev*|/etc*|/lib*|/opt*|/root*|/sbin*|/srv*|/sys*|/proc*|/usr*|/var*|/home*|/Users*|/System*|/Library*|/Applications*|/Volumes*)
        _bb_report BB001 "$file" "$line" "$cmd"; continue ;;
      '*'|'.*'|'./*') if [ $rec = 1 ]; then _bb_report BB013 "$file" "$line" "$cmd"; continue; fi ;;
    esac
    if [ $rec = 1 ] && [ $frc = 1 ] && [ $quoted = 0 ]; then
      case $tgt in *'$'*) _bb_report BB010 "$file" "$line" "$cmd"; continue;; esac
    fi
    case $tgt in ..|../*|*/../*) _bb_report BB011 "$file" "$line" "$cmd"; continue;; esac
    if [ $rec = 1 ]; then
      case $tgt in
        /*) ok=0; for d in $ALLOW_DIRS; do case $tgt in "$ROOT/$d"*) ok=1;; esac; done
            [ $ok = 1 ] || _bb_report BB012 "$file" "$line" "$cmd" ;;
      esac
    fi
  done
  return 0
}
_bb_scan_cmd(){
  local file=$1 line=$2 cmd=$3 first rest name
  cmd=$(printf '%s' "$cmd" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  [ -n "$cmd" ] || return 0
  local re='^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+'
  while [[ $cmd =~ $re ]]; do cmd=${cmd#"${BASH_REMATCH[0]}"}; done
  read -r first rest <<<"$cmd"
  [ -n "$first" ] || return 0
  while :; do
    case $first in
      sudo|doas) _bb_report BB023 "$file" "$line" "$cmd" ;;
      command|builtin|exec|env|nohup|time|nice|ionice|'\') ;;
      *) break ;;
    esac
    cmd=${cmd#"$first"}; cmd=${cmd#"${cmd%%[![:space:]]*}"}
    read -r first rest <<<"$cmd"; [ -n "$first" ] || return 0
  done
  name=${first//[\"\']/}; name=${name##*/}; name=${name#\\}
  case $name in
    rm) _bb_check_rm "$file" "$line" "$cmd" ;;
    mkfs|mkfs.*|mke2fs|mkswap|mkdosfs|newfs|newfs_*|fdisk|sfdisk|gdisk|sgdisk|parted|diskutil|format|blkdiscard|wipefs|shred)
      _bb_report BB020 "$file" "$line" "$cmd" ;;
    shutdown|reboot|poweroff|halt|kexec) _bb_report BB021 "$file" "$line" "$cmd" ;;
    init|telinit) case $rest in 0*|6*) _bb_report BB021 "$file" "$line" "$cmd";; esac ;;
    systemctl) case $rest in stop*|disable*|mask*|reboot*|poweroff*|halt*|isolate*) _bb_report BB021 "$file" "$line" "$cmd";; esac ;;
    dd) case $cmd in *of=/dev/*) _bb_report BB022 "$file" "$line" "$cmd";; esac ;;
    chmod|chown) case $cmd in *-R*[[:space:]]/|*-R*[[:space:]]/*|*777[[:space:]]/*) _bb_report BB024 "$file" "$line" "$cmd";; esac ;;
    eval) _bb_report BB026 "$file" "$line" "$cmd" ;;
    crontab) case $rest in *-r*) _bb_report BB031 "$file" "$line" "$cmd";; esac ;;
    userdel|usermod|passwd|groupdel) _bb_report BB031 "$file" "$line" "$cmd" ;;
    iptables|nft|ufw) case $cmd in *-F*|--flush*|*disable*) _bb_report BB031 "$file" "$line" "$cmd";; esac ;;
    killall|pkill) case $cmd in *-9*) _bb_report BB030 "$file" "$line" "$cmd";; esac ;;
    kill) case $rest in *-9*-1*) _bb_report BB030 "$file" "$line" "$cmd";; esac ;;
    git) case $rest in push*--force*|push*-f*|reset*--hard*) _bb_report BB028 "$file" "$line" "$cmd";; esac ;;
  esac
  case $cmd in *'>'*[[:space:]]/dev/*) _bb_report BB029 "$file" "$line" "$cmd";; esac
  case $cmd in *base64*-d*|*base64*--decode*) _bb_report BB026 "$file" "$line" "$cmd";; esac
  return 0
}
_bb_scan_text(){
  local file=$1 text=$2 ln cmt cmd id ids
  SCAN_FILES=$((SCAN_FILES+1))
  local re_pipe='(curl|wget|fetch)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba)?sh'
  local re_bomb=':\(\)[[:space:]]*\{.*:\|:.*&'
  [[ $text =~ $re_pipe ]] && _bb_report BB025 "$file" 1 "curl … | sh"
  [[ $text =~ $re_bomb ]] && _bb_report BB027 "$file" 1 "fork bomb"
  case $text in *'${!'*) _bb_report BB026 "$file" 1 'indirect expansion ${!var}';; esac
  while IFS=$'\x1f' read -r ln cmt cmd; do
    case $cmt in
      *bb:allow*)
        ids=${cmt#*bb:allow}; ids=${ids%%reason*}
        case $cmt in
          *reason=*) for id in $ids; do printf -v "OFF_$id" '%s' 1; SCAN_SUPP=$((SCAN_SUPP+1)); done ;;
          *) warnx "$file:$ln: bb:allow without reason= is ignored" ;;
        esac ;;
    esac
    _bb_scan_cmd "$file" "$ln" "$cmd"
  done < <(_bb_commands "$text")
  return 0
}
_bb_scan_file(){ [ -f "$1" ] || return 0; info "scan $1"; _bb_scan_text "$1" "$(cat "$1")"; }
scan_report(){
  local e sev id file line msg cmd color
  for e in ${FINDINGS[@]+"${FINDINGS[@]}"}; do
    IFS=$'\x1f' read -r sev id file line msg cmd <<<"$e"
    case $sev in critical) color=$C_R;; high) color=$C_Y;; *) color=$C_D;; esac
    printf '%s%-8s%s %s%s:%s%s  %s\n' "$color" "$sev" "$C_0" "$C_1" "${file#"$ROOT"/}" "$line" "$C_0" "$msg" >&2
    printf '         %s%s%s  %s\n' "$C_D" "$id" "$C_0" "${cmd:0:110}" >&2
  done
  printf '%sscan:%s %d file(s) · %d critical · %d high · %d warn · %d suppressed\n' \
    "$C_B" "$C_0" "$SCAN_FILES" "$N_CRIT" "$N_HIGH" "$N_WARN" "$SCAN_SUPP" >&2
  if [ "$MODE" = enforce ] && [ $((N_CRIT + N_HIGH)) -gt 0 ]; then
    say "${C_R}policy: refusing to execute. Fix, add '# bb:allow BBxxx reason=\"…\"', or --mode warn.${C_0}"
    return 2
  fi
  return 0
}

# ══ PROJECT API ══════════════════════════════════════════════
BB_DIR= BB_FILE=
project(){ PROJECT_NAME=$1; }
cc_library(){ _declare cc_library "$@"; }
cc_binary(){ _declare cc_binary "$@"; }
cc_test(){ _declare cc_test "$@"; }
gen(){ _declare gen "$@"; }
task(){ _declare task "$@"; }
group(){ _declare group "$@"; }
bb_rm(){
  local p
  for p in "$@"; do
    _bb_abs "$p" "$PWD"
    case $ABS in "$ROOT"/*) ;; *) die "bb_rm: outside project: $ABS";; esac
    case ${ABS#"$ROOT"/} in .git*) die "bb_rm: refuses .git";; esac
    [ -e "$ABS" ] || continue
    rm -rf -- "$ABS"
  done
}
_declare(){
  local kind=$1 name=$2; shift 2
  local nid
  if [ -n "$BB_DIR" ]; then nid="//${BB_DIR}:${name}"; else nid="//:${name}"; fi
  node_ix "$nid"; [ "$NI" = -1 ] || die "duplicate target $nid"
  NI=$NN; NN=$((NN+1)); _bb_key "$nid"; printf -v "NIX_$KEY" '%s' "$NI"
  ID[NI]=$nid; KIND[NI]=$kind; NDIR[NI]=$BB_DIR; NAME[NI]=$name
  NFILE[NI]=$BB_FILE; NLINE[NI]=${BASH_LINENO[1]:-0}
  SRCS[NI]=; DEPS[NI]=; ODEPS[NI]=; INCS[NI]=; XINC[NI]=; DEFS[NI]=; NFLAGS[NI]=
  CMD[NI]=; OUTS[NI]=; TYPE[NI]=static; ALWAYS[NI]=0; OBJS[NI]=; LANG[NI]=c
  HDRD[NI]=; HDONE[NI]=0; INPUTS[NI]=; DEPFILE[NI]=; CHILDREN[NI]=
  ORDER+=("$NI"); short_add "$NI" "$name"
  local key= tok; local -a acc; acc=()
  for tok in "$@"; do
    if [[ $tok =~ ^[A-Z][A-Z0-9_]*$ ]]; then
      [ -n "$key" ] && _kv "$NI" "$key" ${acc[@]+"${acc[@]}"}
      key=$tok; acc=()
    else acc+=("$tok"); fi
  done
  [ -n "$key" ] && _kv "$NI" "$key" ${acc[@]+"${acc[@]}"}
  if [ "$kind" = cc_library ] || [ "$kind" = cc_binary ] || [ "$kind" = cc_test ]; then
    local s oid objs= lang=c
    for s in ${SRCS[NI]}; do
      case $s in *.cc|*.cpp|*.cxx|*.C|*.mm) lang=cxx;; esac
      _bb_key "$s"; oid="${nid}~${KEY}.o"
      local oi=$NN; NN=$((NN+1)); _bb_key "$oid"; printf -v "NIX_$KEY" '%s' "$oi"
      ID[oi]=$oid; KIND[oi]=obj; NDIR[oi]=$BB_DIR; NAME[oi]=$s
      NFILE[oi]=$BB_FILE; NLINE[oi]=${NLINE[NI]}
      SRCS[oi]=$s; DEPS[oi]=; ODEPS[oi]=; OUTS[oi]=; CMD[oi]=; INPUTS[oi]=$s
      ALWAYS[oi]=0; CHILDREN[oi]=; OBJS[oi]=; INCS[oi]=; XINC[oi]=; DEFS[oi]=
      NFLAGS[oi]=; TYPE[oi]=static; HDRD[oi]=; HDONE[oi]=0; LANG[oi]=$lang
      ORDER+=("$oi"); objs="$objs$oi "
    done
    LANG[NI]=$lang; OBJS[NI]=$objs
    [ "$kind" = cc_test ] && TESTS+=("$NI")
  fi
  return 0
}
_kv(){
  local ni=$1 key=$2; shift 2
  local v g d=${NDIR[ni]}
  case $key in
    SOURCES|SRCS) for v in "$@"; do joinpath "$d" "$v"; for g in $JP; do
                    [ -f "$g" ] && SRCS[ni]="${SRCS[ni]}$g "; done; done ;;
    HEADERS) for v in "$@"; do joinpath "$d" "$v"; relto_root "$JP"; INPUTS[ni]="${INPUTS[ni]}$REL "; done ;;
    DEPS|DEPENDS) DEPS[ni]="${DEPS[ni]}$* " ;;
    ORDER_DEPS) ODEPS[ni]="${ODEPS[ni]}$* " ;;
    INCLUDES) for v in "$@"; do joinpath "$d" "$v"; relto_root "$JP"; INCS[ni]="${INCS[ni]}$REL "; done ;;
    EXPORT_INCLUDES) for v in "$@"; do joinpath "$d" "$v"; relto_root "$JP"; XINC[ni]="${XINC[ni]}$REL "; done ;;
    DEFINES) DEFS[ni]="${DEFS[ni]}$* " ;;
    FLAGS) NFLAGS[ni]="${NFLAGS[ni]}$* " ;;
    OUTPUTS|OUT) for v in "$@"; do joinpath "$d" "$v"; relto_root "$JP"; OUTS[ni]="${OUTS[ni]}$REL "; done ;;
    CMD) CMD[ni]="$*" ;;
    TYPE) TYPE[ni]=$1 ;;
    ALWAYS) ALWAYS[ni]=1 ;;
    *) die "${NFILE[ni]}: unknown key '$key' in ${ID[ni]}" ;;
  esac
}

# ══ discovery ════════════════════════════════════════════════
find_root(){
  local d=$PWD
  while [ "$d" != / ]; do
    if [ -f "$d/bb.conf" ] || [ -f "$d/.bbroot" ]; then ROOT=$d; return; fi
    d=${d%/*}; [ -n "$d" ] || d=/
  done
  ROOT=$PWD
}
rel_of(){ RELD=${1#"$ROOT"}; RELD=${RELD#/}; }
load_build_files(){
  local f
  for f in ${BUILD_FILES[@]+"${BUILD_FILES[@]}"}; do
    if [ "$DO_SCAN" = 1 ] && [ "$MODE" != off ]; then _bb_scan_file "$f"; fi
  done
  if [ "$DO_SCAN" = 1 ] && [ "$MODE" != off ]; then scan_report || exit 2; fi
  for f in ${BUILD_FILES[@]+"${BUILD_FILES[@]}"}; do
    BB_FILE=$f; rel_of "$(dirname "$f")"; BB_DIR=$RELD
    info "load ${f#"$ROOT"/}"
    . "$f"
  done
  BB_DIR= BB_FILE=
}
auto_discover(){
  say "${C_Y}no Build.sh found — autoscanning${C_0}"
  local d f base; local -a files libs bins
  while IFS= read -r d; do
    files=("$d"/*.c "$d"/*.cc "$d"/*.cpp "$d"/*.cxx)
    [ ${#files[@]} -gt 0 ] || continue
    rel_of "$d"; BB_DIR=$RELD; BB_FILE="$d/(auto)"
    libs=(); bins=()
    for f in "${files[@]}"; do
      if grep -qE '^[[:space:]]*(int|void)[[:space:]]+main[[:space:]]*\(' "$f"; then bins+=("${f##*/}")
      else libs+=("${f##*/}"); fi
    done
    base=${d##*/}; [ -n "$BB_DIR" ] || base=lib
    if [ ${#libs[@]} -gt 0 ]; then cc_library "$base" SOURCES "${libs[@]}" EXPORT_INCLUDES .; fi
    for f in ${bins[@]+"${bins[@]}"}; do
      local n=${f%.*}
      case $BB_DIR in
        *test*) if [ ${#libs[@]} -gt 0 ]; then cc_test "$n" SOURCES "$f" DEPS "$base"; else cc_test "$n" SOURCES "$f"; fi ;;
        *) if [ ${#libs[@]} -gt 0 ]; then cc_binary "$n" SOURCES "$f" DEPS "$base"; else cc_binary "$n" SOURCES "$f"; fi ;;
      esac
    done
  done < <(find "$ROOT" \( -name .git -o -name .bb -o -name "$OUTDIR" -o -name node_modules \) -prune -o -type d -print | LC_ALL=C sort)
  BB_DIR= BB_FILE=
}

# ══ resolve + prepare ════════════════════════════════════════
resolve_dep(){
  local d=$1 t=$2 cand
  DEP=
  case $t in
    //*:*) cand=$t ;;
    //*) cand="$t:${t##*/}" ;;
    :*) if [ -n "$d" ]; then cand="//$d:${t#:}"; else cand="//:${t#:}"; fi ;;
    *) if [ -n "$d" ]; then cand="//$d:$t"; else cand="//:$t"; fi
       node_ix "$cand"
       if [ "$NI" = -1 ]; then
         short_get "$t"
         if [ -n "$SHV" ] && [ "${SHV% }" = "${SHV%% *}" ]; then DEP=${SHV%% *}; return 0; fi
         joinpath "$d" "$t"
         if [ -f "$ROOT/$JP" ]; then return 0; fi
         die "unresolved dependency '$t'"
       fi ;;
  esac
  node_ix "$cand"; [ "$NI" != -1 ] || die "unknown target '$cand'"
  DEP=$NI
}
resolve_all_deps(){
  local i dep rd od
  for i in "${ORDER[@]}"; do
    rd=; od=
    for dep in ${DEPS[i]}; do
      resolve_dep "${NDIR[i]}" "$dep"
      if [ -n "$DEP" ]; then rd="$rd$DEP "
      else
        joinpath "${NDIR[i]}" "$dep"; relto_root "$JP"
        INPUTS[i]="${INPUTS[i]}$REL "
      fi
    done
    for dep in ${ODEPS[i]}; do
      resolve_dep "${NDIR[i]}" "$dep"
      [ -n "$DEP" ] && od="$od$DEP "
    done
    DEPS[i]=$rd; ODEPS[i]=$od
  done
}
hdrdeps(){
  local n=$1 d acc=
  [ "${HDONE[n]}" = 1 ] && return 0
  for d in ${DEPS[n]}; do
    case ${KIND[d]} in
      gen|task) acc="$acc$d " ;;
      cc_library|cc_binary) hdrdeps "$d"; acc="$acc${HDRD[d]}" ;;
    esac
  done
  HDRD[n]=$acc; HDONE[n]=1
}
CLOS=
closure(){ CLOS=" "; _clos_rec "$1"; }
_clos_rec(){
  local n=$1 d
  case "$CLOS" in *" $n "*) return 0;; esac
  CLOS="$CLOS$n "
  for d in ${DEPS[n]} ${ODEPS[n]}; do _clos_rec "$d"; done
}
in_clos(){ case "$CLOS" in *" $1 "*) return 0;; esac; return 1; }

prepare(){
  local i d dep f out dirk pic lang cc std extra incs defs objs libs t ld
  for i in "${ORDER[@]}"; do case ${KIND[i]} in cc_*) hdrdeps "$i";; esac; done
  for i in "${ORDER[@]}"; do
    local k=${KIND[i]} sd=${NDIR[i]:-.}
    _bb_key "${ID[i]}"; local S=$KEY
    case $k in
      obj)
        OUTS[i]="$OUTDIR/$PROFILE/obj/$sd/$S.o"
        DEPFILE[i]="$META/dep/$S.d"
        local parent=${ID[i]%%~*}; node_ix "$parent"; local p=$NI
        DEPS[i]=${HDRD[p]}; ODEPS[i]=${DEPS[p]}
        local df=${DEPFILE[i]} hdrs= relhdr=
        if [ -f "$df" ]; then
          hdrs=$(tr -d '\\' <"$df" | sed 's/^[^:]*://')
          for f in $hdrs; do
            case $f in "$ROOT"/*) f=${f#"$ROOT"/} ;; esac
            relhdr="$relhdr$f "
          done
          INPUTS[i]=$relhdr
        else
          INPUTS[i]=${SRCS[i]}
        fi ;;
      cc_library)
        if [ "${TYPE[i]}" = shared ]; then out="$OUTDIR/$PROFILE/lib/lib${NAME[i]}.$SHLIB_EXT"
        else out="$OUTDIR/$PROFILE/lib/lib${NAME[i]}.a"; fi
        OUTS[i]=$out ;;
      cc_binary) OUTS[i]="$OUTDIR/$PROFILE/bin/${NAME[i]}" ;;
      cc_test)   OUTS[i]="$OUTDIR/$PROFILE/bin/${NAME[i]}.test" ;;
      gen) [ -n "${OUTS[i]}" ] || die "${ID[i]}: gen needs OUTPUTS" ;;
      task) OUTS[i]="$META/stamp/$S.stamp" ;;
      group) OUTS[i]= ;;
    esac
  done
  for i in "${ORDER[@]}"; do
    local k=${KIND[i]} dir=${NDIR[i]:-.}
    _bb_q "$ROOT"; incs="-I$Q"; _bb_q "$ROOT/$dir"; incs="$incs -I$Q"
    if [ "$k" = obj ]; then
      local parent_id=${ID[i]%%~*}; node_ix "$parent_id"; closure "$NI"
    else
      closure "$i"
    fi
    defs=
    for d in $CLOS; do
      for f in ${XINC[d]:-} ${INCS[d]:-}; do _bb_q "$ROOT/$f"; incs="$incs -I$Q"; done
      defs="$defs ${DEFS[d]:-}"
    done
    local pfn="PF_$PROFILE" pflags=${!pfn-}
    case $k in
      obj)
        local src=${SRCS[i]} parent=${ID[i]%%~*}; node_ix "$parent"; local p=$NI
        case $src in
          *.cc|*.cpp|*.cxx|*.C) cc=$CXX; std="-std=$CXXSTD"; extra=$CXXFLAGS; lang=cxx ;;
          *) cc=$CC; std="-std=$CSTD"; extra=$CFLAGS; lang=c ;;
        esac
        pic=; [ "${TYPE[p]}" = shared ] && pic=-fPIC
        _bb_q "$cc"; local qc=$Q
        _bb_q "$ROOT/$src"; local qs=$Q
        _bb_q "$ROOT/${OUTS[i]}"; local qo=$Q
        _bb_q "${DEPFILE[i]}"; local qd=$Q
        CMD[i]="$qc $std $WARN $pflags $CPPFLAGS $extra $incs $defs ${NFLAGS[p]} $pic -MMD -MF $qd -c $qs -o $qo" ;;
      cc_library)
        objs=; for d in ${OBJS[i]}; do _bb_q "$ROOT/${OUTS[d]}"; objs="$objs $Q"; done
        _bb_q "$ROOT/${OUTS[i]}"; local qo=$Q
        if [ "${TYPE[i]}" = shared ]; then _bb_q "$CC"
          CMD[i]="$Q $SHLIB_FLAG $LDFLAGS -o $qo $objs $LDLIBS"
        else _bb_q "$AR"; CMD[i]="$Q rcs $qo $objs"; fi ;;
      cc_binary|cc_test)
        objs=; libs=; local llang=c
        for d in ${OBJS[i]}; do _bb_q "$ROOT/${OUTS[d]}"; objs="$objs $Q"; done
        for (( t=${#TOPO[@]}-1; t>=0; t-- )); do
          d=${TOPO[t]}
          in_clos "$d" || continue
          [ "${KIND[d]}" = cc_library ] && { _bb_q "$ROOT/${OUTS[d]}"; libs="$libs $Q"; }
          [ "${LANG[d]}" = cxx ] && llang=cxx
        done
        [ "${LANG[i]}" = cxx ] && llang=cxx
        ld=$CC; [ "$llang" = cxx ] && ld=$CXX
        _bb_q "$ld"; local ql=$Q; _bb_q "$ROOT/${OUTS[i]}"; local qo=$Q
        CMD[i]="$ql -o $qo $objs $libs $LDFLAGS $LDLIBS" ;;
      gen|task)
        local ins= outs= fi1= fo1= c=${CMD[i]} qin qout qins qouts qdir qroot qoutdir
        for f in ${SRCS[i]}; do ins="$ins $ROOT/$f"; [ -n "$fi1" ] || fi1=$f; done
        for f in ${OUTS[i]}; do outs="$outs $ROOT/$f"; [ -n "$fo1" ] || fo1=$f; done
        _bb_q "$ROOT/${fi1:-}"; qin=$Q
        _bb_q "$ROOT/${fo1:-}"; qout=$Q
        _bb_q "$ins"; qins=$Q
        _bb_q "$outs"; qouts=$Q
        _bb_q "$ROOT/$dir"; qdir=$Q
        _bb_q "$ROOT"; qroot=$Q
        _bb_q "$ROOT/$OUTDIR/$PROFILE"; qoutdir=$Q
        CMD[i]="cd $qdir && { IN=$qin; OUT=$qout; INS=$qins; OUTS=$qouts; DIR=$qdir; ROOT=$qroot; OUTDIR=$qoutdir; export IN OUT INS OUTS DIR ROOT OUTDIR; $c; }"
        [ "$k" = task ] && { _bb_q "$ROOT/${OUTS[i]}"; CMD[i]="${CMD[i]} && touch $Q"; }
        INPUTS[i]="${INPUTS[i]} ${SRCS[i]}" ;;
    esac
  done
  for i in "${ORDER[@]}"; do
    case ${KIND[i]} in cc_library|cc_binary|cc_test) DEPS[i]="${OBJS[i]}${DEPS[i]}";; esac
  done
  if [ "$DO_SCAN" = 1 ] && [ "$MODE" != off ]; then
    local s p sn
    for i in "${ORDER[@]}"; do
      for s in $(printf '%s\n' "${CMD[i]}" | grep -oE "[^ ']*\.sh" || true); do
        p=$s; case $p in /*) ;; *) joinpath "${NDIR[i]}" "$s"; p="$ROOT/$JP";; esac
        sn="SC_$(_bb_key "$p"; printf '%s' "$KEY")"
        [ -f "$p" ] && [ -z "${!sn-}" ] && { printf -v "$sn" '%s' 1; _bb_scan_file "$p"; }
      done
    done
    scan_report || exit 2
  fi
}

# ══ hashing ══════════════════════════════════════════════════
hash_inputs(){
  local i f j; local -a all paths; local sig line h p
  all=(); paths=()
  for i in "${ORDER[@]}"; do
    for f in ${INPUTS[i]}; do
      file_ix "$f"
      [ -f "$ROOT/$f" ] || continue
      case " ${ALLIX:-} " in *" $FI "*) ;; *) ALLIX="${ALLIX:-} $FI"; all+=("$FI");; esac
    done
  done
  [ ${#all[@]} -gt 0 ] || return 0
  for j in "${all[@]}"; do paths+=("$ROOT/${FPATH[j]}"); done
  while IFS='|' read -r p m s ino; do
    file_ix "${p#"$ROOT"/}"; FSIG[FI]="$m:$s:$ino"
  done < <(stat "${STAT_FMT[@]}" "${paths[@]}" 2>/dev/null || true)
  local -a todo; todo=()
  for j in "${all[@]}"; do
    f=${FPATH[j]}
    local cn="CS_$(_bb_key "$f"; printf '%s' "$KEY")" hn="CH_$(_bb_key "$f"; printf '%s' "$KEY")"
    if [ -n "${FSIG[j]}" ] && [ "${!cn-}" = "${FSIG[j]}" ]; then FHASH[j]=${!hn-}
    else todo+=("$j"); fi
  done
  if [ ${#todo[@]} -gt 0 ]; then
    paths=(); for j in "${todo[@]}"; do paths+=("$ROOT/${FPATH[j]}"); done
    while IFS= read -r line; do
      h=${line%% *}; p=${line#*  }; p=${p#"$ROOT"/}
      file_ix "$p"; FHASH[FI]=$h
      printf -v "CS_$(_bb_key "$p"; printf '%s' "$KEY")" '%s' "${FSIG[FI]}"
      printf -v "CH_$(_bb_key "$p"; printf '%s' "$KEY")" '%s' "$h"
      CACHE_DIRTY=1
    done < <("${HASH_CMD[@]}" "${paths[@]}")
  fi
}
load_cache(){
  [ -f "$META/hashcache" ] || return 0
  local p sig h
  while IFS=$'\x1f' read -r p sig h; do
    _bb_key "$p"
    printf -v "CS_$KEY" '%s' "$sig"; printf -v "CH_$KEY" '%s' "$h"
    CKEYS="${CKEYS:-}$p"$'\n'
  done <"$META/hashcache"
}
save_cache(){
  [ "${CACHE_DIRTY:-0}" = 1 ] || return 0
  local j cn hn
  : >"$META/hashcache.tmp"
  for j in $(seq 0 $((NF-1))); do
    _bb_key "${FPATH[j]}"
    cn="CH_$KEY"; hn="CS_$KEY"
    [ -n "${!cn-}" ] || continue
    printf '%s\x1f%s\x1f%s\n' "${FPATH[j]}" "${!hn-}" "${!cn-}" >>"$META/hashcache.tmp"
  done
  mv -- "$META/hashcache.tmp" "$META/hashcache"
}
hash_nodes(){
  local i f d payload old toolid pf
  toolid=$( { $CC --version 2>/dev/null; $CXX --version 2>/dev/null; } || true)
  toolid=$(printf '%s\n' "$toolid" | sed -n '1,2p')
  _bb_hash "$toolid"; toolid=$H
  for i in "${TOPO[@]}"; do
    payload="k=${KIND[i]}|p=$PROFILE|t=$toolid|c=${CMD[i]}"$'\n'
    for f in ${INPUTS[i]}; do file_ix "$f"; payload="${payload}f:$f=${FHASH[FI]:-MISSING}"$'\n'; done
    for d in ${DEPS[i]}; do payload="${payload}d:$d=${NH[d]:-}"$'\n'; done
    _bb_hash "$payload"; NH[i]=$H
    _bb_key "${ID[i]}"; old=$(cat "$META/state/$KEY.hash" 2>/dev/null || true)
    local dirty=0
    [ "$old" != "${NH[i]}" ] && { dirty=1; REASON[i]="recipe/inputs changed"; }
    for f in ${OUTS[i]}; do [ -e "$ROOT/$f" ] || { dirty=1; REASON[i]="missing output"; }; done
    for d in ${DEPS[i]}; do [ "${DIRTY[d]:-0}" = 1 ] && { dirty=1; REASON[i]=${REASON[i]:-dependency rebuilt}; }; done
    [ "${ALWAYS[i]}" = 1 ] && { dirty=1; REASON[i]="ALWAYS"; }
    DIRTY[i]=$dirty; REASON[i]=${REASON[i]:-up to date}
  done
}

# ══ graph + scheduler ════════════════════════════════════════
topo_sort(){
  local r i=0
  MARK=(); TOPO=(); STACK=()
  for r in "$@"; do _visit "$r"; done
  for r in "${TOPO[@]}"; do TOPIDX[r]=$i; i=$((i+1)); done
}
_visit(){
  local n=$1 d
  case ${MARK[n]:-0} in
    1) die "dependency cycle: ${STACK[*]} -> ${ID[n]}" ;;
    2) return 0 ;;
  esac
  MARK[n]=1; STACK+=("${ID[n]}")
  for d in ${DEPS[n]} ${ODEPS[n]} ${OBJS[n]:-}; do _visit "$d"; done
  unset "STACK[$(( ${#STACK[@]} - 1 ))]"
  MARK[n]=2; TOPO+=("$n")
}
build_children(){
  local n d
  for n in "${TOPO[@]}"; do
    for d in ${DEPS[n]} ${ODEPS[n]}; do CHILDREN[d]="${CHILDREN[d]}$n "; done
  done
}
_release(){
  local n=$1 d c
  for d in ${CHILDREN[n]}; do
    c=$(( ${INDEG[d]} - 1 )); INDEG[d]=$c
    if [ "$c" = 0 ] && [ "${STATE[d]}" = pending ]; then QUEUE+=("$d"); fi
  done
}
_mark_skip(){
  local n=$1 d
  for d in ${CHILDREN[n]}; do
    [ "${STATE[d]}" = pending ] || continue
    STATE[d]=skip; _mark_skip "$d"
  done
}
execute(){
  local n d c total=0 done_n=0 failed=0 running=0 qi=0 rc i newx
  local -a newrun
  for n in "${TOPO[@]}"; do
    [ "${DIRTY[n]}" = 1 ] && total=$((total+1))
    c=0; for d in ${DEPS[n]} ${ODEPS[n]}; do c=$((c+1)); done
    INDEG[n]=$c; STATE[n]=pending
  done
  for n in "${TOPO[@]}"; do [ "$c" ] && [ "${INDEG[n]}" = 0 ] && QUEUE+=("$n"); done
  FIFO="$META/run.fifo"; rm -f -- "$FIFO"; mkfifo "$FIFO" || die "mkfifo failed"
  exec 3<>"$FIFO"
  trap 'exec 3>&- 2>/dev/null; rm -f -- "$FIFO" 2>/dev/null' EXIT
  while :; do
    while [ $qi -lt ${#QUEUE[@]} ] && [ $running -lt "$JOBS" ] && { [ $failed = 0 ] || [ "$KEEP" = 1 ]; }; do
      n=${QUEUE[qi]}; qi=$((qi+1))
      if [ "${STATE[n]}" = skip ]; then _release "$n"; continue; fi
      if [ "${DIRTY[n]}" != 1 ]; then STATE[n]=done; _release "$n"; continue; fi
      if [ "$DRY" = 1 ]; then
        printf '%s+ %s%s\n' "$C_D" "${CMD[n]:-# ${ID[n]}}" "$C_0"
        STATE[n]=done; _release "$n"; continue
      fi
      done_n=$((done_n+1))
      printf '%s[%d/%d]%s %-6s %s\n' "$C_B" "$done_n" "$total" "$C_0" "${KIND[n]}" "${OUTS[n]:-${ID[n]}}" >&2
      [ "$VERBOSE" = 1 ] && printf '        %s\n' "${CMD[n]}" >&2
      _bb_key "${ID[n]}"; local S=$KEY
      rm -f -- "$META/status/$S.rc"
      if [ "$TRACE_ON" = 1 ]; then now_us; TSTART[n]=$T; fi
      (
        rc=0
        (
          set -e
          cd "$ROOT"
          for o in ${OUTS[n]}; do mkdir -p -- "$(dirname "$ROOT/$o")"; done
          [ -n "${DEPFILE[n]}" ] && mkdir -p -- "$(dirname "${DEPFILE[n]}")"
          [ -n "${CMD[n]}" ] && bash -c "set -e; ${CMD[n]}"
        ) >"$META/logs/$S.log" 2>&1 || rc=$?
        printf '%s\n' "$rc" >"$META/status/$S.rc"
        printf '%s\n' "$n" >&3
      ) &
      PIDOF[n]=$!; STATE[n]=running; RUN+=("$n"); running=$((running+1))
    done
    [ $running = 0 ] && break
    i=
    if read -r -t 2 i <&3; then :; else
      for x in ${RUN[@]+"${RUN[@]}"}; do
        _bb_key "${ID[x]}"
        [ -f "$META/status/$KEY.rc" ] && { i=$x; break; }
      done
      [ -n "$i" ] || i=${RUN[0]}
    fi
    [ -n "$i" ] || continue
    [ "${STATE[i]}" = running ] || continue
    _bb_key "${ID[i]}"; local S=$KEY
    rc=0; wait "${PIDOF[i]}" 2>/dev/null || rc=$?
    [ -f "$META/status/$S.rc" ] && rc=$(cat "$META/status/$S.rc")
    running=$((running-1))
    newrun=(); for x in ${RUN[@]+"${RUN[@]}"}; do [ "$x" != "$i" ] && newrun+=("$x"); done
    RUN=(${newrun[@]+"${newrun[@]}"})
    if [ "$TRACE_ON" = 1 ]; then now_us
      TRACE+=("{\"name\":\"${ID[i]}\",\"cat\":\"${KIND[i]}\",\"ph\":\"X\",\"ts\":${TSTART[i]},\"dur\":$((T-TSTART[i])),\"pid\":1,\"tid\":1}")
    fi
    [ "$VERBOSE" = 1 ] && cat "$META/logs/$S.log" >&2
    if [ "$rc" = 0 ]; then
      STATE[i]=done; printf '%s' "${NH[i]}" >"$META/state/$S.hash"; _release "$i"
    else
      failed=$((failed+1)); STATE[i]=fail
      printf '%sFAILED%s %s\n' "$C_R" "$C_0" "${ID[i]}" >&2
      sed 's/^/    /' "$META/logs/$S.log" >&2
      _mark_skip "$i"; _release "$i"
    fi
  done
  exec 3>&-; rm -f -- "$FIFO"; trap - EXIT
  if [ $failed -gt 0 ]; then say "${C_R}build failed: $failed target(s)${C_0}"; return 1; fi
  if [ "$DRY" = 1 ]; then say "${C_D}dry run: $total target(s) would run${C_0}"
  else say "${C_G}ok${C_0} $total built, $(( ${#TOPO[@]} - total )) up-to-date"; fi
  return 0
}
write_trace(){
  [ ${#TRACE[@]} -gt 0 ] || return 0
  local oIFS=$IFS; IFS=,
  printf '{"traceEvents":[%s],"displayTimeUnit":"ms"}\n' "${TRACE[*]}" >"$META/trace.json"
  IFS=$oIFS
}

# ══ commands ═════════════════════════════════════════════════
do_list(){ local i; for i in "${ORDER[@]}"; do
  [ "${KIND[i]}" = obj ] && continue
  printf '%-11s %-34s %s\n' "${KIND[i]}" "${ID[i]}" "${OUTS[i]}"; done; }
do_graph(){
  local n d
  if [ "${1:-}" = --dot ]; then
    echo 'digraph bb {'; echo '  rankdir=LR; node [shape=box,fontsize=10];'
    for n in "${TOPO[@]}"; do
      for d in ${DEPS[n]}; do printf '  "%s" -> "%s";\n' "${ID[d]}" "${ID[n]}"; done
      for d in ${ODEPS[n]}; do printf '  "%s" -> "%s" [style=dashed];\n' "${ID[d]}" "${ID[n]}"; done
    done; echo '}'
  else
    for n in "${TOPO[@]}"; do
      printf '%s%s%s %s\n' "$C_1" "${ID[n]}" "$C_0" "$( [ "${DIRTY[n]}" = 1 ] && printf '%sDIRTY%s' "$C_Y" "$C_0" || printf '%sclean%s' "$C_D" "$C_0")"
      for d in ${DEPS[n]}; do printf '  |- %s\n' "${ID[d]}"; done
      for d in ${ODEPS[n]}; do printf '  :. %s (order-only)\n' "${ID[d]}"; done
    done
  fi
}
do_explain(){
  local n=$1 f d
  printf '%starget%s  %s\nkind    %s\nfile    %s:%s\nstate   %s (%s)\nhash    %s\ncmd     %s\n' \
    "$C_1" "$C_0" "${ID[n]}" "${KIND[n]}" "${NFILE[n]}" "${NLINE[n]}" \
    "$( [ "${DIRTY[n]}" = 1 ] && echo DIRTY || echo clean)" "${REASON[n]}" "${NH[n]}" "${CMD[n]}"
  echo 'inputs:'; for f in ${INPUTS[n]}; do file_ix "$f"; printf '  %-40s %s\n' "$f" "${FHASH[FI]:0:16}"; done
  echo 'deps:'; for d in ${DEPS[n]}; do printf '  %-40s %s\n' "${ID[d]}" "$( [ "${DIRTY[d]}" = 1 ] && echo DIRTY || echo clean)"; done
}
do_test(){
  local n pass=0 fail=0
  for n in ${TESTS[@]+"${TESTS[@]}"}; do
    [ -n "${TOPIDX[n]:-}" ] || continue
    printf '%sRUN %s%s ' "$C_B" "${ID[n]}" "$C_0"
    if "$ROOT/${OUTS[n]}" ${REST[@]+"${REST[@]}"} >"$META/logs/test.log" 2>&1; then
      printf '%sPASS%s\n' "$C_G" "$C_0"; pass=$((pass+1))
    else printf '%sFAIL%s\n' "$C_R" "$C_0"; sed 's/^/    /' "$META/logs/test.log"; fail=$((fail+1)); fi
  done
  say "$pass passed, $fail failed"; [ $fail = 0 ]
}
do_ninja(){
  local n d oo
  { echo "# generated by bb $BB_VERSION"; echo "ninja_required_version = 1.10"
    echo "rule cmd"; echo "  command = \$cmd"; echo "  description = \$desc"
    echo "rule cc"; echo "  command = \$cmd"; echo "  depfile = \$depfile"; echo "  deps = gcc"; echo "  description = \$desc"
    for n in "${TOPO[@]}"; do
      [ -n "${CMD[n]}" ] || continue
      local rule=cmd; [ -n "${DEPFILE[n]}" ] && rule=cc
      printf 'build %s: %s' "${OUTS[n]}" "$rule"
      for d in ${DEPS[n]}; do printf ' %s' "${OUTS[d]}"; done
      oo=; for d in ${ODEPS[n]}; do oo="$oo ${OUTS[d]}"; done
      [ -n "$oo" ] && printf ' |%s' "$oo"
      printf '\n  cmd = %s\n  desc = %s %s\n' "${CMD[n]}" "${KIND[n]}" "${OUTS[n]}"
      [ -n "${DEPFILE[n]}" ] && printf '  depfile = %s\n' "${DEPFILE[n]}"
    done
    printf 'default'; for n in "${TOPO[@]}"; do [ "${KIND[n]}" = cc_binary ] && printf ' %s' "${OUTS[n]}"; done; printf '\n'
  } >"$ROOT/build.ninja"
  say "${C_G}wrote build.ninja${C_0} — ninja -f build.ninja -j$JOBS"
}
do_clean(){ bb_rm "$ROOT/$OUTDIR" "$ROOT/.bb/state" "$ROOT/.bb/dep" "$ROOT/.bb/stamp" "$ROOT/.bb/hashcache"; say "${C_G}cleaned${C_0}"; }
do_scan(){
  local f
  if [ ${#TARGETS[@]} -gt 0 ]; then for f in "${TARGETS[@]}"; do _bb_scan_file "$f"; done
  else while IFS= read -r f; do _bb_scan_file "$f"; done \
    < <(find "$ROOT" \( -name .git -o -name .bb -o -name "$OUTDIR" -o -name node_modules \) -prune -o -type f \( -name '*.sh' -o -name Build.sh -o -name bb.conf \) -print)
  fi
  scan_report
}
do_init(){
  local d f base rel; local -a srcs libs bins
  [ -f "$ROOT/bb.conf" ] || cat >"$ROOT/bb.conf" <<'EOF'
# bb.conf — plain bash 3.2, sourced before Build.sh
PROJECT_NAME=demo
CSTD=c11
CXXSTD=c++17
WARN='-Wall -Wextra'
profile debug   '-O0 -g'
profile release '-O2 -DNDEBUG'
LDLIBS='-lm'
EOF
  [ -f "$ROOT/bb.policy" ] || cat >"$ROOT/bb.policy" <<'EOF'
mode enforce
allow_dirs build .bb dist out
EOF
  while IFS= read -r d; do
    srcs=(); for f in "$d"/*.c "$d"/*.cc "$d"/*.cpp; do srcs+=("${f##*/}"); done
    [ ${#srcs[@]} -gt 0 ] || continue
    [ -f "$d/Build.sh" ] && { say "skip ${d#"$ROOT"/}/Build.sh"; continue; }
    rel_of "$d"; rel=$RELD; base=${d##*/}; libs=(); bins=()
    for f in "${srcs[@]}"; do
      if grep -qE '^[[:space:]]*(int|void)[[:space:]]+main[[:space:]]*\(' "$d/$f"; then bins+=("$f"); else libs+=("$f"); fi
    done
    { echo "# generated by bb init"
      if [ ${#libs[@]} -gt 0 ]; then printf 'cc_library %s \\\n    SOURCES %s \\\n    EXPORT_INCLUDES .\n' "$base" "${libs[*]}"; fi
      for f in ${bins[@]+"${bins[@]}"}; do
        local n=${f%.*} kind=cc_binary
        case $rel in *test*) kind=cc_test;; esac
        printf '\n%s %s \\\n    SOURCES %s' "$kind" "$n" "$f"
        [ ${#libs[@]} -gt 0 ] && printf ' \\\n    DEPS %s' "$base"
        printf '\n'
      done
    } >"$d/Build.sh"
    say "${C_G}wrote${C_0} ${d#"$ROOT"/}/Build.sh"
  done < <(find "$ROOT" \( -name .git -o -name .bb -o -name "$OUTDIR" -o -name node_modules \) -prune -o -type d -print | LC_ALL=C sort)
}
do_doctor(){
  printf 'bb        %s\nbash      %s\nroot      %s\nhash      %s\nstat      %s\njobs      %s\nprofile   %s\nmode      %s\n' \
    "$BB_VERSION" "$BASH_VERSION" "$ROOT" "${HASH_CMD[*]}" "${STAT_FMT[0]}" "$JOBS" "$PROFILE" "$MODE"
  local t; for t in "$CC" "$CXX" "$AR" find stat sort mkfifo; do
    if command -v "$t" >/dev/null 2>&1; then printf '  %sok%s      %s\n' "$C_G" "$C_0" "$t"
    else printf '  %sMISSING%s %s\n' "$C_R" "$C_0" "$t"; fi
  done
  say "self-scan:"; _bb_scan_file "$SELF"; scan_report || true
}
usage(){ cat <<EOF
${C_1}bb $BB_VERSION${C_0} — bash build (bash 3.2+)
  bb [target...]        build (default: all binaries/tests/gens)
  bb test | run T [-- args] | list | graph [--dot] | explain T
  bb scan [file...] | clean | init | ninja | doctor
opts: -j N  -p PROFILE  -C DIR  -v  -n  -k  --trace
      --mode enforce|warn|off  --policy FILE
targets: //dir:name   :name   name   //...
EOF
}

main(){
  local -a rest; rest=(); TARGETS=(); BUILD_FILES=(); REST=()
  local roots=(); local t n
  while [ $# -gt 0 ]; do
    case $1 in
      -j) JOBS=$2; shift 2 ;;
      -j*) JOBS=${1#-j}; shift ;;
      -p) PROFILE=$2; shift 2 ;;
      -C) cd "$2"; shift 2 ;;
      -v) VERBOSE=1; shift ;;
      -n) DRY=1; shift ;;
      -k) KEEP=1; shift ;;
      --trace) TRACE_ON=1; shift ;;
      --dot) GRAPH_DOT=1; shift ;;
      --mode) MODE=$2; shift 2 ;;
      --policy) POLICY_FILE=$2; shift 2 ;;
      --no-color) C_R=; C_G=; C_Y=; C_B=; C_D=; C_1=; C_0=; shift ;;
      -h|--help) usage; exit 0 ;;
      --version) echo "bb $BB_VERSION"; exit 0 ;;
      build|test|run|list|graph|explain|scan|clean|init|ninja|doctor) ACTION=$1; shift ;;
      --) shift; while [ $# -gt 0 ]; do rest+=("$1"); shift; done ;;
      -*) die "unknown option $1" ;;
      *) TARGETS+=("$1"); shift ;;
    esac
  done
  REST=(${rest[@]+"${rest[@]}"})
  case $JOBS in ''|*[!0-9]*|0) die "job count must be a positive integer" ;; esac
  case $MODE in enforce|warn|off) ;; *) die "mode must be enforce, warn, or off" ;; esac
  init_rules
  find_root
  cd "$ROOT"
  META="$ROOT/.bb"
  mkdir -p "$META/state" "$META/dep" "$META/logs" "$META/status" "$META/stamp"
  [ -n "$POLICY_FILE" ] || POLICY_FILE="$ROOT/bb.policy"
  policy_load "$POLICY_FILE"
  if [ -f "$ROOT/bb.conf" ]; then
    if [ "$DO_SCAN" = 1 ] && [ "$MODE" != off ]; then _bb_scan_file "$ROOT/bb.conf"; scan_report || exit 2; fi
    . "$ROOT/bb.conf"
  fi
  local pfn="PF_$PROFILE"; [ -n "${!pfn-}" ] || die "unknown profile '$PROFILE'"
  load_cache
  case $ACTION in
    scan) do_scan; exit $? ;;
    init) do_init; exit $? ;;
    clean) do_clean; exit $? ;;
    doctor) do_doctor; exit $? ;;
  esac
  while IFS= read -r f; do BUILD_FILES+=("$f"); done \
    < <(find "$ROOT" \( -name .git -o -name .bb -o -name "$OUTDIR" -o -name node_modules -o -name .venv \) -prune -o -name Build.sh -print | LC_ALL=C sort)
  if [ ${#BUILD_FILES[@]} = 0 ]; then auto_discover; else load_build_files; fi
  [ ${#ORDER[@]} -gt 0 ] || die "no targets found (try 'bb init')"
  # link order needs TOPO; compute a provisional order first
  for t in "${TARGETS[@]}"; do :; done
  if [ ${#TARGETS[@]} = 0 ] || [ "${TARGETS[0]}" = //... ] || [ "${TARGETS[0]}" = all ]; then
    for n in "${ORDER[@]}"; do case ${KIND[n]} in cc_binary|cc_test|gen|task) roots+=("$n");; esac; done
  else
    for t in "${TARGETS[@]}"; do resolve_dep "" "$t"; [ -n "$DEP" ] && roots+=("$DEP") || die "no such target: $t"; done
  fi
  resolve_all_deps
  topo_sort ${roots[@]+"${roots[@]}"}
  prepare
  hash_inputs
  hash_nodes
  build_children
  case $ACTION in
    build) execute; rc=$?; save_cache; write_trace; exit $rc ;;
    list) do_list ;;
    graph) if [ "$GRAPH_DOT" = 1 ]; then do_graph --dot; else do_graph; fi ;;
    explain) resolve_dep "" "${TARGETS[0]}"; do_explain "$DEP" ;;
    ninja) do_ninja ;;
    test) execute && do_test; save_cache; write_trace ;;
    run) execute && { resolve_dep "" "${TARGETS[0]}"; exec "$ROOT/${OUTS[DEP]}" ${REST[@]+"${REST[@]}"}; } ;;
  esac
  save_cache; write_trace
}
main "$@"