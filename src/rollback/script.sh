
# ===================================================================
# The same in every rollback.sh: the transaction's data is above.
#
# How it works: the plan above was made by Hostgraph from the event log.
# Every step is conditional: it runs only when the host is in the state
# the session left (or it is already done). Pass 1 checks every step as
# the steps before it would leave the host, changing nothing; with a
# conflict it stops there (exit 3) unless --skip-conflicts or --force.
# Pass 2 runs the steps: on pass 1's verdict when what the step acts on is
# as pass 1 saw it (one stat, `trusted`), else checked again first;
# originals go back through temp files in batches (`flush`). A rerun
# after an interruption finds the steps already done and goes on (no log
# of its own). Then every step that ran is checked again (verified).
#
# Speed: a program start is the cost (a few ms each, more the more
# variables the shell holds), so the plan's data are functions, not
# variables, and reads and metadata changes of many paths are done with
# one program each where that stays simple (`prefetch`, `flush`).
#
# Conventions: POSIX sh (dash, bash; `test` with string `<`); GNU coreutils
# or uutils; sed, grep; getfattr/setfattr and lsattr/chattr when present. Helper
# variables carry a per-function prefix (POSIX sh has no local variables).
# ===================================================================

set -u
set -f
umask 077
TAB=$(printf '\t')
LC_ALL=C
TZ=UTC0
export LC_ALL TZ

PENDING_DIR=/var/lib/hostgraph/pending
# Flag letters (lsattr) rollback compares and restores: secrm, unrm,
# compr, sync, immutable, append, nodump, noatime, notail, dirsync, topdir.
FLMASK=ADSTacdistu
FLMASK_NOIA=ADSTcdstu

say() { printf '%s\n' "$*"; }
warn() { printf 'rollback.sh: %s\n' "$*" >&2; }
refuse() { warn "$*"; exit 2; }
# in_list N "LIST": N is one of the numbers in LIST.
in_list() { case " $2 " in *" $1 "*) return 0 ;; esac; return 1; }
# forcing N: a forceable conflict at step N runs: --force, or an
# unattended rollback's access object (D17: ACCSTEPS).
forcing() { [ $MODE = force ] || { [ $UNATT = 1 ] && in_list "$1" "$ACCSTEPS"; }; }
# net_forcing: every network object is an access object (D17).
net_forcing() { [ $MODE = force ] || [ $UNATT = 1 ]; }
# sc_forcing KEY: so are the net.* keys.
sc_forcing() {
	[ $MODE = force ] && return 0
	[ $UNATT = 1 ] || return 1
	case $1 in net.*) return 0 ;; esac
	return 1
}
# pkg_left N: step N is in the package part an unattended run leaves
# (PKG_LEFT says why), access objects excepted.
pkg_left() { [ -n "$PKG_LEFT" ] && in_list "$1" "$PKGSTEPS" && ! in_list "$1" "$ACCSTEPS"; }
has() { command -v "$1" >/dev/null 2>&1; }
# kmod X: module X is loaded or built in, as src/net/snapshot.zig `module`.
kmod() {
	[ -d "/sys/module/$1" ] || grep -qs "/$1\.ko" "/lib/modules/$(uname -r)/modules.builtin" || [ $? != 1 ]
}
dirof() { DIR=${1%/*}; [ -n "$DIR" ] || DIR=/; }

usage() {
	say "usage: sh ${0##*/} [--dry-run] [--skip-conflicts | --force] [--no-units] [--to N|LABEL]"
	say "  undo Hostgraph transaction $SHORT ($TX)$TO_SHOW without Hostgraph"
	say "  --dry-run         check every step, change nothing"
	say "  --skip-conflicts  run every step that does not depend on a conflict"
	say "  --force           also overwrite changes made after the session where that is safe"
	say "  --no-units        stop, start, restart, enable or disable no unit (listed)"
	say "  --to N|LABEL      only back to checkpoint N (number or label): runs rollback-to-N.sh"
	say "                    next to rollback.sh"
	say "  --pending MARKER  finish an interrupted 'hostgraph rollback' (the boot unit's fallback)"
	say "  --at-boot         with --pending: as the late boot unit runs it (no unit, network or"
	say "                    kernel-parameter step; the enablement as link files; exit 6: the"
	say "                    files are back, the machine is to reboot once)"
	say "exit: 0 done, 1 error (run it again), 2 refused, 3 conflicts (nothing changed),"
	say "      4 finished with steps skipped, not verified or not fully restored"
}

# ------------------------------------------------------------ tools

tools() {
	for _t_c in stat touch sha256sum readlink mv rm chown chmod mkdir mkfifo ln cat sync timeout \
		base64 mktemp sed grep id date flock; do
		has "$_t_c" || refuse "needs $_t_c"
	done
	HAVE_XA=0
	has getfattr && has setfattr && HAVE_XA=1
	HAVE_FL=0
	has lsattr && has chattr && HAVE_FL=1
	# uutils' `sync FILE` calls sync(), which reports no error; its -f
	# (syncfs) does. GNU's `sync FILE` is an fsync.
	SYNC_F=
	case $(sync --version 2> /dev/null) in *uutils*) SYNC_F=-f ;; esac
	# Times are compared as `stat -c %y` prints them, to the nanosecond.
	# A stat that cannot print nanoseconds is never used to compare
	# times: directory times are then left alone.
	HAVE_NS=0
	_t_f=$(mktemp 2>/dev/null) || _t_f=
	if [ -n "$_t_f" ]; then
		if touch -d @1600000000.123456789 -- "$_t_f" 2>/dev/null &&
			[ "$(stat -c %y -- "$_t_f" 2>/dev/null)" = '2020-09-13 12:26:40.123456789 +0000' ]; then
			HAVE_NS=1
		fi
		rm -f -- "$_t_f"
	fi
}

tool_notes() {
	[ $HAVE_NS = 1 ] || say "note: this stat does not print nanoseconds: directory times are left alone, file times and birth times are not compared"
	[ $HAVE_XA = 1 ] || say "note: no getfattr/setfattr: extended attributes (ACLs, security labels) are neither compared nor restored"
	[ $HAVE_FL = 1 ] || say "note: no lsattr/chattr: inode flags (immutable, append-only, ...) are neither compared nor restored"
	return 0
}

# ------------------------------------------------------------ the host

# lim CMD...: a program of the system, killed after 2 minutes (as the binary's).
lim() { timeout -s KILL 120 "$@"; }

# mounts: the mounts this file names a path beneath, each asked once, all at
# once, 5 s: MOUNTS answered, SILENT did not (one per line, as "NL PATH NL";
# MMAP: all there are, "PATH|MOUNT", "/" as "": the mount the log names for its
# device, as findMount does). (Killed is 137, with uutils 124.)
# Nothing beneath a silent one is touched.
mounts() {
	MOUNTS=$NL SILENT=
	_mo=$(printf '%b' "$(cut -d ' ' -f 5 /proc/self/mountinfo | sort -u | sed 's/\\/\\0/g')")
	MMAP="$NL|/$NL" _mo_h=$NL
	while read -r _ _ _mo_d _ _mo_p _mo_r; do
		case $_mo_r in *" - btrfs "*) _mo_a=$_mo_p ;; *)
			case $_mo_h in *"$NL$_mo_d "*) ;; *) _mo_h="$_mo_h$_mo_d $_mo_p$NL" ;; esac
			_mo_a=${_mo_h#*"$NL$_mo_d "} ;;
		esac
		MMAP="$NL${_mo_p%/}|${_mo_a%%"$NL"*}$MMAP"
	done <<EOF
$(grep '^[^ ]* [^ ]* [^ ]* / ' /proc/self/mountinfo; cat /proc/self/mountinfo)
EOF
	case $MMAP in *\\*) MMAP=$(printf '%b.' "$(printf '%s' "$MMAP" | sed 's/\\/\\0/g')") MMAP=${MMAP%.} ;; esac
	# Named here with something beneath or as a whole (grep -o: the innermost).
	_mo_h=$NL$(printf '%s\n' "$_mo" | sed -n "/^.\$/d; s:\$:/:p; s:/\$:':p" | grep -ohF -f - -- "$0" | sort -u | sed "s/.\$//")$NL
	_mo=$(printf '%s\n' "$_mo" | while read -r _mo_p; do
		[ "$_mo_p" != / ] || _mo_p=
		case $_mo_p$_mo_h in /*"$NL$_mo_p$NL"* | /*"$NL$_mo_p/"* | "$NL"*) ;; *) continue ;; esac
		{ timeout -s KILL 5 stat -f -- "${_mo_p:-/}" > /dev/null 2>&1; case $? in 124 | 137) _mo_a=n ;; *) _mo_a=y ;; esac; printf '%s%s\n' $_mo_a "$_mo_p"; } &
	done)
	while read -r _mo_p; do
		case $_mo_p in y*) MOUNTS="$MOUNTS${_mo_p#y}$NL" ;; n*) SILENT="${SILENT:-$NL}${_mo_p#n}$NL" ;; esac
	done <<EOF
$_mo
EOF
}
# silent PATH: it is on one (SIL).
silent() {
	SIL=
	[ -n "$SILENT" ] || return 1
	case $1 in /*) SIL=$1 ;; *) return 1 ;; esac # (a pipe or socket of /proc/PID/fd)
	while [ -n "$SIL" ]; do
		case $SILENT in *"$NL$SIL$NL"*) STE="the filesystem at $SIL does not answer"; return 0 ;; esac
		SIL=${SIL%/*}
	done
	return 1
}
# sync_all: every filesystem the plan may have written to.
sync_all() {
	while read -r _sa; do (cd -- "$_sa/" && sync -f -- .) 2> /dev/null; done <<EOF
$MOUNTS
EOF
}

# st PATH: the object at PATH itself (a symlink is not followed); false if
# there is none. Sets S_KIND S_MODE S_UID S_GID S_SIZE S_NLINK S_INO, the
# times S_MT S_CT S_BT S_AT as `stat -c %y` prints them, and S_MNT.
st() {
	if [ -n "${PFP-}" ] && [ "$1" = "$PFP" ] && [ -n "$PFS" ]; then
		[ "$PFS" = absent ] && return 1
		st_parse "$PFS" "$1"
		return 0
	fi
	if ! silent "$1" && { [ -e "$1" ] || [ -L "$1" ]; }; then
		_st=$(stat -c "$STFMT" -- "$1" 2>/dev/null) && { st_parse "$_st" "$1"; return 0; }
	fi
	absent "$1" && return 1
	return 2
}
# absent PATH: nothing is there; false, and STE why, when that cannot be told.
absent() {
	st_errno "$1"
	case $STE in "No such file or directory" | "Not a directory") return 0 ;; esac
	STE=${STE:-"a read failed, the next one did not"}
	return 1
}

# The stat format st parses (one line per path).
STFMT='%f %u %g %s %h %i|%y|%z|%w|%x' # (no %m: uutils' stat asks every mount for it, a silent one too)

# st_parse LINE PATH: S_* from one line of `stat -c "$STFMT"` for PATH.
st_parse() {
	_sp=$1 _sp_p=${2-}
	_sp_a=${_sp%%|*}
	_sp=${_sp#*|}
	S_MT=${_sp%%|*}
	_sp=${_sp#*|}
	S_CT=${_sp%%|*}
	_sp=${_sp#*|}
	S_BT=${_sp%%|*}
	_sp=${_sp#*|}
	S_AT=${_sp#*|}
	case $_sp_p in /*) S_MNT=$_sp_p ;; *) S_MNT= ;; esac
	until case $MMAP in *"$NL$S_MNT|"*) true ;; *) false ;; esac; do S_MNT=${S_MNT%/*}; done
	S_MNT=${MMAP#*"$NL$S_MNT|"} S_MNT=${S_MNT%%"$NL"*}
	set -- $_sp_a
	_sp_m=$((0x$1))
	S_UID=$2 S_GID=$3 S_SIZE=$4 S_NLINK=$5 S_INO=$6
	S_MODE=$((_sp_m & 4095))
	case $((_sp_m & 61440)) in
	32768) S_KIND=file ;;
	16384) S_KIND=dir ;;
	40960) S_KIND=symlink ;;
	4096) S_KIND=fifo ;;
	49152) S_KIND=socket ;;
	8192) S_KIND=chr ;;
	24576) S_KIND=blk ;;
	*) S_KIND=unknown ;;
	esac
	return 0
}

# nosym PATH: no directory on the way to PATH is a symlink.
nosym() {
	silent "$1" && return 0
	_ns=${1%/*}
	while [ -n "$_ns" ]; do
		[ -L "$_ns" ] && return 1
		_ns=${_ns%/*}
	done
	return 0
}

NL='
'
# Hash of no bytes: the xattrs hash of an object without xattrs.
SHA_EMPTY=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

# Reads of the live object (content hash, xattrs, lsattr) are cached:
# `look` sets LP's stamp (LSTAMP: inode, ctime, mtime, size, mount) when
# its ctime is older than RTHR, a second before pass 1 started; any change
# after that moves the ctime past RTHR, so an equal stamp is the same
# object unchanged. Content hashes are kept per step (pass 2 reuses pass
# 1's), the rest for the last object read. Every helper that changes the
# host clears LSTAMP and PFP (mut) before it does.
mut() { LSTAMP= PFP=; }

# cslot PATH KIND: SLOT, the cache entry's name.
cslot() {
	[ -n "$LSTAMP" ] && [ "$1" = "$LP" ] || return 1
	if [ "$2" = sha ] && [ -n "${CUR-}" ]; then SLOT=CC_s${CUR}_$2; else SLOT=CC_x_$2; fi
}

# cget PATH KIND: CV, a valid cached read (an entry is "stamp NL value").
cget() {
	cslot "$1" "$2" || return 1
	eval "_cg=\${$SLOT-}"
	[ -n "$_cg" ] && [ "${_cg%%"$NL"*}" = "$LSTAMP" ] || return 1
	CV=${_cg#*"$NL"}
}

cput() {
	cslot "$1" "$2" || return 0
	eval "$SLOT=\$LSTAMP\$NL\$3"
}

# sha_of PATH: SHA, the sha256 of its content.
sha_of() {
	cget "$1" sha && { SHA=$CV; return 0; }
	if [ -n "${PFP-}" ] && [ "$1" = "$PFP" ] && [ -n "${PFH-}" ]; then SHA=$PFH; return 0; fi
	_sh=$(sha256sum < "$1" 2>/dev/null) || _sh=
	SHA=${_sh%% *}
	# A failed read says nothing about the next one.
	[ -z "$SHA" ] || cput "$1" sha "$SHA"
}

# lnk PATH: LNK, the target of symlink PATH (exact, newlines included).
lnk() {
	_l=$(readlink -n -- "$1" 2>/dev/null; printf x)
	LNK=${_l%x}
}

# xa_lines PATH: XAL, its xattrs as "name=base64" lines, sorted by name
# (byte order), one per line, no newline at the end.
xa_lines() {
	if cget "$1" xa; then XAL=$CV; return 0; fi
	if [ -n "${PFP-}" ] && [ "$1" = "$PFP" ] && [ "${PFXR-}" = 1 ]; then XAL=$PFX; return 0; fi
	_xr=$(getfattr -h -d -m - -e base64 --absolute-names -- "$1" 2>/dev/null) || _xr=
	xa_parse "$_xr"
	cput "$1" xa "$XAL"
}

# xa_parse TEXT: XAL from getfattr's lines for one file.
xa_parse() {
	_xr=$1
	XAL=
	while [ -n "$_xr" ]; do
		_xl=${_xr%%"$NL"*}
		if [ "$_xl" = "$_xr" ]; then _xr=; else _xr=${_xr#*"$NL"}; fi
		case $_xl in "#"* | "") continue ;; *=0s*) ;; *) continue ;; esac
		_xl=${_xl%%=0s*}=${_xl#*=0s}
		# Insert in order (few lines: insertion sort).
		_xs= _xd=0 _xt=$XAL
		while [ -n "$_xt" ]; do
			_xo=${_xt%%"$NL"*}
			if [ "$_xo" = "$_xt" ]; then _xt=; else _xt=${_xt#*"$NL"}; fi
			if [ $_xd = 0 ] && [ "${_xl%%=*}" \< "${_xo%%=*}" ]; then
				_xs=$_xs${_xs:+$NL}$_xl
				_xd=1
			fi
			_xs=$_xs${_xs:+$NL}$_xo
		done
		[ $_xd = 1 ] || _xs=$_xs${_xs:+$NL}$_xl
		XAL=$_xs
	done
}

# xa_list PATH SKIP: XA, xa_lines without the names in SKIP (one per line).
xa_list() {
	xa_lines "$1"
	if [ -z "$2" ]; then XA=$XAL; return 0; fi
	XA= _xa_t=$XAL
	while [ -n "$_xa_t" ]; do
		_xa_l=${_xa_t%%"$NL"*}
		if [ "$_xa_l" = "$_xa_t" ]; then _xa_t=; else _xa_t=${_xa_t#*"$NL"}; fi
		case "$NL$2$NL" in *"$NL${_xa_l%%=*}$NL"*) continue ;; esac
		XA=$XA${XA:+$NL}$_xa_l
	done
}

# xa_hash PATH: XAH, sha256 over its xattrs as Hostgraph hashes them for
# `final` (sorted by name: name, NUL, length as 4 bytes little-endian,
# value).
xa_hash() {
	xa_lines "$1"
	if [ -z "$XAL" ]; then XAH=$SHA_EMPTY; return 0; fi
	_xh=$(printf '%s\n' "$XAL" | while IFS= read -r _xh; do
		_xh_v=${_xh#*=}
		# The value's length from its base64 form.
		_xh_n=$((${#_xh_v} / 4 * 3))
		case $_xh_v in *==) _xh_n=$((_xh_n - 2)) ;; *=) _xh_n=$((_xh_n - 1)) ;; esac
		printf '%s' "${_xh%%=*}"
		printf '\000'
		printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $((_xh_n & 255)) $((_xh_n >> 8 & 255)) $((_xh_n >> 16 & 255)) $((_xh_n >> 24 & 255)))"
		printf '%s' "$_xh_v" | base64 -d
	done | sha256sum)
	XAH=${_xh%% *}
}

# la_read PATH: LA_PROJ and LA_FL (lsattr's letters field), one lsattr.
la_read() {
	if cget "$1" la; then
		_la=$CV
	elif [ -n "${PFP-}" ] && [ "$1" = "$PFP" ] && [ -n "${PFL-}" ]; then
		_la=$PFL
	else
		_la=$(lsattr -dp -- "$1" 2>/dev/null) || return 1
		cput "$1" la "$_la"
	fi
	set -- $_la
	LA_PROJ=$1 LA_FL=$2
}

# letters STR MASK: LTR, the letters of STR within MASK, in MASK's order
# (the masks are sorted, so the result is too).
letters() {
	LTR= _lt_m=$2
	while [ -n "$_lt_m" ]; do
		_lt_c=${_lt_m%"${_lt_m#?}"}
		_lt_m=${_lt_m#?}
		case $1 in *"$_lt_c"*) LTR=$LTR$_lt_c ;; esac
	done
}

# fl PATH MASK: FL, its flags as lsattr letters within MASK, sorted.
fl() {
	la_read "$1" || { FL=; return 1; }
	letters "$LA_FL" "$2"
	FL=$LTR
	return 0
}

# ia PATH: IA, its immutable (16) and append-only (32) bits.
ia() {
	IA=0
	fl "$1" ai || return 0
	case $FL in *i*) IA=$((IA | 16)) ;; esac
	case $FL in *a*) IA=$((IA | 32)) ;; esac
	return 0
}

proj() {
	la_read "$1" || { PROJ=; return 1; }
	PROJ=$LA_PROJ
}

gen() {
	_gn=$(lsattr -dv -- "$1" 2>/dev/null) || { GEN=; return 1; }
	set -- $_gn
	GEN=$1
}

# ------------------------------------------------------------ reads in groups
# Starting a program is what costs (a few ms each), so where many paths
# are read at one point (verify, the saved originals), they are read in
# groups: one stat, sha256sum, getfattr and lsattr per group of paths.
# prefetch OBJ...: the start paths of the objects, kept per object until
# pf_drop: PFS_O (st's line, or "absent"), PFH_O (content hash), PFX_O
# (xattrs, as xa_lines makes them; PFXR_O 1 if read), PFL_O (lsattr -dp).
# pf_use OBJ PATH makes them the reads of PATH (PFP) for st, sha_of,
# xa_lines and la_read.
#
# Session paths are untrusted bytes, so a group's output is never matched
# to paths by name (except getfattr's, below): stat's format has no name,
# of sha256sum's and lsattr's lines only the fields before the name are
# read. Each path gives exactly one line: paths with a newline are read
# one by one, never in a group. A group's output is used only if its
# program succeeded (a path gone meanwhile makes it fail: the lines after
# it would shift), it has one line per path and every line has the
# expected form (lines_ok); else the whole group is read one by one.
# getfattr prints nothing for a file without xattrs, so its blocks are
# matched by name, and only for names it prints as they are (printable
# ASCII, no backslash); any block left over drops the group.
prefetch() {
	_pf_all=$*
	pf_stat
	pf_sha
	[ $HAVE_XA = 1 ] && pf_xa
	[ $HAVE_FL = 1 ] && pf_la
	return 0
}

# PF_ANN: the function that gives an object's path (JST).
PF_ANN=ann

# pf_args: PFO, the objects of _pf_all whose path passes PF_TEST (a
# function of OBJ, with JST its path), and PFA, the output of PF_TEST's
# program run once over their paths (PFA_STAT its exit status).
pf_args() {
	PFO=
	set --
	for _pa_o in $_pf_all; do
		$PF_ANN "$_pa_o"
		case $JST in *"$NL"* | "") continue ;; esac
		! silent "$JST" && $PF_TEST "$_pa_o" || continue
		PFO="$PFO $_pa_o"
		set -- "$@" "$JST"
	done
	PFN=$#
	PFA_STAT= PFA=
	[ $# -gt 0 ] || return 0
	case $PF_TEST in
	pf_t_stat) PFA=$(stat -c "$STFMT" -- "$@" 2>/dev/null) ;;
	pf_t_sha | jd_t_sha) PFA=$(sha256sum -- "$@" 2>/dev/null) ;;
	pf_t_xa | jd_t_xa) PFA=$(getfattr -h -d -m - -e base64 --absolute-names -- "$@" 2>/dev/null) ;;
	pf_t_la | jd_t_la) PFA=$(lsattr -dp -- "$@" 2>/dev/null) ;;
	esac
	PFA_STAT=$?
}

pf_t_stat() {
	[ -e "$JST" ] || [ -L "$JST" ] && return 0
	eval "PFS_$1=absent"
	return 1
}
pf_t_sha() {
	[ -f "$JST" ] && [ ! -L "$JST" ] || return 1
	eval "_pt_c=\$VCC_$1"
	ob "$1"
	[ "$_pt_c" = 1 ] && [ -n "$OSHA" ]
}
pf_t_xa() {
	eval "_pt_c=\$VCC_$1"
	ob "$1"
	[ "$_pt_c" = 1 ] && [ "$OXAR" = 1 ] || return 1
	# getfattr prints the name escaped (\ooo) unless it is printable ASCII.
	case $JST in *[!\ -~]* | *\\*) return 1 ;; esac
	[ -e "$JST" ] || [ -L "$JST" ]
}
pf_t_la() {
	[ -L "$JST" ] && return 1
	[ -f "$JST" ] || [ -d "$JST" ] || return 1
	eval "_pt_c=\$VCC_$1"
	[ "$_pt_c" = 1 ]
}

# lines_ok TEXT N CHECK: TEXT is exactly N lines, each passing CHECK (a
# function of the line).
lines_ok() {
	_lo_t=$1 _lo_n=0
	while [ -n "$_lo_t" ]; do
		_lo_l=${_lo_t%%"$NL"*}
		case $_lo_t in *"$NL"*) _lo_t=${_lo_t#*"$NL"} ;; *) _lo_t= ;; esac
		$3 "$_lo_l" || return 1
		_lo_n=$((_lo_n + 1))
	done
	[ "$_lo_n" = "$2" ]
}

# The forms of the lines: st's format, "HASH  NAME" (sha256sum; "\HASH"
# when it escapes the name), "PROJECT FLAGS NAME" (lsattr -dp) or "FLAGS
# NAME" (lsattr -d).
ok_stat() {
	case $1 in *"|"*"|"*"|"*"|"*) ;; *) return 1 ;; esac
	set -- ${1%%|*}
	[ $# = 6 ] || return 1
	case $1 in "" | *[!0-9a-f]*) return 1 ;; esac
	case "$2$3$4$5$6" in *[!0-9]*) return 1 ;; esac
}
ok_sha() {
	_ok=${1#\\}
	case $_ok in *"  "*) ;; *) return 1 ;; esac
	_ok=${_ok%%" "*}
	[ ${#_ok} = 64 ] || return 1
	case $_ok in *[!0-9a-f]*) return 1 ;; esac
}
ok_lap() {
	set -- $1
	[ $# -ge 3 ] || return 1
	case $1 in "" | *[!0-9]*) return 1 ;; esac
	case $2 in "" | *[!A-Za-z-]*) return 1 ;; esac
}
ok_la() {
	set -- $1
	[ $# -ge 2 ] || return 1
	case $1 in "" | *[!A-Za-z-]*) return 1 ;; esac
}

# pf_lines VAR CHECK: line I of PFA as VAR_O for the I-th object of PFO,
# if the program succeeded and its output is one CHECK line per path.
pf_lines() {
	[ "$PFN" -gt 0 ] && [ "$PFA_STAT" = 0 ] || return 1
	lines_ok "$PFA" "$PFN" "$2" || return 1
	_pl_t=$PFA
	for _pl_o in $PFO; do
		_pl_l=${_pl_t%%"$NL"*}
		_pl_t=${_pl_t#*"$NL"}
		eval "$1_$_pl_o=\$_pl_l"
	done
}

pf_stat() { PF_TEST=pf_t_stat; pf_args; pf_lines PFS ok_stat; }

pf_sha() {
	PF_TEST=${1:-pf_t_sha}
	pf_args
	pf_lines PFH ok_sha || return 0
	# The hash: the first field ("\HASH" when the name is escaped).
	for _ph_o in $PFO; do
		eval "_ph=\$PFH_$_ph_o"
		_ph=${_ph#\\}
		eval "PFH_$_ph_o=\${_ph%% *}"
	done
}

pf_la() {
	PF_TEST=${1:-pf_t_la}
	pf_args
	pf_lines PFL ok_lap
}

# getfattr prints a block ("# file: PATH", lines, empty line) per file
# that has xattrs, in the order of its arguments.
pf_xa() {
	PF_TEST=${1:-pf_t_xa}
	pf_args
	[ "$PFN" -gt 0 ] && [ "$PFA_STAT" = 0 ] || return 0
	_px_t=$PFA$NL
	for _px_o in $PFO; do
		$PF_ANN "$_px_o"
		_px_b=
		case $_px_t in
		"# file: $JST$NL"*)
			_px_t=${_px_t#"# file: $JST$NL"}
			_px_b=${_px_t%%"$NL$NL"*}
			case $_px_t in *"$NL$NL"*) _px_t=${_px_t#*"$NL$NL"} ;; *) _px_t= ;; esac
			;;
		esac
		xa_parse "$_px_b"
		eval "PFX_$_px_o=\$XAL PFXR_$_px_o=1"
	done
	# Blocks left over: the output was not what the paths gave; drop it.
	if [ -n "${_px_t#"$NL"}" ]; then
		for _px_o in $PFO; do unset "PFX_$_px_o" "PFXR_$_px_o"; done
	fi
}

# pf_use OBJ PATH: the reads prefetched for OBJ are PATH's.
pf_use() {
	PFP=$2
	eval "PFS=\${PFS_$1-} PFH=\${PFH_$1-} PFX=\${PFX_$1-} PFXR=\${PFXR_$1-} PFL=\${PFL_$1-}"
}

pf_drop() {
	for _pd in "$@"; do unset "PFS_$_pd" "PFH_$_pd" "PFX_$_pd" "PFXR_$_pd" "PFL_$_pd"; done
	PFP=
}

# ------------------------------------------------------------ the plan's view

# res PATH N: PATH as the steps before step N that run would leave it
# (pass 1); while acting, the host itself. R=live (RP the live path),
# absent, or virt (RO: the object a step put there).
res() {
	R=live
	RP=$1
	[ "$OVERLAY" = 1 ] || return 0
	# Only the earlier steps whose overlay can change a path step N looks
	# up (RL_N, most recent first; the generator follows the renames).
	i_$2
	_rl=$JRL
	for _r in $_rl; do
		eval "_r_v=\$V_$_r"
		case $_r_v in ready | forced) ov_$_r ;; esac
		[ "$R" = live ] || return 0
	done
	return 0
}

# look PATH N: L=absent, virt (LO) or live (LP and S_*). False, with a
# conflict verdict, when a directory on the path is a symlink now.
look() {
	res "$1" "$2"
	case $R in
	absent) L=absent; TRUST=0; return 0 ;;
	virt) L=virt; LO=$RO; TRUST=0; return 0 ;;
	esac
	[ "$RP" = "$1" ] || TRUST=0
	LP=$RP
	LSTAMP=
	if ! nosym "$LP"; then
		conflict_ "a directory on the path is now a symlink" 0
		return 1
	fi
	_lk=0
	st "$LP" || _lk=$?
	if [ $_lk = 2 ]; then
		conflict_ "cannot examine ($STE)" 0
		[ -z "$SIL" ] || V=failed WHY=$STE
		return 1
	elif [ $_lk = 0 ]; then
		L=live
		if [ $HAVE_NS = 1 ] && [ -n "$RTHR" ] && [ "$S_CT" \< "$RTHR" ]; then
			LSTAMP="$S_INO|$S_CT|$S_MT|$S_SIZE|$S_MNT"
		fi
	else
		L=absent
	fi
	[ "$OVERLAY" = 1 ] && seen "$1"
	return 0
}

# seen PATH: pass 1 looked at live PATH. Its verdict stands in pass 2
# (TRUST stays 1) only if every look saw the live host, unchanged for a
# second or more (LSTAMP); PST and FST keep what was at P and F.
seen() {
	if [ "$L" = live ]; then
		_sn=$LSTAMP
		[ -n "$_sn" ] || TRUST=0
	else
		_sn=absent
	fi
	[ "$1" = "$P" ] && PST=$_sn
	[ -n "$F" ] && [ "$1" = "$F" ] && FST=$_sn
	return 0
}

ob() { o_$1; }

# holds OBJ: L is object OBJ (its identity: inode, birth time, mount
# point): the copy this rollback put back (W_OBJ), or the recorded object
# (an original with several names put back anew at one is still itself
# at the others).
holds() {
	case $L in
	virt) [ "$LO" = "$1" ]; return ;;
	live) ;;
	*) return 1 ;;
	esac
	# W_OBJ: every copy of OBJ this run put back, one per line, the newest
	# last. Older ones only with a birth time: a copy a later step removed
	# may have its inode number reused.
	eval "_h=\${W_$1-}"
	if [ -n "$_h" ]; then
		[ "${_h##*"$NL"}" = "$S_INO|$S_BT|$S_MNT" ] && return 0
		if [ $HAVE_NS = 1 ] && [ "$S_BT" != - ]; then
			case "$NL$_h$NL" in *"$NL$S_INO|$S_BT|$S_MNT$NL"*) return 0 ;; esac
		fi
	fi
	orig_id "$1"
}

# orig_id OBJ: the live object (S_*, LP) is OBJ's recorded identity.
orig_id() {
	ob "$1"
	same_id
}

# same_id: the live object (S_*, LP) is IINO IMNT IBT IGEN.
same_id() {
	[ -n "$IINO" ] || return 1
	[ "$S_INO" = "$IINO" ] && [ "$S_MNT" = "$IMNT" ] || return 1
	if [ -n "$IBT" ] && [ $HAVE_NS = 1 ]; then [ "$S_BT" = "$IBT" ] || return 1; fi
	if [ -n "$IGEN" ] && [ $HAVE_FL = 1 ]; then
		gen "$LP"
		[ "$GEN" = "$IGEN" ] || return 1
	fi
	return 0
}

# learn PATH OBJ: OBJ is now the new object at PATH.
learn() {
	st "$1" || return 0
	add_copy "$2"
}

# add_copy OBJ: the live object (S_*) is a copy of OBJ put back by this run.
add_copy() {
	eval "W_$1=\${W_$1:+\$W_$1\$NL}\$S_INO'|'\$S_BT'|'\$S_MNT"
}

# differs MTIME MASK: true (WHY says what) if the live object (S_*, LP)
# differs from the expected state E_*. MTIME 1: compare the mtime too.
# MASK: the flag letters compared.
differs() {
	WHY=
	[ "$E_KIND" = "$S_KIND" ] || { WHY=type; return 0; }
	if [ "$S_KIND" != symlink ] && [ -n "$E_MODE" ] && [ "$E_MODE" != "$S_MODE" ]; then WHY=mode; return 0; fi
	if [ -n "$E_UID" ] && [ "$E_UID" != "$S_UID" ]; then WHY=owner; return 0; fi
	if [ -n "$E_GID" ] && [ "$E_GID" != "$S_GID" ]; then WHY=group; return 0; fi
	if [ -n "$E_SHA" ]; then
		sha_of "$LP"
		[ "$SHA" = "$E_SHA" ] || { WHY=content; return 0; }
	elif [ "$S_KIND" = file ] && [ -n "$E_SIZE" ] && [ "$E_SIZE" != "$S_SIZE" ]; then
		WHY=size
		return 0
	fi
	if [ -n "$E_LINK" ]; then
		lnk "$LP"
		[ "$LNK" = "$E_LINK" ] || { WHY="link target"; return 0; }
	fi
	if [ $HAVE_XA = 1 ]; then
		if [ "$E_XAR" = 1 ]; then
			xa_list "$LP" "$E_XAU"
			[ "$XA" = "$E_XA" ] || { WHY=xattrs; return 0; }
		fi
		if [ -n "$E_XAH" ]; then
			xa_hash "$LP"
			[ "$XAH" = "$E_XAH" ] || { WHY=xattrs; return 0; }
		fi
	fi
	if [ $HAVE_FL = 1 ]; then
		if [ "$E_FLR" = 1 ]; then
			fl "$LP" "$2" || { WHY=flags; return 0; }
			letters "$E_FL" "$2"
			[ "$FL" = "$LTR" ] || { WHY=flags; return 0; }
		fi
		if [ -n "$E_PROJ" ]; then
			proj "$LP"
			[ "$PROJ" = "$E_PROJ" ] || { WHY="project id"; return 0; }
		fi
	fi
	if [ "$1" = 1 ] && [ -n "$E_MTS" ] && [ $HAVE_NS = 1 ] && [ "$S_MT" != "$E_MTS" ]; then WHY=mtime; return 0; fi
	return 1
}

# orig_differs OBJ: true (WHY) if L is not OBJ's original state.
orig_differs() {
	case $L in
	absent) WHY=missing; return 0 ;;
	virt) [ "$LO" = "$1" ] && return 1; WHY="another object"; return 0 ;;
	esac
	ob "$1"
	[ "$OR" = 1 ] || { WHY="original not recorded"; return 0; }
	E_KIND=$OK E_MODE=$OMODE E_UID=$OUID E_GID=$OGID E_SHA=$OSHA E_SIZE=$OSIZE E_LINK=$OLINK
	E_XAR=$OXAR E_XA=$OXA E_XAU=$OXAU E_XAH= E_FLR=$OFLR E_FL=$OFL E_PROJ=$OPROJ E_MTS=$OMTS
	_od_mt=1
	[ "$S_KIND" = dir ] && _od_mt=0
	if [ "$STRICT" = 1 ]; then _od_m=$FLMASK; else _od_m=$OFLM; fi
	differs $_od_mt "$_od_m" && return 0
	# A directory's mtime: the earliest record (its entries may have
	# changed before its own state was saved).
	if [ "$S_KIND" = dir ] && [ -n "$OTMTS" ] && [ $HAVE_NS = 1 ] && [ "$S_MT" != "$OTMTS" ]; then
		WHY=mtime
		return 0
	fi
	return 1
}

# final_differs OBJ: true (WHY) if live L (holding OBJ) is not as the
# session left it.
final_differs() {
	[ "$L" = live ] || return 1
	ob "$1"
	# The state an earlier rollback of the session left (OREF) comes first:
	# end_state says what the session left, not what was made of it since.
	_fd_r=
	[ "$OREF" = session ] && [ -n "$OKY" ] && eval "_fd_r=\${EV_$OKY-}"
	case $_fd_r in
	s\|* | l\|*)
		_fd_s=$IFS
		IFS='|'
		set -- $_fd_r
		IFS=$_fd_s
		E_KIND=$2 E_MODE=$3 E_UID=$4 E_GID=$5 E_SIZE=$6 E_LINK= E_MTS=$7
		E_XAR=0 E_XA= E_XAU= E_XAH=${8-} E_FLR=1 E_FL=${9-} E_PROJ=${10-} E_SHA=${11-}
		[ "$E_FL" = - ] && E_FLR=0 E_FL=
		;;
	c\|*)
		_fd_w=${_fd_r#c|} _fd_c=${_fd_r##*|}
		case ${_fd_w%%|*} in
		left) WHY="changed after the session's command had ended, by nothing it left running" ;;
		end) WHY="changed after the session's end ($END_WHY)" ;;
		running) WHY="a process of the session that could not be stopped may still change it" ;;
		*) WHY="changed after the session's last recorded event, cannot tell by whom; --force if it was the session" ;;
		esac
		WHY="$WHY (ctime ${_fd_c%.*} UTC)"
		return 0
		;;
	m) WHY="not found where the session left it when its end was judged"; return 0 ;;
	u\|*) WHY="not judged: it could not be read (${_fd_r#u|}), so what the session left is not known"; return 0 ;;
	*)
		if [ "$FS" = 1 ]; then
			E_KIND=$FK E_MODE=$FMODE E_UID=$FUID E_GID=$FGID E_SHA=$FSHA E_SIZE=$FSIZE E_LINK=$FLINK
			E_XAR=0 E_XA= E_XAU= E_XAH=$FXAH E_FLR=$FFLR E_FL=$FFL E_PROJ=$FPROJ E_MTS=$FMTS
		else
			if [ -n "$FNR" ]; then
				WHY="not judged: it could not be read when the session ended ($FNR), so what the session left is not known"
				return 0
			fi
			[ "$HAS_FINAL" = 1 ] && return 1
			# A dry run stops nothing: what a process of the session may
			# still write counts as the session's, as after the stop.
			[ $SS_DONE = 2 ] && return 1
			if [ $HAVE_NS = 0 ]; then
				WHY="changed after the session? (cannot tell: this stat does not print nanoseconds; --force if not)"
			else
				WHY="not judged: its identity is not in the session's log"
			fi
			return 0
		fi
		;;
	esac
	# Not a directory's mtime: earlier steps change entries.
	_fd_mt=1
	[ "$S_KIND" = dir ] && _fd_mt=0
	differs $_fd_mt "$FFLM"
}

# changed_after WHAT: the reason, with the ctime of the live object.
changed_after() {
	# The verdicts of end_state carry the ctime they were judged by.
	case $1 in *" (ctime "* | "not found "* | "not judged"* | *"(cannot tell: this stat"*) printf '%s' "$1"; return ;; esac
	case $1 in
	"changed "*) printf '%s (ctime %s UTC)' "$1" "${S_CT%.*}" ;;
	*) printf '%s changed after the session (ctime %s UTC)' "$1" "${S_CT%.*}" ;;
	esac
}

# ------------------------------------------------------------ checks

done_() { V=done; WHY=$1; }
ready_() { V=ready; WHY=; }
# conflict_ WHY FC: FC 1: --force overrides it; 2: it does not, but runs
# the step once the conflict that WHY names is forced; 0: neither.
conflict_() { V=conflict; WHY=$1; FC=$2; }

# load N: step N's data as K P F O X Y G RF (s_N sets them as J*; other
# steps' data is read the same way, through J*, right after s_J).
load() { JLC= JLN=; s_$1; LC=$JLC LKS=$JLN; K=$JK P=$JP F=$JF O=$JO X=$JX Y=$JY G=$JG RF=$JRF NM=$JNM NAT=$JNA; }

# ann OBJ: JST JSA JIB of an object (a_O).
ann() {
	JST= JSA= JIB=
	[ "$1" -lt "$NANN" ] && a_$1
	return 0
}

related() {
	[ "$1" = "$2" ] && return 0
	case $2 in "$1"/*) return 0 ;; esac
	case $1 in "$2"/*) return 0 ;; esac
	return 1
}

# blocked_by N PATH: BLK, an earlier step at, above or beneath PATH that
# does not run: what blocks step N is its leftover.
blocked_by() {
	BLK=
	# NOTRUN: every step that got conflict, skipped or failed (its V now
	# decides); empty when everything runs.
	for _bb in $NOTRUN; do
		[ "$_bb" -lt "$1" ] || continue
		[ -n "$BLK" ] && [ "$_bb" -le "$BLK" ] && continue
		eval "_bb_v=\$V_$_bb"
		s_$_bb
		_bb_p=$JP _bb_f=$JF
		case $_bb_v in conflict | skipped | failed) ;; *) continue ;; esac
		if related "$_bb_p" "$2" || { [ -n "$_bb_f" ] && related "$_bb_f" "$2"; }; then
			BLK=$_bb
		fi
	done
	[ -n "$BLK" ]
}

# notrun N: step N did not run (conflict, skipped, failed): for blocked_by.
notrun() { NOTRUN="$NOTRUN $1"; }

depends_on() {
	eval "_do_v=\$V_$1 _do_r=\${R1_$1-}"
	s_$1
	case $_do_v$_do_r in
	conflict[12]*) conflict_ "follows the conflict at $JP" 2 ;;
	conflict*) conflict_ "depends on the conflict at $JP" 0 ;;
	*) conflict_ "depends on the step not run at $JP" 0 ;;
	esac
}

# need_parent N PATH: true if PATH's directory exists in the plan's view;
# else false with a verdict.
need_parent() {
	dirof "$2"
	_np_d=$DIR
	look "$_np_d" "$1" || return 1
	case $L in
	virt) ob "$LO"; [ "$OK" = dir ] && return 0 ;;
	live) [ "$S_KIND" = dir ] && return 0 ;;
	esac
	if blocked_by "$1" "$_np_d"; then depends_on "$BLK"; else conflict_ "parent directory missing" 0; fi
	return 1
}

# later_put_holds N PATH: a later step puts its object at PATH, and that
# object is already there (an earlier run did it).
later_put_holds() {
	i_$1
	_lps=$JLP
	for _lp in $_lps; do
		s_$_lp
		_lp_k=$JK _lp_p=$JP _lp_o=$JO _lp_y=$JY
		[ "$_lp_p" = "$2" ] || continue
		case $_lp_k in
		recreate | replace | move)
			holds "$_lp_o" && return 0
			orig_differs "$_lp_o" || return 0
			;;
		exchange) [ -n "$_lp_y" ] && holds "$_lp_y" && return 0 ;;
		esac
	done
	return 1
}

# link_goes PATH: before the first change: a disable that comes before the
# file steps takes the link PATH away, so it does not keep its directory.
link_goes() {
	[ "$OVERLAY$NO_UNITS$AT_BOOT" = 100 ] && units_on || return 1
	TRUST=0 _lg_n=0
	while [ $_lg_n -lt "$NUA" ]; do
		ua_$_lg_n
		_lg_n=$((_lg_n + 1))
		[ "$UV" = disable ] && links_are "$UH" && links_gone "$UW" || continue
		case "$NL$UH" in *"$NL$1 "*) return 0 ;; esac
	done
	return 1
}

# foreign_entry PATH N: FE, an entry of directory PATH (live LP) that no
# earlier step removes or moves away.
foreign_entry() {
	_fe_d=$LP
	set +f
	for _fe in "$_fe_d"/* "$_fe_d"/.[!.]* "$_fe_d"/..?*; do
		silent "$_fe" || [ -e "$_fe" ] || [ -L "$_fe" ] || continue
		_fe_n=${_fe##*/}
		case $_fe_n in
		.hostgraph-rb-xchg-*) ;;
		.hostgraph-rb-*) continue ;; # a leftover of an interrupted rollback, removed first
		esac
		res "$1/$_fe_n" "$2"
		if [ "$R" != absent ] && ! link_goes "$1/$_fe_n"; then
			set -f
			FE=$_fe_n
			return 0
		fi
	done
	set -f
	# Objects earlier steps put beneath it.
	i_$2
	_fe_l=$JFB
	for _fe_j in $_fe_l; do
		eval "_fe_v=\$V_$_fe_j"
		s_$_fe_j
		_fe_k=$JK _fe_p=$JP
		case $_fe_v in ready | forced) ;; *) continue ;; esac
		case $_fe_k in restore | recreate | replace | move) ;; *) continue ;; esac
		case $_fe_p in "$1"/*) ;; *) continue ;; esac
		res "$_fe_p" "$2"
		if [ "$R" != absent ]; then
			FE=${_fe_p#"$1"/}
			return 0
		fi
	done
	return 1
}

chk_restore() {
	look "$P" "$1" || return 0
	if [ "$L" = absent ] && [ $MODE != force ] && [ -n "$LC" ] && blocked_by "$1" "$P" && s_$BLK && [ "$JO" = "$O" ]; then depends_on "$BLK"; return 0; fi
	if [ "$L" = absent ]; then conflict_ "missing (removed after the session)" 1; return 0; fi
	if ! holds "$O"; then
		if ! orig_differs "$O"; then
			done_ ""
		elif blocked_by "$1" "$P"; then
			# An earlier step that should have put it here did not.
			depends_on "$BLK"
		else
			conflict_ "replaced by another file after the session" 1
		fi
		return 0
	fi
	orig_differs "$O" || { done_ ""; return 0; }
	if final_differs "$O"; then conflict_ "$(changed_after "$WHY")" 1; return 0; fi
	ready_
}

# have_src N: what step N makes its name from is there: the file itself at
# another name (LKS), or the saved original (the binary's noSource).
have_src() {
	[ -n "$LKS" ] || return 0
	ob "$O"
	[ -z "$OSHA" ] || return 0
	look "$LKS" "$1" || return 1
	holds "$O" && return 0
	if blocked_by "$1" "$LKS"; then depends_on "$BLK"; return 1; fi
	conflict_ "not found at $LKS (moved or replaced after the session)" 0
	return 1
}

chk_recreate() {
	look "$P" "$1" || return 0
	[ -n "$LKS" ] && holds "$O" && { done_ ""; return 0; }
	if [ "$L" != absent ]; then
		orig_differs "$O" || { done_ ""; return 0; }
		look "$P" "$1" || return 0
		if blocked_by "$1" "$P"; then depends_on "$BLK"; return 0; fi
		conflict_ "exists (created after the session)" 1
		return 0
	fi
	need_parent "$1" "$P" || return 0
	have_src "$1" || return 0
	ready_
}

chk_replace() {
	look "$P" "$1" || return 0
	[ -n "$LKS" ] && holds "$O" && { done_ ""; return 0; }
	if holds "$X"; then
		if final_differs "$X"; then conflict_ "$(changed_after "$WHY")" 1; elif have_src "$1"; then ready_; fi
		return 0
	fi
	if [ "$L" != absent ]; then
		orig_differs "$O" || { done_ ""; return 0; }
		conflict_ "replaced by another file after the session" 1
		return 0
	fi
	need_parent "$1" "$P" || return 0
	conflict_ "missing (removed after the session)" 1
}

chk_move() {
	look "$P" "$1" || return 0
	_cm_to=$L _cm_toh=0 _cm_tox=0 _cm_xc=
	holds "$O" && _cm_toh=1
	[ -n "$X" ] && holds "$X" && _cm_tox=1
	# Over a session file: it goes, so it must be as the session left it.
	if [ $_cm_tox = 1 ] && final_differs "$X"; then _cm_xc=$(changed_after "$WHY"); fi
	look "$F" "$1" || return 0
	_cm_fromh=0
	holds "$O" && _cm_fromh=1
	# Moved back by identity, with what changed after the session: not a
	# conflict, but said (pass 1, judged before any step runs).
	# ctime first: unchanged since the session ended means nothing changed,
	# without reading the file.
	[ "$NM" = 1 ] && [ $_cm_fromh = 1 ] && [ "$OVERLAY" = 1 ] && ob "$O"
	if [ "$NM" = 1 ] && [ $_cm_fromh = 1 ] && [ "$OVERLAY" = 1 ] && [ "$FS" = 1 ] &&
		[ "$S_CT" != "$FCTS" ] && final_differs "$O"; then
		NOTE="moved back with changes made after the session: $WHY, ctime ${S_CT%.*} UTC"
		WHY=
	fi
	if [ $_cm_toh = 1 ] && [ $_cm_fromh = 0 ]; then done_ ""; return 0; fi
	if [ $_cm_fromh = 0 ]; then
		# On its way back through several steps (or out: a session object
		# moved back, then removed): the last later step that moves or
		# removes it is done, or it is back where it started (an earlier
		# run).
		if [ $_cm_toh = 0 ] && later_done "$1" "$O"; then done_ ""; return 0; fi
		if [ $_cm_toh = 0 ] && at_start "$1" "$O"; then done_ ""; return 0; fi
		conflict_ "not found at $F (moved or replaced after the session)" 0
		return 0
	fi
	if [ "$_cm_to" != absent ]; then
		if [ $_cm_tox = 1 ]; then
			if [ -n "$_cm_xc" ]; then conflict_ "$_cm_xc" 1; else ready_; fi
			return 0
		fi
		if blocked_by "$1" "$P"; then depends_on "$BLK"; return 0; fi
		conflict_ "the destination exists (created after the session)" 1
		return 0
	fi
	if ! need_parent "$1" "$P"; then
		# An intermediate directory an earlier run already moved back (and
		# OBJ with it, to its start).
		if at_start "$1" "$O"; then done_ ""; fi
		return 0
	fi
	ready_
}

# later_done N OBJ: the last step after N that moves or removes OBJ finds
# it where it puts it (or gone).
later_done() {
	i_$1
	_gl=$JLD
	[ -n "${_gl#-}" ] || return 1
	s_$_gl
	_gl_k=$JK _gl_o=$JO _gl_p=$JP
	[ "$_gl_o" = "$2" ] || return 1
	case $_gl_k in
	move | exchange)
		look "$_gl_p" "$1" || return 1
		holds "$2"
		return
		;;
	remove | unlink)
		look "$_gl_p" "$1" || return 1
		holds "$2" && return 1
		return 0
		;;
	esac
	return 1
}

# at_start N OBJ: OBJ, and every directory above it that the plan puts
# back, are where they were when the session started. A rerun finds an object
# that went back by way of a name in between (a swap, a name beside) neither
# where that step takes it from nor where it puts it. No answer for a step that puts it at another name of its own.
at_start() {
	i_$1
	[ "$JLD" != - ] || return 1
	ann "$2"
	_as_p=$JST _as_l=$JSA
	[ -n "$_as_p" ] || return 1
	is_back "$1" "$_as_p" "$2" || return 1
	# The objects put back above it (JSA, nearest first).
	for _as_o in $_as_l; do
		ann "$_as_o"
		_as_q=$JST
		is_back "$1" "$_as_q" "$_as_o" || return 1
	done
	return 0
}

# is_back N PATH OBJ: OBJ is at PATH: the object itself, or a copy of its
# original that no step of the plan knows as another object (a directory
# the session created there with the same mode is not a copy of the
# original).
is_back() {
	look "$2" "$1" || return 1
	holds "$3" && return 0
	[ "$L" = absent ] && return 1
	orig_differs "$3" && return 1
	# PATH is OBJ's start: the steps there are its JIB.
	ann "$3"
	_ib_l=$JIB
	for _ib in $_ib_l; do
		s_$_ib
		_ib_p=$JP _ib_f=$JF _ib_o=$JO _ib_x=$JX _ib_y=$JY
		[ "$_ib_p" = "$2" ] || [ "$_ib_f" = "$2" ] || continue
		if [ "$_ib_o" != "$3" ] && holds "$_ib_o"; then return 1; fi
		if [ -n "$_ib_x" ] && holds "$_ib_x"; then return 1; fi
		if [ -n "$_ib_y" ] && [ "$_ib_y" != "$3" ] && holds "$_ib_y"; then return 1; fi
	done
	return 0
}

chk_exchange() {
	look "$P" "$1" || return 0
	_cx_ao=0 _cx_ay=0
	holds "$O" && _cx_ao=1
	if [ -n "$Y" ]; then holds "$Y" && _cx_ay=1; elif [ "$L" != absent ]; then _cx_ay=1; fi
	look "$F" "$1" || return 0
	_cx_bo=0 _cx_by=0
	holds "$O" && _cx_bo=1
	if [ -n "$Y" ]; then holds "$Y" && _cx_by=1; elif [ "$L" != absent ]; then _cx_by=1; fi
	_cx_fa=0
	[ "$L" = absent ] && _cx_fa=1
	# Where the objects bound for P and F are now (the overlay, ov_N).
	eval "XS_$1=0 XA_$1=\$F XB_$1=\$P"
	if [ $_cx_ao = 1 ] && [ $_cx_by = 1 ]; then done_ ""; return 0; fi
	if [ $_cx_bo = 1 ] && [ $_cx_ay = 1 ]; then ready_; return 0; fi
	# An exchange through the temp name (no exch) that an earlier run did
	# not finish: P's object went to the temp first, then F's to P.
	xchg_temp "$1"
	look "$XT" "$1" || return 0
	_cx_ty=0
	if [ -n "$Y" ]; then holds "$Y" && _cx_ty=1; elif [ "$L" != absent ]; then _cx_ty=1; fi
	if [ $_cx_ty = 1 ]; then
		look "$P" "$1" || return 0
		if [ "$L" = absent ] && [ $_cx_bo = 1 ]; then
			eval "XS_$1=1 XA_$1=\$F XB_$1=\$XT"
			ready_
			return 0
		fi
		if [ $_cx_ao = 1 ] && [ $_cx_fa = 1 ]; then
			eval "XS_$1=2 XA_$1=\$P XB_$1=\$XT"
			ready_
			return 0
		fi
	fi
	# The other one was the session's, and a later step took it away from there.
	if [ $_cx_ao = 1 ] && [ $_cx_bo = 0 ] && [ $_cx_ty = 0 ]; then done_ ""; return 0; fi
	if [ -n "$Y" ] && at_start "$1" "$O" && at_start "$1" "$Y"; then done_ ""; return 0; fi
	if [ -e "$XT" ] || [ -L "$XT" ]; then
		conflict_ "the two names no longer hold the swapped objects; $XT is left from an interrupted run" 0
		return 0
	fi
	conflict_ "the two names no longer hold the swapped objects" 0
}

# xchg_temp N: XT, the temp name step N's exchange goes through (no exch).
xchg_temp() {
	dirof "$P"
	XT=$DIR/.hostgraph-rb-xchg-$1
}

# earlier_put_copy N: the live object (L) at step N's path is a copy of
# its object's original that an earlier step puts there: an interrupted
# run's copy (this script keeps no log of what it put back), so the
# object step N removes; learnt as this run's copy (holds).
earlier_put_copy() {
	[ "$L" = live ] || return 1
	i_$1
	[ -n "$JEP" ] || return 1
	orig_differs "$O" && return 1
	add_copy "$O"
	return 0
}

chk_remove() {
	look "$P" "$1" || return 0
	if [ "$L" = absent ]; then
		done_ ""
		# Left out by an earlier run, then a directory above it was moved
		# back: it is there still, elsewhere.
		[ "$NAT" = 0 ] || nw_$1 || :
		return 0
	fi
	if ! holds "$O" && ! earlier_put_copy "$1"; then
		# The session's object is gone from this name; what is there now
		# is never removed.
		if later_put_holds "$1" "$P"; then
			done_ ""
		elif ob "$O" && [ "$FS" = 1 ] && [ "$FOT" = 0 ] && look "$P" "$1" && ! final_differs "$O" && same_dir_as_left "$1"; then
			# Hostgraph knows the copies rollbacks of other transactions put
			# back; this script does not read them. A copy of what the
			# session left is likely one: never skipped without a word. Not
			# what the session's end already found there instead (FOT).
			conflict_ "another object, the same as the session left it (put back by another rollback?); --force removes it" 1
		else
			done_ "the session's object is gone; another one is there now (kept)"
		fi
		return 0
	fi
	if [ "$K" = unlink ]; then
		# A name goes, its content only with the last one (JUN: how many this and
		# later steps take).
		if [ "$L" != live ] || [ "$S_NLINK" -gt "$JUN" ]; then
			ready_
		elif [ "$JUL" = 1 ]; then
			conflict_ "the only name left of a file from before the session (kept)" 0
		elif orig_differs "$O" && final_differs "$O"; then
			conflict_ "$(changed_after "$WHY")" 1
		else
			ready_
		fi
		return 0
	fi
	ob "$O"
	if [ "$OK" = dir ]; then
		if foreign_entry "$P" "$1"; then
			if blocked_by "$1" "$P/$FE"; then
				depends_on "$BLK"
			else
				if outside_new "$LP/$FE" || outside_new "$P/$FE"; then
					conflict_ "directory holds $FE, made outside the session and not attributed to it (kept)" 0
				else
					conflict_ "directory holds $FE, which the session's record does not name (kept)" 0
				fi
			fi
			return 0
		fi
		ready_
		return 0
	fi
	if final_differs "$O"; then conflict_ "$(changed_after "$WHY")" 1; return 0; fi
	ready_
}
chk_unlink() { chk_remove "$@"; }

# now_at N PATH: step N's object is at PATH, where a later step takes its
# name.
now_at() {
	look "$2" "$1" || return 0
	holds "$O" || return 1
	conflict_ "at $2 now: its directory was moved back without it (look at it, and remove it if it is not wanted)" 0
	return 0
}

# same_dir_as_left N: the directory holding step N's name is the one that
# held it when the session ended (PD_N), or the session did not know it. A
# directory moved back in its place holds its own entries.
same_dir_as_left() {
	s_$1
	_sd=$JPD
	[ -n "$_sd" ] || return 0
	dirof "$P"
	look "$DIR" "$1" || return 0
	holds "$_sd"
}

chk_keep() { done_ ""; }

chk_times() {
	look "$P" "$1" || return 0
	holds "$O" || { done_ "not the directory the session changed; its times are kept"; return 0; }
	[ "$L" = live ] || { ready_; return 0; }
	ob "$O"
	[ -n "$OTMT" ] || { done_ "times not recorded"; return 0; }
	[ $HAVE_NS = 1 ] || { done_ "left alone: this stat does not print nanoseconds"; return 0; }
	[ "$S_MT" = "$OTMTS" ] && { done_ ""; return 0; }
	eval "_ct=\${T_$1-}"
	[ -n "$_ct" ] && { done_ "$_ct"; return 0; }
	ready_
}

chk_unflag() {
	look "$P" "$1" || return 0
	holds "$O" || { done_ ""; return 0; }
	[ "$L" = live ] || { done_ ""; return 0; }
	[ $HAVE_FL = 1 ] || { conflict_ "immutable or append-only: needs chattr to clear it" 0; return 0; }
	ia "$LP"
	[ $((IA & G)) = 0 ] && { done_ ""; return 0; }
	ready_
}

chk_flag() {
	look "$P" "$1" || return 0
	if ! holds "$O"; then
		if [ "$L" = live ] && ! orig_differs "$O"; then
			# A copy of the original (an earlier run put it there).
			[ $HAVE_FL = 1 ] || { done_ "not set again: no chattr"; return 0; }
			ia "$LP"
			if [ "$IA" = "$G" ]; then done_ ""; else ready_; fi
			return 0
		fi
		if blocked_by "$1" "$P"; then depends_on "$BLK"; return 0; fi
		conflict_ "not the original put back by this rollback" 0
		return 0
	fi
	[ "$L" = live ] || { ready_; return 0; }
	[ $HAVE_FL = 1 ] || { done_ "not set again: no chattr"; return 0; }
	ia "$LP"
	if [ "$IA" = "$G" ]; then done_ ""; else ready_; fi
}

check() {
	load "$1"
	CUR=$1
	V= WHY= FC=0 TRUST=1 PST= FST= NOTE=
	# An exchange's verdict also sets where its objects are (XS_N).
	[ "$K" = exchange ] && TRUST=0
	if [ -n "$RF" ]; then conflict_ "$RF" 0; return 0; fi
	# Configuration in /run after a reboot: the boot rebuilt /run.
	if [ "$BOOT_CHANGED" = 1 ] && [ -n "$RCSTEPS" ]; then
		case " $RCSTEPS " in *" $1 "*)
			V=done WHY="the reboot since the session discarded its changes in /run"
			return 0
			;;
		esac
	fi
	chk_$K "$1"
	[ "$V$MODE" = readyforce ] || [ "$V" != ready ] || { ! in_list "$1l" "$LASTSTEPS" && { ! in_list "$1n" "$LASTSTEPS" || ! look "$P" "$1" || [ "$L$S_NLINK" != live1 ]; }; } ||
		conflict_ "application data that the session moved here is at this path" 1
	[ "$V$MODE" = readyforce ] || [ "$V" != ready ] || [ -z "$LC" ] ||
		conflict_ "$LC" 1
	# Already as the rollback wants it: the original's content and
	# metadata, times aside, at a path the session left otherwise.
	[ "$V" = conflict ] || return 0
	case $K in restore | recreate | replace | move) ;; *) return 0 ;; esac
	_sc_v=$V _sc_why=$WHY _sc_fc=$FC
	if same_content "$1"; then
		V=done FC=0
		WHY="the original's content and metadata are there (written again after the session or after the rollback put it back); its times are left as they are"
		eval "SAMEC_$O=1"
	else
		V=$_sc_v WHY=$_sc_why FC=$_sc_fc
	fi
	return 0
}

# same_content N: step N's path holds its object's original content and
# metadata (times aside) and is not as the session left it (what it left
# there: restore the object, replace the one it put there; recreate,
# move: nothing or another object); a move's object is no longer at its
# source. The binary's sameContent.
same_content() {
	look "$P" "$1" || return 1
	[ "$L" = live ] || return 1
	ob "$O"
	[ "$OR" = 1 ] || return 1
	E_KIND=$OK E_MODE=$OMODE E_UID=$OUID E_GID=$OGID E_SHA=$OSHA E_SIZE=$OSIZE E_LINK=$OLINK
	E_XAR=$OXAR E_XA=$OXA E_XAU=$OXAU E_XAH= E_FLR=$OFLR E_FL=$OFL E_PROJ=$OPROJ E_MTS=
	if [ "$STRICT" = 1 ]; then _sc_m=$FLMASK; else _sc_m=$OFLM; fi
	differs 0 "$_sc_m" && return 1
	case $K in
	restore) _sc_x=$O ;;
	replace) _sc_x=$X ;;
	*) _sc_x= ;;
	esac
	if [ -n "$_sc_x" ]; then
		ob "$_sc_x"
		if [ "$FS" = 1 ]; then
			E_KIND=$FK E_MODE=$FMODE E_UID=$FUID E_GID=$FGID E_SHA=$FSHA E_SIZE=$FSIZE E_LINK=$FLINK
			E_XAR=0 E_XA= E_XAU= E_XAH=$FXAH E_FLR=$FFLR E_FL=$FFL E_PROJ=$FPROJ E_MTS=$FMTS
			differs 1 "$FFLM" || return 1
		elif holds "$_sc_x"; then
			return 1
		fi
	fi
	if [ "$K" = move ] && [ -n "$F" ]; then
		look "$F" "$1" || return 1
		holds "$O" && return 1
	fi
	return 0
}

# orig_same OBJ: live L is OBJ's original, times aside.
orig_same() {
	[ "$L" = live ] || return 1
	ob "$1"
	[ "$OR" = 1 ] || return 1
	E_KIND=$OK E_MODE=$OMODE E_UID=$OUID E_GID=$OGID E_SHA=$OSHA E_SIZE=$OSIZE E_LINK=$OLINK
	E_XAR=$OXAR E_XA=$OXA E_XAU=$OXAU E_XAH= E_FLR=$OFLR E_FL=$OFL E_PROJ=$OPROJ E_MTS=
	if [ "$STRICT" = 1 ]; then _os_m=$FLMASK; else _os_m=$OFLM; fi
	! differs 0 "$_os_m"
}

# r1 N: pass 1's record of step N (R1_N): FC TRUST PST FST WHY.
r1() {
	eval "_r1=\${R1_$1-}"
	FC=${_r1%"${_r1#?}"}
	_r1=${_r1#?}
	TRUST=${_r1%"${_r1#?}"}
	_r1=${_r1#?}
	PST=${_r1%%"$NL"*}
	_r1=${_r1#*"$NL"}
	FST=${_r1%%"$NL"*}
	WHY=${_r1#*"$NL"}
}

# trusted N: pass 1's verdict on step N still holds, as V (and WHY, FC):
# its check saw only the live host (TRUST), every step before it went as
# pass 1 decided (DEV 0), and what is at P (and F) is what pass 1 saw: the
# same inode, ctime, mtime and size, one stat. Else N is checked again.
trusted() {
	[ "$DEV" = 0 ] || return 1
	eval "_tr_v=\$V_$1"
	r1 "$1"
	[ "$TRUST" = 1 ] || return 1
	case $_tr_v in
	done | conflict) V=$_tr_v; return 0 ;;
	ready) V=ready ;;
	forced) V=conflict ;;
	*) return 1 ;;
	esac
	same_as "$P" "$PST" || return 1
	[ -z "$F" ] || same_as "$F" "$FST"
}

# same_as PATH STAMP: PATH is as pass 1 saw it (STAMP; absent). Its stat
# is reused by the step's own first look (PFP).
same_as() {
	case $2 in
	"") return 1 ;;
	absent) ! [ -e "$1" ] && ! [ -L "$1" ]; return ;;
	esac
	PFP=
	st "$1" || return 1
	[ "$S_INO|$S_CT|$S_MT|$S_SIZE|$S_MNT" = "$2" ] || return 1
	PFP=$1 PFS=$_st
}

# decide_times: before the first change, for every `times` step: T_N
# empty (its directory's times go back) or why they are kept. By the lines
# of end_state: the object's own, or against its `final` event
# (`f|REF|...`); without one, judged now, for good.
decide_times() {
	for _dt in $TIMES_STEPS; do
		load "$_dt"
		_dt_e=$JE _dt_v= _dt_t= _dt_why=
		ob "$O"
		if [ -n "$OKY" ]; then
			[ "$OREF" = session ] && eval "_dt_v=\${EV_$OKY-}"
			eval "_dt_t=\${ET_${OKY}_$ORV-}"
		fi
		if [ $HAVE_NS = 0 ]; then
			_dt_why="left alone: this stat does not print nanoseconds"
		elif [ -n "$_dt_v" ]; then
			case $_dt_v in
			c\|*) S_CT=${_dt_v##*|}; _dt_why=$(changed_after "changed after the session; its times are kept") ;;
			m) _dt_why="not found where the session left it; its times are kept" ;;
			u\|*) _dt_why="not judged: it could not be read (${_dt_v#u|}); its times are kept" ;;
			esac
		elif [ -n "$_dt_t" ]; then
			case $_dt_t in
			kept\|*) S_CT=${_dt_t#kept|}; _dt_why=$(changed_after "changed after the session; its times are kept") ;;
			esac
		elif [ "$FS" = 0 ] && [ "$HAS_FINAL" = 1 ]; then
			_dt_why="its state at session end is not recorded; its times are kept"
		elif [ "$FS" = 0 ]; then
			[ $SS_DONE = 2 ] || _dt_why="not found where the session left it; its times are kept"
		elif [ -z "$_dt_e" ] || ! nosym "$_dt_e" || ! st "$_dt_e"; then
			_dt_why="not found where the session left it; its times are kept"
		else
			L=live LP=$_dt_e
			if ! holds "$O"; then
				_dt_why="not the directory the session changed; its times are kept"
			else
				ob "$O"
				if [ "$S_MT" != "$FMTS" ] || [ "$S_CT" != "$FCTS" ]; then
					_dt_why=$(changed_after "changed after the session; its times are kept")
					[ -n "$OKY" ] && ES_NEW="${ES_NEW}O|$OKEY|f|$OREF|kept|$S_CT|.$NL"
				elif [ -n "$OKY" ]; then
					ES_NEW="${ES_NEW}O|$OKEY|f|$OREF|ok|.$NL"
				fi
			fi
		fi
		eval "T_$_dt=\$_dt_why"
	done
	es_append
}

# pending_kept: --pending, after the binary was interrupted. The binary
# records the times of each directory before its first entry change to
# it (parent_before in its log) and puts them back at its end (endTimes);
# a directory it already changed shows the binary's change now, so this
# run's keep_dir would keep the wrong times. So each directory of the
# plan's steps that the log records (same device and inode, its first
# record) is kept now with the logged times. Not the paths of times steps
# that run: the plan sets their times (the binary may have run the step,
# which this run then finds done).
pending_kept() {
	[ $HAVE_NS = 1 ] && pending_rtx && [ -f "$RTX_DIR/events.jsonl" ] || return 0
	_pk_r=$(sed -n 's/"\(to_\)\{0,1\}parent_before":{"id":{"dev":"\([0-9]*\):\([0-9]*\)","ino":\([0-9]*\),[^{}]*},"atime":"\([0-9][0-9.]*\)","mtime":"\([0-9][0-9.]*\)"/\
@K \2 \3 \4 \5 \6\
/gp' "$RTX_DIR/events.jsonl" | sed -n 's/^@K //p') || return 0
	[ -n "$_pk_r" ] || return 0
	while read -r _pk_ma _pk_mi _pk_i _pk_a _pk_m; do
		# st_dev as stat %d prints it (the kernel's new_encode_dev).
		_pk_d=$(((_pk_mi & 255) | (_pk_ma << 8) | ((_pk_mi >> 8) << 20)))
		eval "_pk_v=\${PK_${_pk_d}_$_pk_i-}"
		[ -n "$_pk_v" ] || eval "PK_${_pk_d}_$_pk_i=\"\$_pk_a \$_pk_m\""
	done <<EOF
$_pk_r
EOF
	_pk_t=$NL
	for _pk_s in $TIMES_STEPS; do
		eval "_pk_w=\$T_$_pk_s"
		[ -n "$_pk_w" ] && continue
		s_$_pk_s
		_pk_t=$_pk_t$JP$NL
	done
	_pk_c=0
	while [ "$_pk_c" -lt "$NTD" ]; do
		eval "_pk_p=\$TD_$_pk_c"
		_pk_c=$((_pk_c + 1))
		pk_seed "$_pk_p"
	done
	_pk_c=0
	while [ "$_pk_c" -lt "$NSTEPS" ]; do
		s_$_pk_c
		_pk_c=$((_pk_c + 1))
		[ -n "$JF" ] || continue
		dirof "$JF"
		pk_seed "$DIR"
	done
}

# pk_seed DIR: DIR kept with the times the binary's log recorded for it.
pk_seed() {
	case $_pk_t in *"$NL$1$NL"*) return 0 ;; esac
	! silent "$1" && nosym "$1" || return 0
	_ps=$(stat -c '%d %i' -- "$1" 2>/dev/null) || return 0
	set -- "$1" $_ps
	[ $# = 3 ] || return 0
	eval "_ps_v=\${PK_$2_$3-}"
	[ -n "$_ps_v" ] || return 0
	st "$1" || return 0
	[ "$S_INO" = "$3" ] || return 0
	eval "_kd_l=\${KX_$S_INO-}"
	for _kd in $_kd_l; do
		eval "_kd_m=\$KD_$_kd"
		[ "$_kd_m" = "$S_MNT" ] && return 0
	done
	_ps_a=${_ps_v% *} _ps_m=${_ps_v#* }
	eval "KP_$KN=\$1 KI_$KN=\$S_INO KD_$KN=\$S_MNT KM_$KN=@\$_ps_m KA_$KN=@\$_ps_a KX_$S_INO=\"\$_kd_l $KN\""
	KN=$((KN + 1))
}

# progress WHAT N: with --pending (the boot unit; console), "WHAT N/M"
# every 5 seconds or so (the clock is read every 50 steps).
progress() {
	[ -n "$PENDING" ] || return 0
	[ $(($2 % 50)) = 0 ] || return 0
	_pg_t=$(date +%s)
	if [ -z "$PROG_NEXT" ]; then
		PROG_NEXT=$((_pg_t + 5))
	elif [ "$_pg_t" -ge "$PROG_NEXT" ]; then
		PROG_NEXT=$((_pg_t + 5))
		say "$1 $(($2 + 1))/$NSTEPS"
	fi
}

# ------------------------------------------------------------ the session's end
# end_state in the session's directory (docs/rollback.md -> The session's
# end): what is known about the session's end, one file per session,
# whoever found it out (the supervisor, the binary, this script). Lines,
# appended, never changed; an object's first line stands:
#   E|CASE|RT_NS|BT_NS|BOOT|.    the session's end E
#   O|KEY|s|...|.  O|KEY|l|...|. what the session left (l: changed after
#                                its last event on it)
#   O|KEY|c|WHY|CTIME|.          not the session's change
#   O|KEY|m|.                    not found where the session left it
#   O|KEY|f|REF|ok|.  O|KEY|f|REF|kept|CTIME|.  a directory's times
# A line without its last field was cut by a crash and says nothing.
# es_read: EV_KEY (the line after the key), ET_KEY_REF, ES_E; KEY and REF
# as in a variable's name (OKY, ORV).
ES_FILE= ES_E= ES_NEW=
es_read() {
	ES_FILE=$ETX/end_state
	[ -e "$ES_FILE" ] || return 0
	_er_t=$(sed -n '/|\.$/{s/|\.$//;p;}
/^v=/p' "$ES_FILE" 2>/dev/null) || refuse "$ES_FILE cannot be read: what the session left, which every step is judged by; nothing was changed"
	_er_b=$(printf '%s\n' "$_er_t" | grep -Ev '^v=1$|^E\|(stopped|boot|last_event)\|[0-9]+\|[0-9]+\|[^|]*$|^O\|[^|]+\|([sl]\|[a-z]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[-0-9:. +]+\|[0-9a-f]*\|[A-Za-z-]*\|[0-9]*\|[0-9a-f]*|c\|[a-z]+\|[-0-9:. +]+|m|f\|[^|]+\|(ok|kept\|[-0-9:. +]+))$' | grep -v '^$')
	[ -z "$_er_b" ] || refuse "$ES_FILE cannot be read (malformed): what the session left, which every step is judged by; nothing was changed"
	ES_E=$(printf '%s\n' "$_er_t" | sed -n 's/^E|//p' | sed -n 1p)
	# KEY (and REF) as a variable's name, a blank, the rest.
	_er_t=$(printf '%s\n' "$_er_t" | sed -n -e '/^O|[^|]*|f|/{h;s/^O|\([^|]*\)|f|\([^|]*\)|.*/\1_\2/;y/: .-/____/;x;s/^O|[^|]*|f|[^|]*|//;H;x;s/\n/ /;s/^/T/;p;}' \
		-e '/^O|[^|]*|[slcm]/{h;s/^O|\([^|]*\)|.*/\1/;y/: .-/____/;x;s/^O|[^|]*|//;H;x;s/\n/ /;s/^/V/;p;}')
	while read -r _er_k _er_v; do
		[ -n "$_er_k" ] || continue
		eval "[ -n \"\${E$_er_k-}\" ] || E$_er_k=\$_er_v"
	done <<EOF
$(printf '%s\n' "$_er_t" | sed 's/^\([TV]\)/\1_/')
EOF
}

# es_append: ES_NEW, the lines this run found out, into end_state: under
# flock on it (the supervisor and the binary append too), durable when
# this returns. Not written: this script does not start.
es_append() {
	[ -n "$ES_NEW" ] || return 0
	if [ $DRY = 0 ]; then
		if ! (
			flock 9 || exit 1
			if [ ! -s "$ES_FILE" ]; then echo v=1 >&9 || exit 1
			elif [ -n "$(tail -c 1 "$ES_FILE")" ]; then echo >&9 || exit 1; fi
			printf '%s' "$ES_NEW" >&9
		) 9>> "$ES_FILE" 2>/dev/null || ! syncp "$ES_FILE" || ! syncp "$ETX"; then
			warn "cannot write $ES_FILE: what the session left, which every step is judged by, is not durable; not started, nothing was changed"
			exit 1
		fi
	fi
	ES_NEW=
}

# state_lock: one rollback at a time per state dir, the binary's lock,
# held (fd 8) until this script ends. The boot unit's run waits for it.
state_lock() {
	[ $DRY = 0 ] || return 0
	_sl_f=$ETX/../../rollback.lock
	(: 8>> "$_sl_f") 2>/dev/null || (: > "$ETX/../../reserve") 2>/dev/null
	(: 8>> "$_sl_f") 2>/dev/null || refuse "cannot open $_sl_f; nothing was changed"
	exec 8>> "$_sl_f"
	flock -n 8 && return 0
	[ -n "$PENDING" ] || refuse "another rollback is running on this host; nothing was changed"
	say "another rollback is running on this host: waiting for it"
	flock 8
}

# hg_cmd: the binary's command that continues this rollback: its state dir
# and its target (another target is refused).
hg_cmd() {
	printf 'hostgraph rollback'
	[ "$STATE_DIR" = /var/lib/hostgraph ] || printf ' --state-dir %s' "$STATE_DIR"
	printf ' %s%s' "$SHORT" "${TO_N:+ --to $TO_N}"
}

# acted DIR: the log of that rollback holds an action.
acted() { grep '}$' "$1/events.jsonl" 2>/dev/null | grep -Evq '"argv": ?\["stop"'; }

# record_lost: this script goes on with a rollback that changed something
# (its log holds an action: any event but the stop of the session's
# processes), and the session's end is not recorded: what it changed cannot
# be told from a change after the session: refused. So is what any rollback
# of the session by v0.1.0-alpha.1 did (only it wrote `dir_times`; one that
# its rollback.sh finished has no log of it).
record_lost() {
	_rl_d=$( (set +f && grep -lE "\"rolls_back\": ?\"$TX\"" "$ETX"/../*/meta.json 2>/dev/null) | while IFS= read -r _rl_m; do
		_rl_x=${_rl_m%/*}
		grep -q '"dir_times"' "$_rl_m" || continue
		if [ -e "$_rl_x/completed" ] || unreadable "$_rl_x/events.jsonl" || acted "$_rl_x"; then echo "$_rl_x"; fi
	done | tail -n 1)
	if [ -z "$_rl_d" ]; then
		[ "$HAS_FINAL" = 0 ] && [ -n "$RTX_DIR" ] && [ -z "$ES_E" ] || return 0
		unreadable "$RTX_DIR/events.jsonl" || acted "$RTX_DIR" || return 0
		_rl_d=$RTX_DIR
	fi
	unreadable "$_rl_d/events.jsonl" &&
		refuse "$_rl_d/events.jsonl cannot be read: whether this rollback changed something is not known, and it has no record of the session's end state ($ES_FILE); nothing was changed"
	_rl_v=$(sed -n 's/.*"supervisor": *{[^}]*"version": *"\([^"]*\)".*/\1/p' "$_rl_d/meta.json")
	refuse "rollback ${_rl_d##*/} of $SHORT, started by hostgraph ${_rl_v:-?}, changed something and has no record of the session's end state ($ES_FILE): this script cannot tell its changes from later ones; nothing was changed. Finish it with hostgraph ${_rl_v:-of the version that started it}: '$(hg_cmd) --dry-run' shows what is left, '$(hg_cmd) --force' finishes it"
}

# The session's processes: in its cgroup, or in one it made beneath.
ss_procs() { grep -rhs --include=cgroup.procs . "$SS_CG"; }
ss_has() { grep -qxE "0::/hostgraph/$TX(/.*)?" "/proc/$1/cgroup" 2>/dev/null; } # PID

# stop_session: what the session left running goes first. What the stop
# cannot change is judged before it (judge before), as the binary does.
# Then SIGTERM to every process in its cgroup
# (membership read again right before each signal), cgroup.kill after
# 10 s. The instant the cgroup is empty is E. It does not empty: this
# script does not start. (Only a crashed session can have any: the
# supervisor of another waits for them.)
ss_empty() { # TENTHS: wait until the cgroup is empty (or gone)
	_sw_n=$1
	while [ -f "$SS_CG/cgroup.events" ] && ! grep -qx 'populated 0' "$SS_CG/cgroup.events" 2>/dev/null; do
		[ "$_sw_n" -gt 0 ] || return 1
		_sw_n=$((_sw_n - 1))
		sleep 0.1
	done
}
# SS_DONE: 1 stopped; 2 a dry run that found some to stop (3: with the
# session's end on record, so what is left is judged all the same).
SS_CG= SS_DONE=0
stop_session() {
	[ "$HAS_FINAL" = 0 ] || return 0
	SS_CG=/sys/fs/cgroup/hostgraph/$TX
	ss_empty 0 && return 0
	ss_has $$ &&
		refuse "this shell is a process of the session, which is stopped first: run this from another login; nothing was changed"
	_ss_l= _ss_n=0
	for _ss_p in $(ss_procs); do
		_ss_l="$_ss_l $_ss_p ($(cat "/proc/$_ss_p/comm" 2>/dev/null))"
		_ss_n=$((_ss_n + 1))
	done
	if [ $DRY = 1 ]; then
		say "the session's supervisor died; still in its cgroup, stopped first by a run:$_ss_l; judged below as if they were stopped now"
		SS_DONE=2
		judge before
		# An end on record stands: judged by it, as after the stop.
		[ -z "$ES_E" ] || SS_DONE=3
		return 0
	fi
	# dpkg or apt running outside the session refuses the rollback: before
	# anything is stopped. Unattended: only the package part is left.
	if [ "$PKG_DB" = 1 ] && [ $UNATT = 0 ] && dpkg_busy &&
		! ss_has "${DB_PID:-0}"; then
		refuse "dpkg or apt is running ($DB_BUSY is locked); roll back when it is done; nothing was stopped or changed"
	fi
	judge before
	say "the session's supervisor died; still in its cgroup, stopped first (SIGTERM, cgroup.kill after 10 s):$_ss_l"
	for _ss_p in $(ss_procs); do
		ss_has "$_ss_p" && kill -TERM "$_ss_p" 2>/dev/null
	done
	if ! ss_empty 100; then
		say "  not empty after 10 s: cgroup.kill"
		echo 1 2>/dev/null > "$SS_CG/cgroup.kill"
		ss_empty 50 || {
			warn "the session's processes could not be stopped:$(for _ss_p in $(ss_procs); do printf ' %s (%s)' "$_ss_p" "$(cat "/proc/$_ss_p/comm" 2>/dev/null)"; done): they may still change what this would put back; not started, nothing was changed"
			exit 1
		}
	fi
	# Past the ctime window and /proc/uptime's 10 ms: what a process wrote
	# on SIGTERM is before E.
	sleep 0.1
	SS_DONE=1
}

# session_end: the session's end E (docs/rollback.md -> The session's
# end), for a session without `final` events, in the binary's order: as
# end_state has it; the instant stop_session emptied the cgroup (case
# stopped); in a later boot than the session's, this boot's start (case
# boot), unless a rollback judged the session before and recorded none
# (its file removed since: by the last event); else the session's last event.
# Recorded before anything is judged by it. CT_THR: a ctime from there on
# is a change after E (less the ctime window, moved back by a clock step:
# the error falls on the side of a conflict).
END_WHY=? JW_END=last
ns_stat() {
	_ns_s=$(($1 / 1000000000)) _ns_n=$(($1 % 1000000000))
	printf '%s.%09d +0000' "$(date -u -d "@$_ns_s" '+%Y-%m-%d %H:%M:%S')" "$_ns_n"
}
# boot_before: unattended, or the journal says that the session's boot was
# the one before this one. Else E is the session's last event: what was
# changed in the boots between is a conflict.
boot_before() {
	[ "$UNATT$AT_BOOT" = 00 ] || return 0
	journalctl -b -1 -n 1 -o export --output-fields=_BOOT_ID --no-pager 2>/dev/null |
		grep -aqx "_BOOT_ID=$(printf %s "$S_BOOT" | tr -d -)"
}

judged_before() {
	(set +f && grep -lE "\"rolls_back\": ?\"$TX\"" "$ETX"/../*/meta.json 2>/dev/null) | while IFS= read -r _jb_m; do
		grep -Eq '"planned": ?false' "$_jb_m" || echo y
	done | grep -q y
}
# se_thr RT BT BOOT: SE_THR, that instant on this boot's clock, less a
# clock step back since. /proc/uptime has 10 ms: a difference within
# 20 ms is no step.
se_thr() {
	if [ "$3" = "$_m_boot" ]; then
		_st_d=$((SE_OFF - ($1 - $2)))
		[ $_st_d -lt -20000000 ] || _st_d=0
		SE_THR=$(($1 + _st_d))
	else
		SE_THR=$1
		[ "$1" -lt "$SE_OFF" ] || SE_THR=$SE_OFF
	fi
}
# clocks: this boot's REALTIME less BOOTTIME (SE_OFF), and L's instant.
SE_OFF= LEFT_THR=
clocks() {
	SE_NOW=$(date +%s%N) SE_BT=$(cut -d' ' -f1 /proc/uptime | tr -d .)
	[ -z "$SE_BT" ] || SE_BT=${SE_BT}0000000
	# Under a second: "0.58". A leading zero makes a number octal.
	while case $SE_BT in 0?*) ;; *) false ;; esac; do SE_BT=${SE_BT#0}; done
	case $SE_NOW:$SE_BT in :* | *: | *[!0-9]*:* | *:*[!0-9]*) SE_NOW= ;; esac
	if [ -z "$SE_NOW" ]; then
		[ "$HAS_FINAL" = 1 ] || HAVE_NS=0
		return 0
	fi
	SE_OFF=$((SE_NOW - SE_BT))
	if [ -n "$LEFT_RT" ]; then
		se_thr "$LEFT_RT" "$LEFT_BT" "$LEFT_BOOT"
		LEFT_THR=$(ns_stat $SE_THR)
	fi
}
session_end() {
	[ "$HAS_FINAL" = 0 ] && [ $HAVE_NS = 1 ] || return 0
	if [ -z "$ES_E" ]; then
		clocks
		[ $HAVE_NS = 1 ] || return 0
		if [ $SS_DONE != 0 ]; then
			ES_E="stopped|$SE_NOW|$SE_BT|$_m_boot"
		elif [ "$BOOT_CHANGED" = 1 ] && [ -n "$_m_boot" ] && ! judged_before && boot_before; then
			ES_E="boot|$SE_OFF|0|$_m_boot"
		elif [ "$BOOT_CHANGED" = 1 ]; then
			ES_E="last_event|$LAST_NS|0|$S_BOOT"
		else
			_se_bt=0
			[ "$LAST_NS" -gt "$SE_OFF" ] && _se_bt=$((LAST_NS - SE_OFF))
			ES_E="last_event|$LAST_NS|$_se_bt|$_m_boot"
		fi
		ES_NEW="E|$ES_E|.$NL"
		es_append
	elif [ -z "$SE_OFF" ]; then
		clocks
		[ $HAVE_NS = 1 ] || return 0
	fi
	_se_s=$IFS
	IFS='|'
	set -- $ES_E
	IFS=$_se_s
	se_thr "$2" "$3" "${4-}"
	JW_END=end
	case $1 in
	stopped) END_WHY="$(ns_stat $SE_THR): a rollback emptied the session's cgroup" ;;
	boot) END_WHY="$(ns_stat $SE_THR): the session's boot is over: the start of the first later boot a rollback ran in" ;;
	*) JW_END=last ;;
	esac
	# /proc/uptime has 10 ms: 10 ms more towards a conflict.
	[ $JW_END = last ] || SE_THR=$((SE_THR - 10000000))
	CT_THR=$(ns_stat $((SE_THR - CT_WIN_NS)))
	[ $JW_END = last ] ||
		say "the session did not end cleanly (no final events): its end is $END_WHY; changes after it are conflicts"
}

# judge before | after: the verdict of every object of the session's log
# that has none, all at once and not only those of this plan, into
# end_state: the rule and the binary's code are in docs/rollback.md -> The
# session's end and src/rollback/endstate.zig (Judge). j_N: the object's
# identity (IINO IMNT IBT IGEN; JKY its key, JKV as in a variable's name),
# where the session left it (JQ) or, a last rename logged but never done,
# before that (JA); JR 1 if what it left running may have changed it after
# L; JL its own last event (less than that, by the ctime window: counted
# as the session's and listed); JN 1: a class never restored, not hashed.
# before: what is left running will be stopped. Only what the stop cannot
# change gets its line: a line stands for good.
# Read in groups of 100 paths, one program each (prefetch).
judge() {
	[ "$HAS_FINAL" = 0 ] && [ $HAVE_NS = 1 ] && [ "$NJ" -gt 0 ] || return 0
	JW=$1 JHELD= JHELD_ALL= JSYNC=
	[ -n "$SE_OFF" ] || clocks
	[ $JW = after ] || [ -n "$LEFT_THR" ] || jd_held
	PF_ANN=jd_ann LSTAMP=
	_jg= _jg_n=0 _jd_i=0 JU= JU_LEFT=30
	while [ $_jd_i -lt "$NJ" ]; do
		j_$_jd_i
		eval "_jd_v=\${EV_$JKV-}"
		if [ -z "$_jd_v" ]; then
			_jg="$_jg $_jd_i" _jg_n=$((_jg_n + 1))
			[ $_jg_n -lt 100 ] || jd_group
		fi
		_jd_i=$((_jd_i + 1))
	done
	jd_group
	# Unattended a failed read is tried again, for 30 s in all.
	while [ -n "$JU" ] && [ "$UNATT" = 1 ] && [ $JU_LEFT -gt 0 ]; do
		sleep 1
		JU_LEFT=$((JU_LEFT - 1))
		_ja=$JU JU=
		for _jd_i in $_ja; do
			_jg="$_jg $_jd_i" _jg_n=$((_jg_n + 1))
			[ $_jg_n -lt 100 ] || jd_group
		done
		jd_group
	done
	# Still not read: a conflict in this run, no line (it would stand).
	# Before the stop: judged after it, if there is one (not a dry run).
	[ $JW = after ] || { [ $SS_DONE = 2 ] && [ -z "$ES_E" ]; } || JU=
	for _jo in $JU; do
		j_$_jo
		eval "EV_$JKV=\"u|\$JUE_$_jo\""
	done
	PF_ANN=ann PFP=
	es_append
}

# st_errno PATH: STE, what stat says ("" when it works).
st_errno() {
	silent "$1" && return 0
	STE=$(stat -c %i -- "$1" 2>&1 >/dev/null)
	STE=${STE##*: }
}
# jd_gone PATH, after `st` found nothing: nothing is there; false, and JUW
# why, when that cannot be told (it can be looked at now: look again).
jd_gone() {
	absent "$1" && return 0
	JUW=$STE
	return 1
}
# jd_unread WHY: object _jo could not be read; that says nothing of it.
jd_unread() {
	JU="$JU ${_jo#J}"
	eval "JUE_${_jo#J}=\$1"
}
jd_ann() { j_${1#J}; eval "JST=\${JP_$1-\$JQ}"; }
jd_t_sha() { [ "$JN" = 0 ] && [ -f "$JST" ] && [ ! -L "$JST" ] && eval "[ \$JZ_$1 -le $MAXHASH ]"; }
jd_t_xa() {
	case $JST in *[!\ -~]* | *\\*) return 1 ;; esac
	[ -e "$JST" ] || [ -L "$JST" ]
}
jd_t_la() { [ ! -L "$JST" ] && { [ -f "$JST" ] || [ -d "$JST" ]; }; }

# jd_line WHAT: the object's line, and its verdict for this run.
jd_line() {
	ES_NEW="${ES_NEW}O|$JKY|$1|.$NL"
	eval "EV_$JKV=\$1"
}

# jd_group: the objects _jg: found and theirs or not (stat), then the
# state of what is the session's.
jd_group() {
	[ -n "$_jg" ] || return 0
	_pf_all=
	for _jo in $_jg; do _pf_all="$_pf_all J$_jo"; done
	pf_stat
	_js=
	for _jo in $_jg; do
		j_$_jo
		_jf= _ju=
		for LP in "$JQ" "$JA"; do
			[ -n "$LP" ] || continue
			PFP=
			[ "$LP" = "$JQ" ] && pf_use J$_jo "$LP"
			nosym "$LP" || continue
			if ! st "$LP"; then
				jd_gone "$LP" || _ju=$JUW
				continue
			fi
			same_id || continue
			_jf=1
			break
		done
		unset "PFS_J$_jo"
		if [ -z "$_jf" ] && [ -n "$_ju" ]; then
			jd_unread "$_ju"
			continue
		fi
		if [ -z "$_jf" ]; then
			[ $JW = before ] || jd_line m
			continue
		fi
		jd_why
		if [ -n "$JWHY" ]; then
			jd_line "c|$JWHY|$S_CT"
		elif [ $JW = after ]; then
			# On disk before it is recorded (src/tx/fsmap.zig onDisk).
			case $JSYNC in *"|$S_MNT|"*) ;; *) sync -f -- "$S_MNT" 2>/dev/null || { jd_unread "$S_MNT: sync failed"; continue; }; JSYNC="$JSYNC|$S_MNT|" ;; esac
			_js="$_js J$_jo"
			_jt=s
			[ "$S_CT" \> "$JL" ] && _jt=l
			eval "JP_J$_jo=\$LP JZ_J$_jo=\$S_SIZE JB_J$_jo=\"\$_jt|\$S_KIND|\$S_MODE|\$S_UID|\$S_GID|\$S_SIZE|\$S_MT\""
		fi
	done
	_pf_all=$_js
	pf_sha jd_t_sha
	[ $HAVE_XA = 1 ] && pf_xa jd_t_xa
	[ $HAVE_FL = 1 ] && pf_la jd_t_la
	for _jo in $_js; do
		jd_ann $_jo
		LP=$JST
		pf_use $_jo "$LP"
		_jx= _jf=- _jp= _jh=
		[ $HAVE_XA = 1 ] && xa_hash "$LP" && _jx=$XAH
		if [ $HAVE_FL = 1 ] && jd_t_la && fl "$LP" "$FLMASK"; then
			_jf=$FL
			proj "$LP" && _jp=$PROJ
		fi
		if jd_t_sha $_jo; then
			sha_of "$LP"
			_jh=$SHA
			[ -n "$SHA" ] || jd_unread "$({ sha256sum < "$LP"; } 2>&1 >/dev/null | sed -n '1s/.*: //p')"
		fi
		eval "_jb=\$JB_$_jo"
		case " $JU " in
		*" ${_jo#J} "*) ;;
		*) jd_line "$_jb|$_jx|$_jf|$_jp|$_jh" ;;
		esac
		pf_drop $_jo
		unset "JP_$_jo" "JZ_$_jo" "JB_$_jo"
	done
	_jg= _jg_n=0
}

# jd_why: JWHY, why the live object's last change is not the session's
# (empty: it is, or before the stop not yet known).
jd_why() {
	JWHY= _jr=0
	if [ -n "$LEFT_THR" ]; then
		if [ "$JR" = 0 ]; then
			[ "$S_CT" \> "$LEFT_THR" ] && JWHY=left
			return 0
		fi
		_jr=1
	else
		jd_isheld && _jr=1
	fi
	if [ $JW = before ]; then
		[ $_jr = 1 ] || [ -n "$LEFT_THR" ] || ! [ "$S_CT" \> "$LAST_THR" ] || JWHY=last
		return 0
	fi
	[ "$S_CT" \< "$CT_THR" ] || JWHY=$JW_END
	return 0
}

# jd_held: JHELD, "INODE FILE" lines of what the processes in the
# session's cgroup hold open or mapped shared for writing (a session whose
# supervisor died before it recorded that). JHELD_ALL: something of them
# could not be read, not because it ended: any object may be held.
jd_held() {
	JHELD_ALL=
	for _jh_p in $(ss_procs); do
		# Every thread: one may have a table of fds of its own.
		set +f
		_jh_l=$(grep -l '^flags:[[:space:]]*[0-7]*[1-35-7]$' "/proc/$_jh_p/task"/*/fdinfo/* 2>&1)
		set -f
		while read -r _jh_f; do
			case $_jh_f in
			"") continue ;;
			/proc/*/fdinfo/*) ;;
			*": No such file or directory" | *": No such process") continue ;;
			*) JHELD_ALL=1; continue ;;
			esac
			_jh_f=${_jh_f%/fdinfo/*}/fd/${_jh_f##*/}
			[ -z "$SILENT" ] || ! silent "$(readlink -- "$_jh_f")" || continue
			[ -f "$_jh_f" ] && JHELD="$JHELD$(stat -L -c %i -- "$_jh_f" 2>/dev/null) $_jh_f$NL"
		done <<EOF
$_jh_l
EOF
		_jh_l=$(grep '^[^ ]* .w.s ' "/proc/$_jh_p/maps" 2>&1)
		while read -r _jh_r _jh_m _jh_o _jh_o _jh_i _jh_o; do
			case $_jh_m in
			"") ;;
			?w?s) JHELD="$JHELD$_jh_i /proc/$_jh_p/map_files/$_jh_r$NL" ;;
			*) case $_jh_l in *": No such file or directory" | *": No such process") ;; *) JHELD_ALL=1 ;; esac ;;
			esac
		done <<EOF
$_jh_l
EOF
		# A leader that ended has no address space; its threads' is not
		# named by map_files.
		grep -q '^State:[[:space:]]*Z' "/proc/$_jh_p/status" 2>/dev/null && [ -d "/proc/$_jh_p/task" ] &&
			[ "$(ls "/proc/$_jh_p/task" 2>/dev/null | wc -l)" -gt 1 ] && JHELD_ALL=1
	done
}
jd_isheld() {
	[ -z "$JHELD_ALL" ] || return 0
	case "$NL$JHELD" in *"$NL$S_INO "*) ;; *) return 1 ;; esac
	while read -r _ji_i _ji_f; do
		[ "$_ji_i" = "$S_INO" ] && [ "$LP" -ef "$_ji_f" ] && return 0
	done <<EOF
$JHELD
EOF
	return 1
}

# es_say: what was judged of what this plan compares, and what counts as
# the session's though it changed after its last event on it.
es_say() {
	_es_n=0 _es_c=0 _es_m=0 _es_late=
	for _es_o in $CMPOBJS; do
		ob "$_es_o"
		_es_v=
		[ -n "$OKY" ] && eval "_es_v=\${EV_$OKY-}"
		if [ -z "$_es_v" ]; then
			in_list "$_es_o" "$LATEOBJS" && _es_late="$_es_late $_es_o"
			continue
		fi
		_es_n=$((_es_n + 1))
		[ "$OREF" = session ] || continue
		case $_es_v in
		c\|*) _es_c=$((_es_c + 1)) ;;
		m) _es_m=$((_es_m + 1)) ;;
		l\|*) _es_late="$_es_late $_es_o" ;;
		esac
	done
	[ $SS_DONE != 2 ] || return 0
	[ "$HAS_FINAL" = 1 ] ||
		say "the session's end state, not recorded by the session ($ES_FILE): $_es_n object$(plural $_es_n) judged, $_es_c changed after its end, $_es_m not found where it left them"
	[ -n "$_es_late" ] || return 0
	say "counted as the session's, though changed after its last event on them (through a file it held open, or by somebody else before its end):"
	for _es_o in $_es_late; do
		ob "$_es_o"
		say "  $OEP"
	done
}

# own_rtx: run by hand, and this is the script of a rollback of $TX that
# did not finish (a pending run stopped, its marker removed): RTX_DIR, and
# this run goes on with that rollback, by its records and with the
# conflict choice it started with.
own_rtx() {
	grep -Eq '"kind": ?"rollback"' "$_m_here/meta.json" 2>/dev/null &&
		grep -Eq "\"rolls_back\": ?\"$TX\"" "$_m_here/meta.json" &&
		grep -Eq '"status": ?"(running|interrupted)"' "$_m_here/meta.json" &&
		[ ! -f "$_m_here/completed" ] || return 0
	RTX_DIR=$_m_here
	say "goes on with rollback $(cd "$_m_here" && basename "$(pwd -P)"), which did not finish"
	[ $_m_modes = 0 ] || return 0
	# Unattended stays unattended (D17), as with the binary.
	if grep -Eq '"unattended": ?\{' "$RTX_DIR/meta.json"; then
		UNATT=1 MODE=skip
		say "unattended: as the interrupted rollback started (access objects forced)"
		return 0
	fi
	if grep -Eq '"conflicts": ?"skip_conflicts"' "$RTX_DIR/meta.json"; then
		MODE=skip
	elif grep -Eq '"conflicts": ?"force"' "$RTX_DIR/meta.json"; then
		MODE=force
	fi
	[ "$MODE" = stop ] || say "conflicts: as the interrupted rollback started (--$([ "$MODE" = skip ] && echo skip-conflicts || echo force))"
}

# unreadable FILE: it is there (only ENOENT means absent) and cannot be
# read. For Hostgraph's own files.
unreadable() {
	st_errno "$1"
	[ "$STE" != "No such file or directory" ] || return 1
	! cat -- "$1" > /dev/null 2>&1
}

# pending_rtx: RTX_DIR, the rollback transaction the --pending marker names
# (a rollback of $TX), or false. Run by hand: own_rtx's.
pending_rtx() {
	[ -n "$PENDING" ] || { [ -n "$RTX_DIR" ]; return; }
	_pr_r=$(sed -n 's/^rollback=//p' "$PENDING")
	_pr_s=$(sed -n 's/^state_dir=//p' "$PENDING")
	RTX_DIR=$_pr_s/tx/$_pr_r
	case $_pr_r in
	"" | */* | . | .. | "$TX") RTX_DIR= ;;
	esac
	[ -n "$RTX_DIR" ] || return 1
	# A meta.json that is there and cannot be read: the marker's word.
	unreadable "$RTX_DIR/meta.json" && return 0
	[ -f "$RTX_DIR/meta.json" ] &&
		grep -Eq '"kind": ?"rollback"' "$RTX_DIR/meta.json" &&
		grep -Eq "\"rolls_back\": ?\"$TX\"" "$RTX_DIR/meta.json"
}

# ------------------------------------------------------------ actions
# Each returns 0 (done), 1 (error: stop; ACT_ERR) or 2 (skip; ACT_ERR).

not_restored() { NOTREST="$NOTREST  $1  ($2)
"; }

# blob SHA: BLOB, the saved original, checked against its hash. A
# package file from a kept .deb (OEXT, D24): ext_blob.
blob() {
	[ -n "$OEXT" ] && { ext_blob "$1"; return; }
	BLOB=$UNDO/${1%"${1#??}"}/$1
	[ -f "$BLOB" ] || { ACT_ERR="saved original is missing"; return 2; }
	# Hashed once per run (BV_<sha> 1; blobs_check hashes them in groups).
	eval "_bv=\${BV_$1-}"
	if [ "$_bv" != 1 ]; then
		sha_of "$BLOB"
		[ "$SHA" = "$1" ] || { ACT_ERR="saved original is corrupted (hash mismatch); nothing written"; return 2; }
		eval "BV_$1=1"
	fi
	return 0
}

# ext_blob SHA: BLOB, a package file's content from the member of a kept
# .deb (D24), staged once per .deb (ext_stage) in the session's
# members/<sha256>. 2: cannot be done (the material is missing or wrong;
# the path untouched); 1: a failed step (an error the machine returned to
# our own calls: the read of the .deb, the staging).
ext_blob() {
	ACT_ERR="not put back from the package archive: no member recorded"
	[ -n "$1" ] || return 2
	BLOB=$ETX/members/$1
	if [ ! -f "$BLOB" ]; then
		ext_stage "$OEXT"
		eval "_eb_f=\${EX_FAIL_$1-} _eb_w=\${EX_WHY_$1-}"
		[ -n "$_eb_w" ] && ACT_ERR=$_eb_w
		[ "$_eb_f" = 1 ] && return 1
		[ -z "$_eb_w" ] && [ -f "$BLOB" ] || {
			[ -n "$_eb_w" ] || ACT_ERR="not put back from the package archive: the kept .deb is damaged (member missing or not a regular file)"
			return 2
		}
	fi
	eval "_bv=\${BV_$1-}"
	if [ "$_bv" != 1 ]; then
		_eb_h=$(sha256sum < "$BLOB" 2>/dev/null) || { ACT_ERR="reading $BLOB failed"; return 1; }
		[ "${_eb_h%% *}" = "$1" ] || { ACT_ERR="not put back from the package archive: the staged member's sha256 differs from the record"; return 2; }
		eval "BV_$1=1"
	fi
	return 0
}

# ext_report: package files this run put back from kept .debs (D24): not
# an exception, listed apart.
ext_report() {
	[ "$NEXT" -gt 0 ] || return 0
	_er_h=0 _er_n=0
	while [ $_er_n -lt "$NSTEPS" ]; do
		eval "_er_v=\$V_$_er_n"
		s_$_er_n
		_er_n=$((_er_n + 1))
		case $_er_v in ran | forced) ;; *) continue ;; esac
		ob "$JO"
		[ -n "$OEXT" ] || continue
		e_$OEXT
		[ $_er_h = 1 ] || say "restored from the package archive (the original's content was not recorded; size and mtime matched the package's):"
		_er_h=1
		say "  $JP  ($EPKG $EVER)"
	done
	return 0
}

# links_report: files that had several names before the session, put
# back anew, whose names are not one inode now as before (the binary's
# linkNotes): the names that hold the file put back first, separate
# copies (a link that could not be made), names the log never mentions
# (OPN, the names before the session, > nlink now). Not an exception,
# listed apart (LN), but where the session changed the file in place: such a
# name may hold the change (JLK: the names the log knows, of a file it
# changed). The groups (JLF, JLG) are decided when this script was written.
link_notes() {
	LN= _lr_n=0
	while [ $_lr_n -lt "$NSTEPS" ]; do
		eval "_lr_v=\$V_$_lr_n"
		s_$_lr_n
		_lr_n=$((_lr_n + 1))
		[ "$JLF" = 1 ] || continue
		case $_lr_v in ran | forced | done) ;; *) continue ;; esac
		_lr_o=$JO _lr_p0=$JP _lr_g=$JLG _lr_c=$JLK
		ob "$_lr_o"
		[ "$OK" = file ] || continue
		_lr_s0=$(stat -c '%d:%i %h' -- "$_lr_p0" 2>/dev/null) || continue
		_lr_id0=${_lr_s0% *} _lr_nl=${_lr_s0#* }
		_lr_names=$_lr_p0 _lr_sep= _lr_k=1 _lr_all=$_lr_nl _lr_ids=" $_lr_id0 "
		for _lr_j in $_lr_g; do
			eval "_lr_w=\$V_$_lr_j"
			case $_lr_w in ran | forced | done) ;; *) continue ;; esac
			s_$_lr_j
			_lr_x=$(stat -c '%d:%i %h' -- "$JP" 2>/dev/null) || continue
			_lr_k=$((_lr_k + 1)) _lr_h=${_lr_x#* } _lr_x=${_lr_x% *}
			case $_lr_ids in *" $_lr_x "*) ;; *) _lr_ids="$_lr_ids$_lr_x " _lr_all=$((_lr_all + _lr_h)) ;; esac
			if [ "$_lr_x" = "$_lr_id0" ]; then _lr_names="$_lr_names, $JP"; else _lr_sep="$_lr_sep${_lr_sep:+, }$JP"; fi
		done
		[ -n "$_lr_sep" ] || [ "$_lr_nl" -lt "$OPN" ] || continue
		if [ -n "$_lr_c" ] && [ "$OPN" -gt "$_lr_all" ] && [ "$OPN" -gt "$_lr_c" ]; then
			stray "$_lr_p0"
		fi
		_lr_l="  $_lr_names: $OPN names before the session, $_lr_nl now"
		[ -z "$_lr_sep" ] || _lr_l="$_lr_l; separate copies (a hard link could not be made): $_lr_sep"
		if [ "$_lr_nl" -lt "$OPN" ] && [ "$OPN" -gt "$_lr_k" ]; then
			_lr_u=$((OPN - _lr_k))
			_lr_l="$_lr_l; $_lr_u name$(plural $_lr_u) the log never mentions: not linked, not proven"
		fi
		LN="$LN$_lr_l$NL"
	done
	return 0
}

# ext_all DEB CODE WHY: the outcome of every member wanted from DEB.
ext_all() {
	_ea_j=0
	while [ $_ea_j -lt "$NEXT" ]; do
		e_$_ea_j
		_ea_j=$((_ea_j + 1))
		[ "$EDEB" = "$1" ] && [ -n "$ESHA" ] || continue
		[ "$2" = 1 ] && eval "EX_FAIL_$ESHA=1"
		eval "EX_WHY_$ESHA=\$3"
	done
}

# ext_stage K: the members e_K's .deb holds for this plan, staged in one
# pass: the .deb's hash by our own read first, then `dpkg-deb
# --fsys-tarfile | tar -x` of exactly those members (no wildcards,
# anchored names) into a temp directory; each one with the recorded
# sha256 is synced and renamed to members/<sha256>. EX_WHY_<sha256> (and
# EX_FAIL_<sha256> 1 for a failed step) for the rest.
ext_stage() {
	e_$1
	_es_deb=$EDEB _es_sha=$EDSHA
	[ -n "$_es_deb" ] || { ext_all "$_es_deb" 2 "not put back from the package archive: no kept .deb"; return 0; }
	case " $EX_DEBS " in *" $_es_deb "*) return 0 ;; esac
	EX_DEBS="$EX_DEBS $_es_deb "
	_es_d=$ETX/$_es_deb
	[ -f "$_es_d" ] || { ext_all "$_es_deb" 2 "not put back from the package archive: the kept .deb $_es_deb is missing"; return 0; }
	_es_h=$(sha256sum < "$_es_d" 2>/dev/null) || { ext_all "$_es_deb" 1 "reading the kept .deb $_es_d failed"; return 0; }
	[ "${_es_h%% *}" = "$_es_sha" ] || { ext_all "$_es_deb" 2 "not put back from the package archive: the kept .deb is damaged ($_es_deb: its sha256 differs from the record)"; return 0; }
	has dpkg-deb || { ext_all "$_es_deb" 2 "not put back from the package archive: dpkg-deb is not installed"; return 0; }
	has tar || { ext_all "$_es_deb" 2 "not put back from the package archive: tar is not installed"; return 0; }
	mkdir -p -- "$ETX/members" 2>/dev/null && chmod 700 -- "$ETX/members" 2>/dev/null ||
		{ ext_all "$_es_deb" 1 "cannot create $ETX/members"; return 0; }
	_es_t=$ETX/members/.stage-$$
	rm -rf -- "$_es_t" "$_es_t.list" "$_es_t.err" "$_es_t.rc"
	{ mkdir -m 700 -- "$_es_t" && : > "$_es_t.list"; } 2>/dev/null || { ext_all "$_es_deb" 1 "cannot create $_es_t"; return 0; }
	_es_j=0
	while [ $_es_j -lt "$NEXT" ]; do
		e_$_es_j
		_es_j=$((_es_j + 1))
		[ "$EDEB" = "$_es_deb" ] && [ -n "$ESHA" ] || continue
		[ -f "$ETX/members/$ESHA" ] && continue
		printf '%s\000' "$EDATA" >> "$_es_t.list" || { ext_all "$_es_deb" 1 "cannot write $_es_t.list"; rm -rf -- "$_es_t" "$_es_t.list"; return 0; }
	done
	# dpkg-deb's exit status and stderr apart from tar's.
	_es_te=$( { { LC_ALL=C timeout -s KILL 600 dpkg-deb --fsys-tarfile "$_es_d" 2> "$_es_t.err"; echo $? > "$_es_t.rc"; } |
		LC_ALL=C tar -x -C "$_es_t" --no-same-owner --no-same-permissions --no-wildcards --anchored --null --verbatim-files-from -T "$_es_t.list"; } 2>&1)
	_es_rc=$(cat "$_es_t.rc" 2>/dev/null) || _es_rc=
	if [ "$_es_rc" != 0 ]; then
		_es_e=$(head -c 400 "$_es_t.err" 2>/dev/null | tr '\n' ' ')
		ext_all "$_es_deb" 2 "not put back from the package archive: dpkg-deb --fsys-tarfile failed${_es_e:+: $_es_e}"
		rm -rf -- "$_es_t" "$_es_t.list" "$_es_t.err" "$_es_t.rc"
		return 0
	fi
	# tar's other complaints than a member not in the archive: an error of
	# the machine (a write that failed).
	_es_tf=$(printf '%s\n' "$_es_te" | grep -v 'Not found in archive' | grep -v 'Exiting with failure status due to previous errors' | grep . | head -n 3 | tr '\n' ' ')
	_es_j=0
	while [ $_es_j -lt "$NEXT" ]; do
		e_$_es_j
		_es_j=$((_es_j + 1))
		[ "$EDEB" = "$_es_deb" ] && [ -n "$ESHA" ] || continue
		[ -f "$ETX/members/$ESHA" ] && continue
		_es_f=$_es_t/${EDATA#./}
		if [ -f "$_es_f" ] && [ ! -L "$_es_f" ]; then
			_es_x=$(sha256sum < "$_es_f" 2>/dev/null) || { eval "EX_FAIL_$ESHA=1 EX_WHY_$ESHA=\"reading the staged member failed\""; continue; }
			if [ "${_es_x%% *}" = "$ESHA" ]; then
				chmod 600 -- "$_es_f" 2>/dev/null && syncp "$_es_f" && mv -f -T -- "$_es_f" "$ETX/members/$ESHA" 2>/dev/null ||
					eval "EX_FAIL_$ESHA=1 EX_WHY_$ESHA=\"cannot stage \$ETX/members/\$ESHA\""
			else
				eval "EX_WHY_$ESHA=\"not put back from the package archive: the extracted bytes of \$EDATA differ from the recorded sha256\""
			fi
		elif [ -n "$_es_tf" ]; then
			eval "EX_FAIL_$ESHA=1 EX_WHY_$ESHA=\"staging from the kept .deb failed: \$_es_tf\""
		fi
	done
	syncp "$ETX/members"
	rm -rf -- "$_es_t" "$_es_t.list" "$_es_t.err" "$_es_t.rc"
	return 0
}

# blobs_check: the saved originals the steps to run copy back, hashed in
# groups of 100 (BV_<sha> 1: its content has its name's hash).
blobs_check() {
	set --
	_bk_n=0
	while [ "$_bk_n" -lt "$NSTEPS" ]; do
		eval "_bk_v=\$V_$_bk_n"
		s_$_bk_n
		_bk_n=$((_bk_n + 1))
		case $_bk_v in ready | forced) ;; *) continue ;; esac
		case $JK in restore | recreate | replace) ;; *) continue ;; esac
		ob "$JO"
		[ "$OK" = file ] && [ -n "$OSHA" ] && [ -z "$OEXT" ] || continue
		eval "_bk=\${BV_$OSHA-}"
		[ -z "$_bk" ] || continue
		eval "BV_$OSHA=0"
		_bk=$UNDO/${OSHA%"${OSHA#??}"}/$OSHA
		[ -f "$_bk" ] || continue
		set -- "$@" "$_bk"
		[ $# -lt 100 ] && continue
		blobs_hash "$@"
		set --
	done
	blobs_hash "$@"
}

# blobs_hash FILE...: BV_<sha> 1 for each whose hash is its name.
blobs_hash() {
	[ $# -gt 0 ] || return 0
	# Lines "HASH  NAME" ("\HASH  NAME" when sha256sum escapes the name).
	_bh_t=$(sha256sum -- "$@" 2>/dev/null)
	while [ -n "$_bh_t" ]; do
		_bh=${_bh_t%%"$NL"*}
		case $_bh_t in *"$NL"*) _bh_t=${_bh_t#*"$NL"} ;; *) _bh_t= ;; esac
		_bh=${_bh#\\}
		_bh_h=${_bh%% *}
		[ "$_bh_h" = "${_bh##*/}" ] || continue
		case $_bh_h in *[!0-9a-f]* | "") continue ;; esac
		eval "BV_$_bh_h=1"
	done
}

# keep_dir DIR: the directory's times before this run first changes it,
# put back after the last change (KN records: path, inode, mount, times).
keep_dir() {
	[ $HAVE_NS = 1 ] || return 0
	# KLAST: the path just kept (cleared when a directory moves, goes or
	# comes: the path may hold another one then).
	[ "$1" = "$KLAST" ] && return 0
	nosym "$1" && st "$1" || return 0
	KLAST=$1
	# Already kept: KX_<inode> lists the records with that inode.
	eval "_kd_l=\${KX_$S_INO-}"
	for _kd in $_kd_l; do
		eval "_kd_m=\$KD_$_kd"
		[ "$_kd_m" = "$S_MNT" ] && return 0
	done
	eval "KP_$KN=\$1 KI_$KN=\$S_INO KD_$KN=\$S_MNT KM_$KN=\$S_MT KA_$KN=\$S_AT KX_$S_INO=\"\$_kd_l $KN\""
	KN=$((KN + 1))
}

# rebase_kept FROM TO [swap]: kept directories moved with a rename.
rebase_kept() {
	KLAST=
	_rk=0
	while [ "$_rk" -lt "$KN" ]; do
		eval "_rk_p=\$KP_$_rk"
		case $_rk_p in
		"$1" | "$1"/*) _rk_p=$2${_rk_p#"$1"} ;;
		"$2" | "$2"/*) [ "${3-}" = swap ] && _rk_p=$1${_rk_p#"$2"} ;;
		esac
		eval "KP_$_rk=\$_rk_p"
		_rk=$((_rk + 1))
	done
}

# clear_ia PATH: clear immutable/append-only (they block every change).
clear_ia() {
	[ $HAVE_FL = 1 ] || return 0
	[ -L "$1" ] && return 0
	[ -f "$1" ] || [ -d "$1" ] || return 0
	ia "$1"
	[ "$IA" = 0 ] && return 0
	mut
	chattr -i -a -- "$1" 2>/dev/null && CLEARED=1
	return 0
}

# set_xattrs PATH OBJ [NAME]: OBJ's original xattrs on PATH (a temp that
# becomes NAME).
set_xattrs() {
	ob "$2"
	[ "$OXAR" = 1 ] || return 0
	if [ $HAVE_XA = 0 ]; then
		[ -n "$OXA" ] && not_restored "${3:-$1}" "extended attributes: no setfattr"
		return 0
	fi
	# Remove what the original did not have.
	xa_list "$1" "$OXAU"
	_sx_t=$XA
	while [ -n "$_sx_t" ]; do
		_sx=${_sx_t%%"$NL"*}
		if [ "$_sx" = "$_sx_t" ]; then _sx_t=; else _sx_t=${_sx_t#*"$NL"}; fi
		case "$NL$OXAN$NL" in *"$NL${_sx%%=*}$NL"*) continue ;; esac
		setfattr -h -x "${_sx%%=*}" -- "$1" || { ACT_ERR="remove an extended attribute of $1: failed"; return 1; }
	done
	if [ -n "$OXA" ] && ! printf '%s\n' "$OXA" | while IFS= read -r _sx; do
		setfattr -h -n "${_sx%%=*}" -v "0s${_sx#*=}" -- "$1" || exit 1
	done; then
		ACT_ERR="set an extended attribute of $1: failed"
		return 1
	fi
	return 0
}

# set_flags PATH OBJ: OBJ's flags other than immutable/append-only (those
# only through flag steps, at the end) and its project id.
set_flags() {
	ob "$2"
	case $OK in file | dir) ;; *) return 0 ;; esac
	if [ $HAVE_FL = 0 ]; then
		letters "$OFL" "$FLMASK_NOIA"
		if [ -n "$LTR" ] || { [ -n "$OPROJ" ] && [ "$OPROJ" != 0 ]; }; then
			not_restored "$1" "inode flags or project id: no chattr"
		fi
		return 0
	fi
	la_read "$1" || return 0
	if [ -n "$OPROJ" ] && [ "$LA_PROJ" != "$OPROJ" ]; then
		chattr -p "$OPROJ" -- "$1" || { ACT_ERR="set project id of $1: failed"; return 1; }
	fi
	flag_args "$LA_FL"
	[ -n "$FLARGS" ] || return 0
	chattr $FLARGS -- "$1" || { ACT_ERR="set flags of $1: failed"; return 1; }
	return 0
}

# flag_args LETTERS: FLARGS, the chattr arguments that turn flags LETTERS
# (lsattr's field) into the original's (ob), other than immutable and
# append-only; empty if nothing to change or not recorded.
flag_args() {
	FLARGS=
	[ "$OFLR" = 1 ] || return 0
	letters "$1" "$FLMASK_NOIA"
	_fa_has=$LTR
	letters "$OFL" "$FLMASK_NOIA"
	_fa_want=$LTR
	[ "$_fa_has" = "$_fa_want" ] && return 0
	_fa_l=$FLMASK_NOIA
	while [ -n "$_fa_l" ]; do
		_fa_c=${_fa_l%"${_fa_l#?}"}
		_fa_l=${_fa_l#?}
		case $_fa_want in *"$_fa_c"*) _fa_w=1 ;; *) _fa_w=0 ;; esac
		case $_fa_has in *"$_fa_c"*) _fa_h=1 ;; *) _fa_h=0 ;; esac
		[ $_fa_w = $_fa_h ] && continue
		if [ $_fa_w = 1 ]; then FLARGS="$FLARGS +$_fa_c"; else FLARGS="$FLARGS -$_fa_c"; fi
	done
}

# apply_meta PATH OBJ FLAGS [NAME]: owner, mode, xattrs, times of OBJ's
# original; then (FLAGS 1) its flags. NAME: what PATH (a temp) becomes.
apply_meta() {
	mut
	ob "$2"
	chown -h -- "$OUID:$OGID" "$1" || { ACT_ERR="chown $1: failed"; return 1; }
	if [ "$OK" != symlink ] && [ -n "$OMODE" ]; then
		octal "$OMODE"
		chmod -- "$OCT" "$1" || { ACT_ERR="chmod $1: failed"; return 1; }
	fi
	set_xattrs "$1" "$2" "${4:-$1}" || return 1
	ob "$2"
	settimes "$1" "$OAT" "$OMT" || { ACT_ERR="set times of $1: failed"; return 1; }
	if [ "$3" = 1 ]; then set_flags "$1" "$2" || return 1; fi
	return 0
}

# octal MODE: OCT, MODE as chmod takes it (0NNNN).
octal() { OCT=0$(($1 >> 9 & 7))$(($1 >> 6 & 7))$(($1 >> 3 & 7))$(($1 & 7)); }

# settimes PATH ATIME MTIME: (epoch seconds, as recorded) on PATH itself;
# an empty time is left as it is.
settimes() {
	if [ -n "$2" ] && [ "$2" = "$3" ]; then touch -h -d "@$2" -- "$1"; return; fi
	if [ -n "$2" ]; then touch -h -a -d "@$2" -- "$1" || return 1; fi
	if [ -n "$3" ]; then touch -h -m -d "@$3" -- "$1" || return 1; fi
	return 0
}

# syncp PATH...: the files' and directories' data and metadata on disk;
# 1 when the machine says they are not.
# uutils' sync (0.10) rejects names that are not UTF-8 (so does its
# mkfifo): such a path is synced from inside its directory under a plain
# name ("." for a directory itself), or else its filesystem is synced.
syncp() {
	[ $# -gt 0 ] || return 0
	sync $SYNC_F -- "$@" 2>/dev/null && return 0
	for _sy in "$@"; do
		if [ -d "$_sy" ] && [ ! -L "$_sy" ]; then
			(cd -- "$_sy" && sync $SYNC_F -- .) 2>/dev/null && continue
			return 1
		else
			(cd -- "${_sy%/*}/" && sync $SYNC_F -- "${_sy##*/}") 2>/dev/null && continue
			case ${_sy##*/} in *[!\ -~]*) (cd -- "${_sy%/*}/" && sync -f -- .) 2>/dev/null || return 1 ;; *) return 1 ;; esac
		fi
	done
	return 0
}

rm_temp() { [ -d "$1" ] && [ ! -L "$1" ] && rmdir -- "$1" 2>/dev/null || rm -f -- "$1" 2>/dev/null; }

# put_orig N PATH OBJ OVER: OBJ's original, written next to PATH under a
# temp name, staged (returns 3): the batch renames it into place (over
# what is there when OVER is 1).
put_orig() {
	mut
	LSRC= LSIB=
	# The file itself, still at another name (the plan says which); else a name the log
	# never mentions, or one put back before.
	if [ "$K" != restore ] && [ -n "$LKS" ] && nosym "$LKS" && st "$LKS"; then
		L=live LP=$LKS
		holds "$3" && LSID=$(stat -c %d:%i -- "$LKS" 2>/dev/null) && LSRC=$LKS LSIB=1
	fi
	[ "$K" = restore ] || [ -n "$LSRC" ] || link_src "$2" "$3" "$1"
	[ "$K" = restore ] || [ -n "$LSRC" ] || sib_src "$1" "$2" "$3"
	ob "$3"
	if [ "$OK" = file ] && [ -z "$LSRC" ]; then blob "$OSHA" || return; fi
	dirof "$2"
	_po_d=$DIR
	keep_dir "$_po_d"
	_po_t=$_po_d/.hostgraph-rb-$1-sh$$ _po_l=
	ob "$3"
	case $OK in
	file)
		if [ -n "$LSRC" ] && [ -z "$LSIB" ] && ln -- "$LSRC" "$_po_t" 2>/dev/null && st "$_po_t" && orig_id "$3"; then
			_po_l=1
		elif [ -n "$LSIB" ] && ln -- "$LSRC" "$_po_t" 2>/dev/null &&
			[ "$(stat -c %d:%i -- "$_po_t" 2>/dev/null)" = "$LSID" ]; then
			_po_l=1
		else
			[ -z "$LSRC" ] || { rm -f -- "$_po_t"; blob "$OSHA" || return; }
			(set -C && cat -- "$BLOB" > "$_po_t") 2>/dev/null
		fi
		;;
	symlink) ln -s -- "$OLINK" "$_po_t" ;;
	fifo) mkfifo -m 600 -- "$_po_t" 2>/dev/null || (cd -- "$_po_d/" && mkfifo -m 600 -- "${_po_t##*/}") ;;
	dir) mkdir -m 700 -- "$_po_t" ;;
	*) false ;;
	esac || { ACT_ERR="cannot create $_po_t (a $OK)"; rm_temp "$_po_t"; return 1; }
	stage "$1" "$2" "$3" "$4" "$_po_t"
	return 3
}

# link_src PATH OBJ N: LSRC, a name in PATH's directory (or that of
# another of OBJ's names in the plan, JLS of step N) other than PATH
# that holds OBJ's original inode exactly as it was before the session
# (identity, content, metadata, mtime); empty if none. Only for files
# that had other names and no immutable or append-only flag. Their put
# is then a hard link of that name, not a copy, so the names stay one
# inode (the binary reaches the file by its handle: Run.unnamed). Every candidate is the same inode,
# so which one does not matter. The plan's own links (LKS) do not need it: it
# finds a name that the log never mentions.
link_src() {
	LSRC=
	ob "$2"
	[ "$OK" = file ] && [ "$OR" = 1 ] && [ -n "$ONL" ] && [ "$ONL" -gt 1 ] && [ -n "$IINO" ] || return 0
	case $OFL in *[ia]*) return 0 ;; esac
	# PATH's directory, then those of the object's other names in the
	# plan (JLS of step N; all hold the same inode).
	s_$3
	_lk_l=$JLS _lk_p=$1 _lk_seen=
	dirof "$1"
	while :; do
		case $_lk_seen in *"
$DIR
"*) ;; *)
			_lk_seen="$_lk_seen
$DIR
"
			link_scan "$DIR" "$_lk_p" "$2"
			[ -z "$LSRC" ] || break
			;;
		esac
		[ -n "$_lk_l" ] || break
		_lk_j=${_lk_l%% *}
		case $_lk_l in *" "*) _lk_l=${_lk_l#* } ;; *) _lk_l= ;; esac
		s_$_lk_j
		dirof "$JP"
	done
	s_$3
	return 0
}

# link_scan DIR PATH OBJ: LSRC, a name in DIR other than PATH that holds
# OBJ's original inode exactly as it was (link_src).
link_scan() {
	set +f
	for _ls in "$1"/* "$1"/.[!.]* "$1"/..?*; do
		set -f
		[ "$_ls" != "$2" ] || continue
		case ${_ls##*/} in .hostgraph-rb-*) continue ;; esac
		[ -f "$_ls" ] && [ ! -L "$_ls" ] || continue
		st "$_ls" || continue
		L=live LP=$_ls
		orig_id "$3" || continue
		orig_differs "$3" && continue
		LSRC=$_ls
		break
	done
	set -f
}

# sib_src N PATH OBJ: LSRC (and LSIB 1, LSID its inode), the path an
# earlier step of OBJ put back when it holds a file exactly like OBJ's
# original (content, metadata, mtime): the put is then a hard link of
# it, in any directory, so the names of one inode before the session are
# one inode again (the binary's siblingSource). The candidates (JSB) are
# decided when this script was written: earlier steps at other
# pre-session names of a file that had several and no immutable or
# append-only flag (link refuses those). The plan says it too (LKS): this helps
# when somebody replaced that source since, and for a kept .deb's files.
sib_src() {
	LSRC= LSIB= LSID=
	s_$1
	_ss_c=$JSB
	for _ss_n in $_ss_c; do
		eval "_ss_v=\${V_$_ss_n:-}"
		case $_ss_v in ran | forced | done) ;; *) continue ;; esac
		s_$_ss_n
		[ -f "$JP" ] && [ ! -L "$JP" ] || continue
		st "$JP" || continue
		L=live LP=$JP
		orig_differs "$3" && continue
		# The inode checked: the link must be of it.
		LSID=$(stat -c %d:%i -- "$JP" 2>/dev/null) || continue
		LSRC=$JP LSIB=1
		break
	done
	s_$1
	return 0
}

# finish_one I: batch entry I on its own: the temp's metadata, its content
# synced, renamed into place, its flags, its identity learned.
finish_one() {
	q_load "$1"
	CLEARED=0
	[ -n "$_q_l" ] || apply_meta "$_q_t" "$_q_o" 0 "$_q_p" || return 1
	ob "$_q_o"
	if [ "$OK$_q_l" = file ]; then syncp "$_q_t" || { ACT_ERR="sync $_q_t: failed"; return 1; }; fi
	[ "$_q_v" = 1 ] && clear_ia "$_q_p"
	eval "QC_$1=\$CLEARED"
	q_rename || return 1
	ob "$_q_o"
	if [ "$OK" != dir ] && [ -z "$_q_l" ]; then set_flags "$_q_p" "$_q_o" || return 1; fi # directories: at the end
	learn "$_q_p" "$_q_o"
}

# in_place N PATH OBJ: OBJ's original content written into the file at
# PATH (other hard links share it, or it is a mount point).
in_place() {
	mut
	ob "$3"
	blob "$OSHA" || return
	clear_ia "$2"
	cat -- "$BLOB" > "$2" || { ACT_ERR="write $2: failed"; return 1; }
	apply_meta "$2" "$3" 1
}

act_restore() {
	look "$P" "$1" || return 1
	[ "$L" = absent ] && { put_orig "$1" "$P" "$O" 0; return; }
	ob "$O"
	_ar_k=$S_KIND _ar_n=$S_NLINK _ar_mnt=$S_MNT _ar_cd=0
	if [ "$OK" != "$S_KIND" ]; then
		_ar_cd=1
	elif [ "$S_KIND" = symlink ]; then
		lnk "$LP"
		[ "$LNK" = "$OLINK" ] || _ar_cd=1
	elif [ "$S_KIND" = file ] && [ -n "$OSHA" ]; then
		sha_of "$LP"
		[ "$SHA" = "$OSHA" ] || _ar_cd=1
	fi
	_ar_fo=0
	[ "$V" = forced ] && ! holds "$O" && _ar_fo=1
	if [ $_ar_cd = 0 ] && [ $_ar_fo = 0 ]; then
		flush
		clear_ia "$P"
		apply_meta "$P" "$O" 1
		return
	fi
	ob "$O"
	if [ "$_ar_k" = file ] && [ "$OK" = file ]; then
		# Other names share the inode (they get the content back too), or
		# a mount point (cannot be renamed over): in place.
		if { [ "$_ar_n" -gt 1 ] && [ $_ar_fo = 0 ]; } || [ "$_ar_mnt" = "$P" ]; then
			[ -n "$OEXT" ] && { ACT_ERR="not put back from the package archive: other names share the file now (a file from a .deb is never written in place)"; return 2; }
			flush
			in_place "$1" "$P" "$O"
			return
		fi
	fi
	put_orig "$1" "$P" "$O" 1
}

act_recreate() {
	look "$P" "$1" || return 1
	if [ "$L" = absent ]; then put_orig "$1" "$P" "$O" 0; else put_orig "$1" "$P" "$O" 1; fi
}
act_replace() { act_recreate "$@"; }

act_move() {
	look "$P" "$1" || return 1
	_am_over=0
	[ "$L" = absent ] || _am_over=1
	dirof "$P"
	_am_d1=$DIR
	dirof "$F"
	_am_d2=$DIR
	keep_dir "$_am_d1"
	keep_dir "$_am_d2"
	if [ $_am_over = 1 ]; then
		clear_ia "$P"
		mv -f -T -- "$F" "$P"
	else
		mv -T -- "$F" "$P"
	fi || { ACT_ERR="rename $F -> $P: failed"; return 1; }
	# Kept directories move only with a directory.
	ob "$O"
	[ "$OK" = dir ] && rebase_kept "$F" "$P"
	return 0
}

act_exchange() {
	dirof "$P"
	_ax_d1=$DIR
	dirof "$F"
	_ax_d2=$DIR
	keep_dir "$_ax_d1"
	keep_dir "$_ax_d2"
	xchg_temp "$1"
	eval "_ax_s=\${XS_$1-0}"
	if [ "$_ax_s" = 0 ] && has exch; then
		exch -- "$P" "$F" || { ACT_ERR="exchange $P <-> $F: failed"; return 1; }
	else
		# No atomic exchange in coreutils: through a temp name, the same
		# for every run, so a rerun finds an interrupted exchange (XS_N:
		# 1, the first rename done; 2, the second too).
		if [ "$_ax_s" = 0 ]; then
			mv -T -- "$P" "$XT" || { ACT_ERR="exchange $P <-> $F: failed"; return 1; }
			syncp "$_ax_d1" || { ACT_ERR="sync $_ax_d1: failed; what was at $P is at $XT (run it again)"; return 1; }
		fi
		if [ "$_ax_s" != 2 ]; then
			mv -T -- "$F" "$P" || { ACT_ERR="exchange $P <-> $F: failed; what was at $P is at $XT (run it again)"; return 1; }
			syncp "$_ax_d1" "$_ax_d2" || { ACT_ERR="sync $_ax_d1: failed; what goes to $F is at $XT (run it again)"; return 1; }
		fi
		mv -T -- "$XT" "$F" || { ACT_ERR="exchange $P <-> $F: failed; what goes to $F is at $XT (run it again)"; return 1; }
	fi
	syncp "$_ax_d1" "$_ax_d2" || { ACT_ERR="sync $_ax_d1: failed (run it again)"; return 1; }
	_ax_dir=0
	ob "$O"
	[ "$OK" = dir ] && _ax_dir=1
	if [ -z "$Y" ]; then _ax_dir=1; else ob "$Y"; [ "$OK" = dir ] && _ax_dir=1; fi
	[ $_ax_dir = 1 ] && rebase_kept "$P" "$F" swap
	return 0
}

act_remove() {
	ob "$O"
	_ae_k=$OK
	dirof "$P"
	_ae_d=$DIR
	keep_dir "$_ae_d"
	clear_ia "$P"
	if [ "$K" = remove ] && [ "$_ae_k" = dir ]; then
		rmdir -- "$P" && return 0
		# One that cannot be listed looked empty (foreign_entry): left as
		# it is, and the rest goes on.
		ls -A -- "$P" > /dev/null 2>&1 || { ACT_ERR="cannot examine (the directory cannot be listed); kept"; return 2; }
		ACT_ERR="remove $P: failed"
		return 1
	fi
	rm -f -- "$P" || { ACT_ERR="remove $P: failed"; return 1; }
}
act_unlink() { act_remove "$@"; }

act_unflag() {
	chattr -i -a -- "$P" || { ACT_ERR="clear flags of $P: failed"; return 1; }
}

act_flag() {
	_af=
	if [ $((G & 16)) != 0 ]; then _af="+i"; else _af="-i"; fi
	if [ $((G & 32)) != 0 ]; then _af="$_af +a"; else _af="$_af -a"; fi
	chattr $_af -- "$P" || { ACT_ERR="set flags of $P: failed"; return 1; }
}

act_times() {
	ob "$O"
	if ! settimes "$P" "$OTAT" "$OTMT" 2>/dev/null; then
		ACT_ERR="the directory is immutable or append-only (not planned to be cleared); its times are kept"
		return 2
	fi
}

act_keep() { return 0; }

# act N: run step N: 0 done, 1 error (ACT_ERR), 2 skip (ACT_ERR), 3
# staged (the batch finishes it). Anything but a staged original runs
# after the batch.
act() {
	load "$1"
	# R2': a change to what a boot reads; a directory's times alone are
	# not (as the binary's Log.isChange).
	case $K in times | keep) ;; *) mark_stepped ;; esac
	CUR=$1
	ACT_ERR=
	case $K in restore | recreate | replace) ;; *) flush ;; esac
	case $K in remove | move | exchange) KLAST= ;; esac
	act_$K "$1"
}

# end_times: directories whose entries this run changed and that no times
# step restored get the times they had before its first change to them;
# then directories recreated, or restored themselves, get their original
# times (and flags other than immutable/append-only), deepest first.
end_times() {
	flush
	[ "$ENDED" = 1 ] && return 0
	ENDED=1
	skip_times_init
	_et=0
	while [ "$_et" -lt "$KN" ]; do
		eval "_et_p=\$KP_$_et _et_i=\$KI_$_et _et_d=\$KD_$_et _et_m=\$KM_$_et _et_a=\$KA_$_et"
		_et=$((_et + 1))
		skip_times "$_et_p" && continue
		nosym "$_et_p" && st "$_et_p" || continue
		[ "$S_INO" = "$_et_i" ] && [ "$S_MNT" = "$_et_d" ] || continue
		[ "$S_MT" = "$_et_m" ] && continue
		touch -h -a -d "$_et_a" -- "$_et_p" 2>/dev/null && touch -h -m -d "$_et_m" -- "$_et_p" 2>/dev/null
	done
	for _et_n in $RECDIRS; do
		eval "_et_v=\$V_$_et_n"
		s_$_et_n
		_et_p=$JP _et_o=$JO
		case $JK$_et_v in *ran | *forced | rec*done | rep*done) ;; *) continue ;; esac
		ob "$_et_o"
		[ -n "$OTMT" ] || continue
		settimes "$_et_p" "$OTAT" "$OTMT" 2>/dev/null
		set_flags "$_et_p" "$_et_o" || ACT_ERR=
	done
	return 0
}

# skip_times PATH: a directory of RECDIRS or one a times step restored
# (SKT: their paths, one per line, built once by skip_times_init).
skip_times() {
	case $SKT in *"
$1
"*) return 0 ;; esac
	return 1
}

skip_times_init() {
	SKT="
"
	for _st_n in $RECDIRS; do
		eval "_st_v=\$V_$_st_n"
		s_$_st_n
		_st_p=$JP
		case $JK$_st_v in *ran | *forced | rec*done | rep*done) SKT="$SKT$_st_p
" ;; esac
	done
	for _st_n in $TIMES_STEPS; do
		eval "_st_v=\$V_$_st_n"
		s_$_st_n
		_st_p=$JP
		case $_st_v in ran | forced) SKT="$SKT$_st_p
" ;; esac
	done
}

# clean_temps: temp names an interrupted rollback left in the directories
# of the plan's steps (originals not yet renamed into place: copies).
clean_temps() {
	_ct_n=0
	while [ "$_ct_n" -lt "$NTD" ]; do
		eval "DIR=\$TD_$_ct_n"
		_ct_n=$((_ct_n + 1))
		silent "$DIR" && continue
		set +f
		for _ct in "$DIR"/.hostgraph-rb-[0-9]*; do
			set -f
			[ -e "$_ct" ] || [ -L "$_ct" ] || continue
			keep_dir "$DIR"
			rm_temp "$_ct" && say "removed $_ct (left by an interrupted rollback)"
		done
		set -f
	done
}

# ------------------------------------------------------------ batches
# Pass 2 puts originals back through temp files in batches of up to 64
# steps. put_orig writes a step's temp and stages it; flush finishes the
# batch: owners, modes, xattrs and times of all its temps with one program
# per distinct value, their flags, one sync of their contents, the
# renames, one sync of their directories, then each step's line. A staged
# step changes nothing but its temp until then, so the steps after it are
# decided as without it; only steps unrelated to every staged one share
# its batch (batch_related, as the binary's batches: docs/rollback.md),
# and a step checked again (not trusted) sees the host after the batch.
# Anything else that changes the host runs after the batch (act). A rerun
# after an interruption is the resume: temps left are removed
# (clean_temps) and their steps decided again.
QN=0 QB=0 BATCH_MAX=64 KLAST=

# stage N PATH OBJ OVER TEMP: entry QN of the batch (QS step, QP path, QO
# object, QX the object it displaces, QV over, QT temp, QW verdict, QY
# why). V and _m_y are the step's, from main.
stage() {
	eval "QS_$QN=\$1 QP_$QN=\$2 QO_$QN=\$3 QV_$QN=\$4 QT_$QN=\$5 QX_$QN=\$X QW_$QN=\$V QY_$QN=\$_m_y QL_$QN=\$_po_l QC_$QN=0"
	QN=$((QN + 1))
	[ "$QN" -lt "$BATCH_MAX" ] || flush
}

# q_load I: entry I as _q_s _q_p _q_o _q_v _q_t, _q_l (1: its temp is a link, the file
# itself: nothing is written through it, content, mode, owner, times, xattrs and flags
# are for the file's own steps).
q_load() { eval "_q_s=\$QS_$1 _q_p=\$QP_$1 _q_o=\$QO_$1 _q_v=\$QV_$1 _q_t=\$QT_$1 _q_l=\$QL_$1"; }

# batch_related: the step loaded (P F LKS O X Y) is on a path at, above or
# beneath a staged one's, or on one of the objects (LKS: a link is not made in the
# batch that moves its source's directory).
batch_related() {
	_br=0
	while [ "$_br" -lt "$QN" ]; do
		eval "_br_p=\$QP_$_br _br_o=\$QO_$_br _br_x=\$QX_$_br"
		_br=$((_br + 1))
		related "$_br_p" "$P" && return 0
		[ -n "$F" ] && related "$_br_p" "$F" && return 0
		[ -n "$LKS" ] && related "$_br_p" "$LKS" && return 0
		for _br_j in $O $X $Y; do
			[ "$_br_j" = "$_br_o" ] || [ "$_br_j" = "$_br_x" ] && return 0
		done
	done
	return 1
}

# held: the step loaded is related to one that failed or waits (HP: their paths, HO: their
# objects), by a link's source too. A directory's own mode, owner and xattrs: not by
# what is in it.
held() {
	for _h_p in $O $X $Y; do in_list "$_h_p" "$HO" && return 0; done
	ob "$O"
	for _h_p in "$P" ${F:+"$F"} ${LKS:+"$LKS"}; do
		[ "$K$OK" = restoredir ] || case $HP in *"$NL${_h_p%/}/"*) return 0 ;; esac
		while [ -n "$_h_p" ]; do
			case $HP in *"$NL$_h_p$NL"*) return 0 ;; esac
			_h_p=${_h_p%/*}
		done
	done
	return 1
}

flush() {
	[ "$QN" -gt 0 ] || return 0
	QB=$QN QN=0
	mut
	if flush_grouped; then
		_fl=0
		while [ "$_fl" -lt "$QB" ]; do
			q_load "$_fl"
			q_rename || flush_fail "$_fl"
			_fl=$((_fl + 1))
		done
		q_dirs_sync || while [ "$_fl" -gt 0 ]; do
			_fl=$((_fl - 1)) ACT_ERR="cannot sync its directory"
			flush_fail "$_fl"
		done
	else
		# A group failed: each entry on its own, in order (redoing what
		# the groups did is harmless).
		_fl=0
		while [ "$_fl" -lt "$QB" ]; do
			finish_one "$_fl" || flush_fail "$_fl"
			_fl=$((_fl + 1))
		done
	fi
	q_lines
	QB=0
}

# q_rename: the temp of the entry loaded renamed into place.
q_rename() {
	if [ "$_q_v" = 1 ]; then mv -f -T -- "$_q_t" "$_q_p"; else mv -T -- "$_q_t" "$_q_p"; fi ||
		{ ACT_ERR="rename into $_q_p: failed"; return 1; }
	ob "$_q_o"
	[ "$OK" = dir ] && KLAST=
	return 0
}

# q_lines: the lines of the batch's entries that did not fail, as done.
q_lines() {
	_ql=0
	while [ "$_ql" -lt "$QB" ]; do
		eval "_ql_s=\$QS_$_ql _ql_w=\$QW_$_ql _ql_y=\$QY_$_ql _ql_c=\$QC_$_ql"
		_ql=$((_ql + 1))
		[ "$_ql_w" != failed ] || continue
		[ "$_ql_c" = 1 ] && _ql_y="$_ql_y${_ql_y:+; }immutable/append-only cleared"
		if [ "$_ql_w" = forced ]; then
			eval "V_$_ql_s=forced"
			line "$_ql_s" forced "$_ql_y"
		else
			eval "V_$_ql_s=ran"
			line "$_ql_s" ran "$_ql_y"
		fi
		RAN=$((RAN + 1)) RANF=1
	done
}

# flush_fail I: entry I failed (ACT_ERR): left out, the others go on.
flush_fail() {
	eval "[ \"\$QW_$1\" != failed ]" || return 0
	q_load "$1"
	rm_temp "$_q_t"
	eval "QW_$1=failed"
	step_failed "$_q_s"
}

# step_failed N: step N failed (ACT_ERR): like a skipped one, but the run
# ends with exit 1.
step_failed() {
	eval "V_$1=failed"
	notrun "$1"
	s_$1
	HP="$HP$JP$NL${JF:+$JF$NL}" HO="$HO $JO $JX $JY"
	FAILED=$((FAILED + 1)) DEV=1
	line "$1" failed "${ACT_ERR:-error}"
}

# q_exec FIELD VALUE CMD...: CMD run once with the temps of the entries
# whose Q<FIELD>_I is VALUE appended (none: not run).
q_exec() {
	_qe_f=$1 _qe_v=$2
	shift 2
	_qe_c=$# _qe_i=0
	while [ "$_qe_i" -lt "$QB" ]; do
		eval "_qe_x=\${Q${_qe_f}_$_qe_i-} _qe_t=\$QT_$_qe_i"
		[ "$_qe_x" = "$_qe_v" ] && set -- "$@" "$_qe_t"
		_qe_i=$((_qe_i + 1))
	done
	[ $# -gt "$_qe_c" ] || return 0
	"$@"
}

# q_values FIELD: QVALS, the distinct non-empty Q<FIELD>_I (no spaces).
q_values() {
	QVALS= _qv_i=0
	while [ "$_qv_i" -lt "$QB" ]; do
		eval "_qv=\${Q$1_$_qv_i-}"
		_qv_i=$((_qv_i + 1))
		[ -n "$_qv" ] || continue
		case " $QVALS " in *" $_qv "*) continue ;; esac
		QVALS="$QVALS $_qv"
	done
}

# q_each FIELD CMD...: q_exec for each distinct value, the value as CMD's
# last argument before the temps ("@" prefixed for touch's -d: CMD ends
# in -d).
q_each() {
	_qa_f=$1
	shift
	q_values "$_qa_f"
	for _qa_v in $QVALS; do
		case $* in *" -d") _qa_a=@$_qa_v ;; *) _qa_a=$_qa_v ;; esac
		q_exec "$_qa_f" "$_qa_v" "$@" "$_qa_a" -- || return 1
	done
}

# flush_grouped: the batch's temps made ready to rename, a program per
# distinct value; false if one fails (then each on its own).
flush_grouped() {
	# Per entry: owner (QU), mode (QM), times (QB: both the same, else
	# QA, QT2), files to sync (QF), flag and project values (from one
	# lsattr, below).
	_fg=0
	while [ "$_fg" -lt "$QB" ]; do
		q_load "$_fg"
		if [ -n "$_q_l" ]; then
			eval "QU_$_fg= QM_$_fg= QTB_$_fg= QTA_$_fg= QTM_$_fg= QF_$_fg="
			_fg=$((_fg + 1))
			continue
		fi
		ob "$_q_o"
		_fg_m=
		if [ "$OK" != symlink ] && [ -n "$OMODE" ]; then octal "$OMODE"; _fg_m=$OCT; fi
		_fg_b= _fg_a= _fg_t=
		if [ -n "$OAT" ] && [ "$OAT" = "$OMT" ]; then _fg_b=$OAT; else _fg_a=$OAT _fg_t=$OMT; fi
		_fg_f=
		[ "$OK" = file ] && _fg_f=1
		eval "QU_$_fg=\$OUID:\$OGID QM_$_fg=\$_fg_m QTB_$_fg=\$_fg_b QTA_$_fg=\$_fg_a QTM_$_fg=\$_fg_t QF_$_fg=\$_fg_f"
		_fg=$((_fg + 1))
	done
	q_each U chown -h || return 1
	q_each M chmod || return 1
	q_xattrs || return 1
	q_each TB touch -h -d || return 1
	q_each TA touch -h -a -d || return 1
	q_each TM touch -h -m -d || return 1
	q_flags || return 1
	q_identities
	q_clear_ia || return 1
	# Contents and metadata durable before the renames.
	q_exec F 1 syncp || return 1
	return 0
}

# q_clear_ia: immutable/append-only cleared on what the temps replace
# (clear_ia), from one lsattr over them.
q_clear_ia() {
	[ $HAVE_FL = 1 ] || return 0
	_qc=0 _qc_o=
	set --
	while [ "$_qc" -lt "$QB" ]; do
		q_load "$_qc"
		_qc=$((_qc + 1))
		[ "$_q_v" = 1 ] || continue
		[ -L "$_q_p" ] && continue
		[ -f "$_q_p" ] || [ -d "$_q_p" ] || continue
		case $_q_p in
		*"$NL"*)
			CLEARED=0
			clear_ia "$_q_p"
			eval "QC_$((_qc - 1))=\$CLEARED"
			continue
			;;
		esac
		set -- "$@" "$_q_p"
		_qc_o="$_qc_o $((_qc - 1))"
	done
	[ $# -gt 0 ] || return 0
	_qc_r=$(lsattr -d -- "$@" 2>/dev/null) || return 1
	lines_ok "$_qc_r" $# ok_la || return 1
	for _qc in $_qc_o; do
		_qc_l=${_qc_r%%"$NL"*}
		case $_qc_r in *"$NL"*) _qc_r=${_qc_r#*"$NL"} ;; *) _qc_r= ;; esac
		set -- $_qc_l
		letters "$1" ai
		[ -n "$LTR" ] || continue
		q_load "$_qc"
		chattr -i -a -- "$_q_p" 2>/dev/null && eval "QC_$_qc=1"
	done
	return 0
}

# q_xattrs: each temp gets its original's xattrs: one getfattr over the
# temps, a removal for any it has that the original had not (inherited
# ACLs), one setfattr --restore for all values. Names getfattr would
# print escaped are done one by one (set_xattrs).
q_xattrs() {
	_qx=0 _qx_d=
	set --
	while [ "$_qx" -lt "$QB" ]; do
		q_load "$_qx"
		_qx=$((_qx + 1))
		ob "$_q_o"
		[ "$OXAR$_q_l" = 1 ] || continue
		if [ $HAVE_XA = 0 ]; then
			[ -n "$OXA" ] && not_restored "$_q_p" "extended attributes: no setfattr"
			continue
		fi
		case $_q_t in
		*[!\ -~]* | *\\*) set_xattrs "$_q_t" "$_q_o" "$_q_p" || return 1; continue ;;
		esac
		set -- "$@" "$_q_t"
	done
	[ $# -gt 0 ] || return 0
	_qx_r=$(getfattr -h -d -m - -e base64 --absolute-names -- "$@" 2>/dev/null) || return 1
	_qx_r=$_qx_r$NL
	_qx=0
	while [ "$_qx" -lt "$QB" ]; do
		q_load "$_qx"
		_qx=$((_qx + 1))
		ob "$_q_o"
		[ "$OXAR$_q_l" = 1 ] || continue
		case $_q_t in *[!\ -~]* | *\\*) continue ;; esac
		# What the temp has (its block, if any).
		_qx_b=
		case $_qx_r in
		"# file: $_q_t$NL"*)
			_qx_r=${_qx_r#"# file: $_q_t$NL"}
			_qx_b=${_qx_r%%"$NL$NL"*}
			case $_qx_r in *"$NL$NL"*) _qx_r=${_qx_r#*"$NL$NL"} ;; *) _qx_r= ;; esac
			;;
		esac
		xa_parse "$_qx_b"
		_qx_t=$XAL
		while [ -n "$_qx_t" ]; do
			_qx_l=${_qx_t%%"$NL"*}
			case $_qx_t in *"$NL"*) _qx_t=${_qx_t#*"$NL"} ;; *) _qx_t= ;; esac
			_qx_n=${_qx_l%%=*}
			case "$NL$OXAN$NL$OXAU$NL" in *"$NL$_qx_n$NL"*) continue ;; esac
			setfattr -h -x "$_qx_n" -- "$_q_t" || return 1
		done
		# Its original's values, as getfattr's dump.
		[ -n "$OXA" ] || continue
		_qx_d="$_qx_d# file: $_q_t$NL"
		_qx_t=$OXA
		while [ -n "$_qx_t" ]; do
			_qx_l=${_qx_t%%"$NL"*}
			case $_qx_t in *"$NL"*) _qx_t=${_qx_t#*"$NL"} ;; *) _qx_t= ;; esac
			_qx_d="$_qx_d${_qx_l%%=*}=0s${_qx_l#*=}$NL"
		done
		_qx_d="$_qx_d$NL"
	done
	[ -z "$_qx_d" ] || printf '%s' "$_qx_d" | setfattr -h --restore=-
}

# q_flags: flags and project ids (files; directories get theirs at the
# end) from one lsattr over the temps, then a chattr per distinct change.
q_flags() {
	[ $HAVE_FL = 1 ] || {
		_qf=0
		while [ "$_qf" -lt "$QB" ]; do
			q_load "$_qf"
			_qf=$((_qf + 1))
			ob "$_q_o"
			[ "$OK$_q_l" = file ] && set_flags "$_q_p" "$_q_o"
		done
		return 0
	}
	_qf=0 _qf_o=
	set --
	while [ "$_qf" -lt "$QB" ]; do
		q_load "$_qf"
		eval "QG_$_qf= QJ_$_qf="
		ob "$_q_o"
		if [ "$OK$_q_l" = file ] && { [ "$OFLR" = 1 ] || [ -n "$OPROJ" ]; }; then
			case $_q_t in *"$NL"*) return 1 ;; esac
			set -- "$@" "$_q_t"
			_qf_o="$_qf_o $_qf"
		fi
		_qf=$((_qf + 1))
	done
	[ $# -gt 0 ] || return 0
	_qf_r=$(lsattr -dp -- "$@" 2>/dev/null) || return 1
	lines_ok "$_qf_r" $# ok_lap || return 1
	for _qf in $_qf_o; do
		_qf_l=${_qf_r%%"$NL"*}
		case $_qf_r in *"$NL"*) _qf_r=${_qf_r#*"$NL"} ;; *) _qf_r= ;; esac
		q_load "$_qf"
		ob "$_q_o"
		set -- $_qf_l
		flag_args "$2"
		# Spaces in the arguments: as one value, "_" for each.
		_qf_a=
		[ -z "$FLARGS" ] || { _qf_a=${FLARGS# }; _qf_a=$(printf '%s' "$_qf_a" | sed 's/ /_/g'); }
		_qf_j=
		[ -n "$OPROJ" ] && [ "$1" != "$OPROJ" ] && _qf_j=$OPROJ
		eval "QG_$_qf=\$_qf_a QJ_$_qf=\$_qf_j"
	done
	q_values J
	for _qf_v in $QVALS; do q_exec J "$_qf_v" chattr -p "$_qf_v" -- || return 1; done
	q_values G
	for _qf_v in $QVALS; do
		_qf_a=$(printf '%s' "$_qf_v" | sed 's/_/ /g')
		q_exec G "$_qf_v" chattr $_qf_a -- || return 1
	done
	return 0
}

# q_identities: what each temp is (a rename keeps it), from one stat: the
# object a later step finds at its path (learn). One by one if that
# stat's output does not match the temps.
q_identities() {
	_qi=0 _qi_r=
	set --
	while [ "$_qi" -lt "$QB" ]; do
		eval "_qi_t=\$QT_$_qi"
		case $_qi_t in *"$NL"*) set --; break ;; esac
		set -- "$@" "$_qi_t"
		_qi=$((_qi + 1))
	done
	[ $# -gt 0 ] && _qi_r=$(stat -c "$STFMT" -- "$@" 2>/dev/null) || _qi_r=
	[ -n "$_qi_r" ] && ! lines_ok "$_qi_r" "$QB" ok_stat && _qi_r=
	_qi=0
	while [ "$_qi" -lt "$QB" ]; do
		q_load "$_qi"
		_qi=$((_qi + 1))
		if [ -n "$_qi_r" ]; then
			_qi_l=${_qi_r%%"$NL"*}
			case $_qi_r in *"$NL"*) _qi_r=${_qi_r#*"$NL"} ;; *) _qi_r= ;; esac
			st_parse "$_qi_l" "$_q_t"
			add_copy "$_q_o"
		else
			learn "$_q_t" "$_q_o"
		fi
	done
}

# q_dirs_sync: the directories the batch renamed into, synced at once.
q_dirs_sync() {
	_qd=0 _qd_l=$NL
	set --
	while [ "$_qd" -lt "$QB" ]; do
		eval "_qd_p=\$QP_$_qd"
		_qd=$((_qd + 1))
		dirof "$_qd_p"
		case $_qd_l in *"$NL$DIR$NL"*) continue ;; esac
		_qd_l=$_qd_l$DIR$NL
		set -- "$@" "$DIR"
	done
	syncp "$@"
}

# ------------------------------------------------------------ output

tag() {
	case $1 in
	ready) TAG= ;;
	done) TAG="  [already done${2:+: $2}]" ;;
	ran) TAG="  [done${2:+: $2}]" ;;
	conflict) TAG="  [CONFLICT${3:+, cannot be forced}: $2]" ;;
	skipped) TAG="  [SKIPPED${3:+, cannot be forced}: $2]" ;;
	failed) TAG="  [FAILED: $2]" ;;
	forced) TAG="  [forced: $2]" ;;
	esac
}

line() { # N STATUS WHY [unforceable]
	s_$1
	_ln=$JD
	tag "$2" "$3" "${4-}"
	eval "_ln_nt=\${NT_$1-}"
	say "  $_ln$TAG${_ln_nt:+  ($_ln_nt)}"
}

plural() { [ "$1" = 1 ] || printf s; }

# cp_find ARG: CPN, the checkpoint ARG names: its number (digits), else
# its label (exactly one checkpoint must have it).
cp_find() {
	CPN=
	case $1 in
	'' | *[!0-9]*) ;;
	*)
		_cf_n=${1#"${1%%[!0]*}"}
		for _cf_i in $CPNS; do
			[ "$_cf_i" = "$_cf_n" ] && { CPN=$_cf_i; return 0; }
		done
		refuse "$SHORT has no checkpoint $1 (checkpoints: ${CPNS:-none})"
		;;
	esac
	_cf_hit=0
	for _cf_i in $CPNS; do
		cp_$_cf_i
		if [ "$CPL" = "$1" ]; then
			CPN=$_cf_i
			_cf_hit=$((_cf_hit + 1))
		fi
	done
	[ $_cf_hit = 1 ] && return 0
	[ $_cf_hit = 0 ] && refuse "$SHORT has no checkpoint labelled '$1'"
	refuse "$_cf_hit checkpoints of $SHORT are labelled '$1': give its number"
}

# ------------------------------------------------------------ main

main() {
	DRY=0 MODE=stop PENDING= _m_modes=0 _m_to=0 _m_toarg= NO_UNITS=0 AT_BOOT=0 STEPPED=0 LINKS_DONE=0 U_FAIL=
	while [ $# -gt 0 ]; do
		case $1 in
		--dry-run) DRY=1 ;;
		--no-units) NO_UNITS=1 ;;
		--at-boot) AT_BOOT=1 ;;
		--skip-conflicts) MODE=skip _m_modes=$((_m_modes + 1)) ;;
		--force) MODE=force _m_modes=$((_m_modes + 1)) ;;
		--pending)
			[ $# -gt 1 ] || { usage >&2; exit 2; }
			shift
			PENDING=$1
			;;
		--to)
			[ $# -gt 1 ] || { usage >&2; exit 2; }
			shift
			_m_to=1 _m_toarg=$1
			;;
		-h | --help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
		esac
		shift
	done
	[ $_m_modes -le 1 ] || { usage >&2; exit 2; }
	[ $AT_BOOT = 0 ] || [ -n "$PENDING" ] || { usage >&2; exit 2; }
	case $0 in */*) _m_here=${0%/*} ;; *) _m_here=. ;; esac
	# --to: rollback.sh hands over to the checkpoint's own script (its
	# plan starts at the checkpoint); that script takes only its own.
	if [ $_m_to = 1 ]; then
		cp_find "$_m_toarg"
		if [ -z "$TO_N" ]; then
			[ -f "$_m_here/rollback-to-$CPN.sh" ] ||
				refuse "no rollback-to-$CPN.sh next to $0 ('hostgraph rollback $SHORT --script' writes it)"
			set --
			[ $DRY = 1 ] && set -- --dry-run
			[ $NO_UNITS = 1 ] && set -- "$@" --no-units
			case $MODE in
			skip) set -- "$@" --skip-conflicts ;;
			force) set -- "$@" --force ;;
			esac
			[ -n "$PENDING" ] && set -- "$@" --pending "$PENDING"
			[ $AT_BOOT = 1 ] && set -- "$@" --at-boot
			exec sh "$_m_here/rollback-to-$CPN.sh" "$@"
		fi
		[ "$CPN" = "$TO_N" ] || refuse "${0##*/} rolls back to checkpoint $TO_N only; for checkpoint $CPN run rollback.sh --to $CPN"
	fi
	[ "$(id -u)" = 0 ] || refuse "must run as root"
	tools
	mounts
	# The session's boot: active states and /run compare only within it.
	RTX_DIR=
	BOOT_CHANGED=0 U_BAD= U_STARTED= U_AGAIN= U_BEGAN= U_STOPS= U_ACTS= SC_BAD= NET_BAD= UNATT=0 PKG_LEFT=
	_m_boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null) || _m_boot=
	{ [ -n "$S_BOOT" ] && [ "$_m_boot" = "$S_BOOT" ]; } || BOOT_CHANGED=1
	# The session's saved originals: next to the script (or where BLOBS
	# says, for a rollback's own script), else in the state dir.
	UNDO=$STATE_DIR/tx/$TX/undo
	[ -n "$_m_here" ] && [ -d "$_m_here/$BLOBS/undo" ] && UNDO=$_m_here/$BLOBS/undo
	# The session's directory: kept .debs, members staged from them (D24).
	ETX=$STATE_DIR/tx/$TX
	[ -n "$_m_here" ] && [ -f "$_m_here/$BLOBS/meta.json" ] && ETX=$(cd "$_m_here/$BLOBS" && pwd)
	EX_DEBS=

	# A Hostgraph rollback of this transaction that did not finish has a
	# pending marker; `hostgraph recover` finishes it (or this script with
	# --pending, when the binary is gone).
	if [ -n "$PENDING" ]; then
		[ -f "$PENDING" ] && grep -qx "rolls_back=$TX" "$PENDING" ||
			refuse "$PENDING is not a pending rollback of $TX"
		# The marker names the script of its plan (a rollback to a
		# checkpoint has another plan than rollback.sh).
		_m_rs=$(sed -n 's/^rollback_sh=//p' "$PENDING")
		[ -n "$_m_rs" ] && [ "$(stat -L -c '%d %i' -- "$0" 2>/dev/null)" = "$(stat -L -c '%d %i' -- "$_m_rs" 2>/dev/null)" ] ||
			refuse "$PENDING is for $_m_rs, not $0"
		# Go on as the interrupted rollback started, unless told otherwise
		# (like `hostgraph rollback TX` again).
		if [ $_m_modes = 0 ]; then
			case $(sed -n 's/^conflicts=//p' "$PENDING") in
			skip_conflicts) MODE=skip ;;
			force) MODE=force ;;
			esac
			[ "$MODE" = stop ] || say "conflicts: as the interrupted rollback started (--$([ "$MODE" = skip ] && echo skip-conflicts || echo force))"
		fi
		# Started unattended (D17): access objects forced, the package
		# part left when the database changed or dpkg runs.
		if grep -q '^unattended=' "$PENDING"; then
			UNATT=1
			[ "$MODE" = stop ] && MODE=skip
			say "unattended: as the interrupted rollback started (access objects forced)"
		fi
		# The rollback's directory: its boot marks (stepped, rebooted).
		pending_rtx || RTX_DIR=
		# Whatever stops this run from here on (a conflict, a refusal, a
		# failed step) needs a person: recorded, and the marker removed,
		# so the boot does not repeat the same stop (pending_exit).
		# A signal (shutdown stopping the late unit) is an interruption,
		# not a stop: the marker stays.
		if [ $DRY = 0 ]; then
			trap 'pending_exit $?' EXIT
			trap 'GOT_SIG=1; trap - EXIT; exit 143' TERM
			trap 'GOT_SIG=1; trap - EXIT; exit 129' HUP
			trap 'GOT_SIG=1; trap - EXIT; exit 130' INT
		fi
	else
		set +f
		for _m_p in "$PENDING_DIR"/*; do
			[ -f "$_m_p" ] || continue
			if grep -qx "rolls_back=$TX" "$_m_p"; then
				set -f
				refuse "a rollback of $SHORT by hostgraph did not finish ($_m_p): run 'hostgraph recover'; without the hostgraph binary: sh $(sed -n 's/^rollback_sh=//p' "$_m_p") --pending $_m_p"
			fi
		done
		set -f
		own_rtx
	fi

	if [ -n "$REFUSED" ]; then refuse "rollback of $TX refused: $REFUSED"; fi
	if [ $DRY = 1 ]; then _m_w="rollback plan for"; else _m_w="rolling back"; fi
	_m_na=$((NSTEPS + NSC))
	_m_ng=
	[ "$NNG" -gt 0 ] && _m_ng=", $NNG network object$(plural "$NNG")"
	say "$_m_w $SHORT ($TITLE)$TO_SHOW: $_m_na action$(plural "$_m_na")$_m_ng, by rollback.sh"
	tool_notes
	left
	state_lock
	# Its temp files and end_state need the room (docs/rollback.md).
	[ $DRY = 1 ] || [ ! -s "$ETX/../../reserve" ] || : > "$ETX/../../reserve"
	es_read
	record_lost
	stop_session
	session_end
	[ $SS_DONE = 2 ] || judge after
	es_say

	_m_n=0
	while [ $_m_n -lt "$NSTEPS" ]; do
		eval "V_$_m_n="
		_m_n=$((_m_n + 1))
	done
	KN=0 NOTREST= CLEARED=0 ENDED=0 STRICT=0 NOTRUN=
	decide_times
	[ -n "$RTX_DIR" ] && [ $DRY = 0 ] && pending_kept
	PROG_NEXT=

	# Reads are cached for objects older than this (see mut).
	RTHR=
	[ $HAVE_NS = 1 ] && RTHR=$(date -u -d '-1 second' '+%Y-%m-%d %H:%M:%S.%N +0000' 2>/dev/null)
	LSTAMP= CUR= PFP= PFS=

	# Pass 1: every step as the steps before it would leave the host.
	OVERLAY=1
	_m_conf=0 _m_forceable=0 _m_todo=0 _m_done=0 _m_n=0 HP=$NL HO=
	while [ $_m_n -lt "$NSTEPS" ]; do
		progress checking $_m_n
		[ -z "$HO" ] || load $_m_n
		if [ -n "$HO" ] && held; then V=failed FC=0 TRUST=0 PST= FST= NOTE= WHY="waits for a step that failed"; else check $_m_n; fi
		case $V in
		failed) _m_todo=$((_m_todo + 1)) HP="$HP$P$NL${F:+$F$NL}" HO="$HO $O $X $Y" ;;
		done) _m_done=$((_m_done + 1)) ;;
		ready) _m_todo=$((_m_todo + 1)) ;;
		conflict)
			if forcing $_m_n && [ "$FC" = 1 ]; then
				V=forced
				_m_todo=$((_m_todo + 1))
			else
				_m_conf=$((_m_conf + 1))
				[ "$FC" = 1 ] && _m_forceable=$((_m_forceable + 1))
			fi
			;;
		esac
		# For units_reload; a step done already may be that of a run that
		# was cut off before its units.
		case $V:$K in conflict:* | *:times) ;; *) case $P::$F in /etc/* | *::/etc/*) ETC=1 ;; esac ;; esac
		eval "V_$_m_n=\$V R1_$_m_n=\$FC\$TRUST\$PST\$NL\$FST\$NL\$WHY"
		# Only steps with a note get a variable (dash: every variable costs).
		[ -n "$NOTE" ] && eval "NT_$_m_n=\$NOTE"
		case $V in conflict | failed) notrun $_m_n ;; esac
		_m_n=$((_m_n + 1))
	done
	# The package database changed after the session: overwriting it
	# would corrupt it for that change, and maintainer scripts changed
	# files no package lists (/etc/passwd, unit links): no mode splits
	# them from it. Stop, whatever the mode (as the binary does).
	[ $UNATT = 1 ] && [ "$PKG_DB" = 1 ] && [ $DRY = 0 ] && dpkg_busy && PKG_LEFT="dpkg or apt is running ($DB_BUSY is locked)"
	for _m_d in $DBSTEPS; do
		eval "_m_v=\$V_$_m_d"
		case $_m_v in conflict | forced) ;; *) continue ;; esac
		r1 $_m_d
		line $_m_d conflict "$WHY" 1
		if [ $UNATT = 1 ]; then
			# Unattended (D17): the package part is left, the rest goes on.
			s_$_m_d
			PKG_LEFT="the package database changed after the session ($JP)"
			break
		fi
		say "stopped before changing anything: the package database changed after the session; roll that change back first (no mode splits packages from files)"
		exit 3
	done
	if [ -n "$PKG_LEFT" ]; then
		say "packages: $PKG_LEFT: the package steps and the files they cover are left (access files excepted)"
		for _m_d in $PKGSTEPS; do
			pkg_left $_m_d || continue
			eval "_m_v=\$V_$_m_d"
			case $_m_v in ready | forced) _m_todo=$((_m_todo - 1)) _m_conf=$((_m_conf + 1)) ;; esac
			eval "V_$_m_d=conflict"
			notrun $_m_d
		done
	fi
	# The network (in the order of the run: before the kernel
	# parameters): a group changed after the session is a conflict too.
	if [ $DRY = 1 ]; then net_check all; else net_check conflicts; fi
	# Kernel parameters: conflicts stop the rollback as a file's do.
	if [ $DRY = 1 ]; then sysctl_check all; else sysctl_check conflicts; fi
	# Nothing but conflicts: no reason to run, unless a unit is to do or
	# a rollback goes on (it ends with them, as the binary's: exit 4).
	if [ $DRY = 1 ] || { [ $_m_conf -gt 0 ] && [ $MODE = stop ]; } ||
		{ [ $_m_todo = 0 ] && ! { [ $_m_conf -gt 0 ] && { [ -n "$RTX_DIR" ] || units_todo; }; }; }; then
		_m_n=0
		while [ $_m_n -lt "$NSTEPS" ]; do
			eval "_m_v=\$V_$_m_n"
			r1 $_m_n
			_m_y=$WHY _m_f=$FC
			[ -z "$_m_y" ] || eval "RW_$_m_n=\$_m_y" # (verify)
			_m_u=
			[ "$_m_f" != 0 ] || _m_u=1
			if [ $DRY = 1 ]; then
				line $_m_n "$_m_v" "$_m_y" $_m_u
				case $JK$_m_v in times*) ;; *ready | *forced) RANF=1 ;; esac
			else
				case $_m_v in conflict | forced) line $_m_n "$_m_v" "$_m_y" $_m_u ;; esac
			fi
			_m_n=$((_m_n + 1))
		done
		if [ $_m_conf -gt 0 ] && [ $DRY = 0 ]; then
			[ $SS_DONE = 1 ] && say "the session's processes were stopped; nothing else was changed"
			say "stopped before changing anything: $_m_conf conflict$(plural $_m_conf), $_m_forceable can be forced."
			say "  --skip-conflicts runs every step that does not depend on a conflict; --force also overwrites those that can be forced"
			exit 3
		fi
		if [ $DRY = 1 ]; then
			units_list pre
			[ "$U_RELOAD" = 1 ] && say "  units: daemon-reload after the files (unit files change)"
			units_list post
			say "dry run: $_m_todo to do, $_m_done already done, $_m_conf conflict$(plural $_m_conf); nothing changed"
			[ $_m_conf -gt 0 ] && exit 3
			exit 0
		fi
		say "nothing to do: every step is already done"
		# At boot (R1) the enablement as link files, before the directory
		# times (one place sets them, the links' directories included).
		[ $AT_BOOT = 1 ] && unit_links
		# The binary may have ended its steps but not its directory times, and
		# not looked at the end.
		[ -n "$RTX_DIR" ] && end_times
		verify
		if [ -n "$BAD" ]; then
			say "verification found differences:"
			printf '%s' "$BAD"
		fi
		PK_BAD= _m_rc=0
		if [ "$PKG_DB" = 1 ] && [ -z "$PKG_LEFT" ]; then
			[ "$NPK" -gt 0 ] && dpkg_busy && refuse "dpkg or apt is running ($DB_BUSY is locked); roll back when it is done"
			pkg_after
		fi
		pkg_left_report
		if [ $AT_BOOT = 1 ]; then
			# At boot (R1, R3): nothing but the link files above.
			sysctl_run rest
		else
			# Units without file steps (systemctl enable x), or left by a
			# run that ended before them.
			units_run pre
			net_run
			sysctl_run net
			units_run post
			sysctl_run rest
		fi
		[ $STAYS = 1 ] || [ -n "$BAD$PK_BAD" ] || [ -n "$U_BAD" ] || [ -n "$SC_BAD" ] || [ -n "$NET_BAD" ] && _m_rc=4
		RAN=0 SKIPPED=0 NOTREST=
		[ $AT_BOOT = 1 ] && boot_end
		if [ $_m_rc = 0 ]; then finish_pending finished 0 0 "$_m_done" 0 0; else finish_pending incomplete 4 0 "$_m_done" 0 0; fi
		exit $_m_rc
	fi

	# dpkg and apt must not run while the package database is put back.
	if [ "$PKG_DB" = 1 ] && [ -z "$PKG_LEFT" ] && dpkg_busy; then
		[ $UNATT = 1 ] || refuse "dpkg or apt is running ($DB_BUSY is locked); roll back when it is done"
		PKG_LEFT="dpkg or apt is running ($DB_BUSY is locked)"
		say "packages: $PKG_LEFT: the package steps and the files they cover are left (access files excepted)"
	fi

	# Pass 2: each step run, on pass 1's verdict if it still holds
	# (trusted), else checked again against the host first. DEV: a step
	# went otherwise than pass 1 decided; every later one is checked again.
	OVERLAY=0
	blobs_check
	if [ $AT_BOOT = 0 ]; then
		# The mark of a change comes before anything is acted on, units
		# and network included (at boot nothing comes before the files).
		_m_n=0
		while [ -n "$RTX_DIR" ] && [ $STEPPED = 0 ] && [ $_m_n -lt "$NSTEPS" ]; do
			eval "_m_v=\$V_$_m_n"
			case $_m_v in ready | forced)
				load $_m_n
				case $K in times | keep) ;; *) mark_stepped ;; esac
				;;
			esac
			_m_n=$((_m_n + 1))
		done
		clean_temps
		# Units the session started (and disables): before any file step.
		units_run pre
		# The network and the net.* keys: after the unit stops, before
		# the files (a firewall or route the session changed can cut
		# access). At boot none of them (R3).
		net_run
		sysctl_run net
	else
		clean_temps
	fi
	RAN=0 RANF=0 ALREADY=0 SKIPPED=0 FAILED=0 _m_n=0 DEV=0 KLAST= HP=$NL HO=
	while [ $_m_n -lt "$NSTEPS" ]; do
		progress step $_m_n
		PFP=
		load $_m_n
		# A step related to a staged one sees the host after the batch.
		batch_related && flush
		# At boot (R1) the enablement as link files: after the entry
		# steps, before the first times or flag step (directory times are
		# set in one place, the links' directories included).
		if [ $AT_BOOT = 1 ] && [ $LINKS_DONE = 0 ]; then
			case $K in times | flag)
				flush
				unit_links
				load $_m_n
				;;
			esac
		fi
		[ "$K" = flag ] && end_times
		eval "_m_p1=\$V_$_m_n"
		CUR=$_m_n
		if pkg_left $_m_n; then
			flush
			eval "V_$_m_n=skipped"
			notrun $_m_n
			SKIPPED=$((SKIPPED + 1))
			DEV=1
			line $_m_n skipped "$PKG_LEFT: the package part is left" 1
			_m_n=$((_m_n + 1))
			continue
		fi
		[ $FAILED -gt 0 ] && held && { flush; ACT_ERR="waits for a step that failed"; step_failed $_m_n; _m_n=$((_m_n + 1)); continue; }
		trusted $_m_n || { flush; load $_m_n; check $_m_n; }
		_m_v=$V _m_y=$WHY
		case $V in
		failed) flush; ACT_ERR=$WHY; step_failed $_m_n ;;
		done)
			flush
			eval "V_$_m_n=done RW_$_m_n=\$_m_y"
			ALREADY=$((ALREADY + 1))
			line $_m_n done "$_m_y"
			;;
		conflict)
			if forcing $_m_n && [ "$FC" = 1 ]; then
				_m_v=forced
			else
				flush
				eval "V_$_m_n=skipped"
				notrun $_m_n
				SKIPPED=$((SKIPPED + 1))
				_m_u=
				[ "$FC" = 1 ] || _m_u=1
				line $_m_n skipped "$_m_y" $_m_u
			fi
			;;
		esac
		if [ "$_m_v" = ready ] || [ "$_m_v" = forced ]; then
			V=$_m_v
			CLEARED=0
			act $_m_n
			_m_rc=$?
			# One behind a forced conflict, too.
			case $K:$P::$F in times:*) ;; *:/etc/* | *::/etc/*) ETC=1 ;; esac
			# Staged: the batch prints its line.
			[ $_m_rc = 3 ] && { _m_n=$((_m_n + 1)); continue; }
			flush
			if [ $_m_rc = 0 ]; then
				[ $CLEARED = 1 ] && _m_y="$_m_y${_m_y:+; }immutable/append-only cleared"
				if [ "$_m_v" = forced ]; then
					eval "V_$_m_n=forced"
					line $_m_n forced "$_m_y"
				else
					eval "V_$_m_n=ran"
					line $_m_n ran "$_m_y"
				fi
				RAN=$((RAN + 1))
				[ "$K" = times ] || RANF=1
			elif [ $_m_rc = 2 ]; then
				DEV=1
				eval "V_$_m_n=skipped"
				notrun $_m_n
				SKIPPED=$((SKIPPED + 1))
				line $_m_n skipped "$ACT_ERR" 1
			else
				step_failed $_m_n
			fi
		fi
		eval "_m_st=\$V_$_m_n"
		case "$_m_p1:$_m_st" in
		ready:ran | forced:forced | done:done | conflict:skipped) ;;
		*) DEV=1 ;;
		esac
		_m_n=$((_m_n + 1))
	done
	PFP=
	[ $AT_BOOT = 1 ] && [ $LINKS_DONE = 0 ] && unit_links
	end_times
	# Durable before verify and the completion record: only the batches'
	# temps and directories are synced as they go. A rerun after a crash
	# checks every step again.
	sync_all
	CUR=

	verify
	if [ -n "$NOTREST" ]; then
		say "not fully restored:"
		printf '%s' "$NOTREST"
	fi
	if [ -n "$BAD" ]; then
		say "verification found differences:"
		printf '%s' "$BAD"
	fi
	ext_report
	if [ -n "$LN" ]; then
		say "names of one file before the session, not all one file now (content and metadata are back):"
		printf '%s' "$LN"
	fi
	PK_BAD=
	[ "$PKG_DB" = 1 ] && [ -z "$PKG_LEFT" ] && pkg_after
	pkg_left_report
	[ $AT_BOOT = 0 ] && units_run post
	sysctl_run rest
	_m_w="rolled back"
	_m_rc=0
	if [ $STAYS = 1 ] || [ $SKIPPED -gt 0 ] || [ -n "$BAD" ] || [ -n "$NOTREST" ] || [ -n "$PK_BAD" ] || [ -n "$U_BAD" ] || [ -n "$SC_BAD" ] || [ -n "$NET_BAD" ]; then
		_m_w="rolled back with exceptions"
		_m_rc=4
	fi
	[ $FAILED = 0 ] || _m_w="not all rolled back:"
	say "$_m_w $SHORT$TO_AT: $RAN step$(plural $RAN) done, $ALREADY already done, $SKIPPED skipped, $FAILED failed; $VER path$(plural $VER) verified"
	[ $FAILED = 0 ] || { say "what failed, and what depends on it, is not done, the rest is; run it again to go on"; exit 1; }
	[ $AT_BOOT = 1 ] && boot_end
	if [ $_m_rc = 0 ]; then _m_st=finished; else _m_st=incomplete; fi
	finish_pending $_m_st $_m_rc "$RAN" "$ALREADY" "$SKIPPED" "$VER"
	exit $_m_rc
}

# verify: every object a step put back is at the path it had when the
# session started (and, if restored, equals its original); directory times
# put back are there; every name a step removed is gone. Only steps that
# ran or were found done count. VER: paths verified; BAD: what is not.
verify() {
	STRICT=1 OVERLAY=0 VER=0 BAD=
	for _vf_o in $STARTS; do eval "VOK_$_vf_o=1 VCC_$_vf_o=0"; done
	_vf_n=0
	while [ "$_vf_n" -lt "$NSTEPS" ]; do
		eval "_vf_v=\$V_$_vf_n"
		s_$_vf_n
		_vf_k=$JK _vf_o=$JO _vf_y=$JY
		_vf_n=$((_vf_n + 1))
		_vf_rc=0
		[ "$BOOT_CHANGED" = 1 ] && case " $RCSTEPS " in *" $((_vf_n - 1)) "*) _vf_rc=1 ;; esac
		for _vf_x in $_vf_o $_vf_y; do
			case $_vf_v in ran | done | forced) [ $_vf_rc = 0 ] || eval "VOK_$_vf_x=0" ;; *) eval "VOK_$_vf_x=0" ;; esac
			case $_vf_k in restore | recreate | replace) eval "VCC_$_vf_x=1" ;; esac
		done
	done
	# In groups of 100, their paths read at once (prefetch).
	_vf_g= _vf_c=0
	for _vf_o in $STARTS; do
		eval "_vf_ok=\$VOK_$_vf_o"
		[ "$_vf_ok" = 1 ] || continue
		_vf_g="$_vf_g $_vf_o"
		_vf_c=$((_vf_c + 1))
		[ $_vf_c = 100 ] || continue
		verify_objs $_vf_g
		_vf_g= _vf_c=0
	done
	verify_objs $_vf_g
	# Directory times put back (or found as the original already).
	for _vf_n in $TIMES_STEPS; do
		eval "_vf_v=\$V_$_vf_n _vf_w=\${RW_$_vf_n-}"
		s_$_vf_n
		_vf_p=$JP _vf_o=$JO
		case $_vf_v in ran | forced) ;; done) [ -z "$_vf_w" ] || continue ;; *) continue ;; esac
		[ $HAVE_NS = 1 ] || continue
		ob "$_vf_o"
		[ -n "$OTMTS" ] || continue
		if ! st "$_vf_p"; then bad "$_vf_p" missing; continue; fi
		if [ "$S_MT" = "$OTMTS" ]; then VER=$((VER + 1)); else bad "$_vf_p" "mtime differs from the original"; fi
	done
	# Removed names: the session's object is no longer there.
	_vf_n=0
	while [ "$_vf_n" -lt "$NSTEPS" ]; do
		eval "_vf_v=\$V_$_vf_n"
		s_$_vf_n
		_vf_k=$JK _vf_o=$JO _vf_p=$JP
		_vf_n=$((_vf_n + 1))
		case $_vf_k in remove | unlink) ;; *) continue ;; esac
		case $_vf_v in ran | done | forced) ;; *) continue ;; esac
		# run-config after a reboot: not put back, not checked.
		[ "$BOOT_CHANGED" = 1 ] && case " $RCSTEPS " in *" $((_vf_n - 1)) "*) continue ;; esac
		look "$_vf_p" 0 || { bad "$_vf_p" "$WHY"; continue; }
		if holds "$_vf_o"; then bad "$_vf_p" "still there"; else VER=$((VER + 1)); fi
	done
	link_notes
	strays
}

# strays: those that an earlier rollback of the session found (from.jsonl), also where this
# plan has no step for the file: part of the state it left, so no 0 after its 4.
stray() { bad "$1" "changed in the session and had another name, which the log never mentions: that name may still hold the change"; }

# verify_objs OBJ...: each object is at its start path (and, if a step
# restored it, equals its original).
verify_objs() {
	[ $# -gt 0 ] || return 0
	prefetch "$@"
	for _vo in "$@"; do
		ann "$_vo"
		_vo_p=$JST
		eval "_vo_cc=\$VCC_$_vo"
		pf_use "$_vo" "$_vo_p"
		if ! look "$_vo_p" 0; then bad "$_vo_p" "cannot examine"; continue; fi
		# Rewritten with the original's content (same_content): its
		# content, not its identity or times.
		eval "_vo_sc=\${SAMEC_$_vo-}"
		if [ "$_vo_sc" = 1 ] && orig_same "$_vo"; then VER=$((VER + 1)); continue; fi
		if ! holds "$_vo"; then
			if ! { [ "$_vo_cc" = 1 ] && [ "$L" != absent ] && ! orig_differs "$_vo"; }; then
				if [ "$L" = absent ]; then bad "$_vo_p" missing; else bad "$_vo_p" "another object is there"; fi
				continue
			fi
		fi
		if [ "$_vo_cc" = 1 ] && orig_differs "$_vo"; then
			bad "$_vo_p" "$WHY differs from the original"
			continue
		fi
		VER=$((VER + 1))
	done
	pf_drop "$@"
}

bad() { BAD="$BAD  $1: $2
"; }

# dpkg_busy: a process holds dpkg's frontend lock or database lock (fcntl
# locks, as dpkg and apt take them; flock(1) does not see them). DB_BUSY:
# which. /proc/locks names files as major:minor:inode, in hex but the
# inode; stat's %D is st_dev in hex (glibc's encoding of major and minor).
dpkg_busy() {
	[ -r /proc/locks ] || return 1
	for DB_BUSY in /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock; do
		_db_s=$(stat -c '%D %i' -- "$DB_BUSY" 2>/dev/null) || continue
		set -- $_db_s
		case $1 in '' | *[!0-9a-fA-F]*) continue ;; esac
		_db_d=$((0x$1))
		_db_k=$(printf '%02x:%02x:%s' $(((_db_d >> 8 & 0xfff) | (_db_d >> 32 & ~0xfff))) $(((_db_d & 0xff) | (_db_d >> 12 & ~0xff))) "$2")
		DB_PID=$(sed -n "s/^[0-9]*: [A-Z]* *[A-Z]* *[A-Z]* *\([0-9]*\) $_db_k .*/\1/p" /proc/locks | head -n 1)
		grep -q " $_db_k " /proc/locks && return 0
		# btrfs: st_dev is the subvolume's anonymous device, /proc/locks
		# names the superblock's. A POSIX lock on the same inode number
		# counts (a false alarm only delays the rollback), its holder too.
		[ "$(stat -f -c %T -- "$DB_BUSY" 2>/dev/null)" = btrfs ] || continue
		DB_PID=$(sed -n "s/^[0-9]*: POSIX *[A-Z]* *[A-Z]* *\([0-9]*\) [0-9a-f]*:[0-9a-f]*:$2 .*/\1/p" /proc/locks | head -n 1)
		[ -z "$DB_PID" ] || return 0
	done
	return 1
}

# pkg_after: after the files, package files whose original was not saved
# and that no step takes from a kept .deb (D24; PKU, per path): left,
# with the command that repairs them; then dpkg --audit. PK_BAD: something is not as
# before the session.
pkg_after() {
	command -v dpkg > /dev/null 2>&1 || return 0
	_pk_n=0
	while [ $_pk_n -lt "$NPK" ]; do
		pk_$_pk_n
		_pk_n=$((_pk_n + 1))
		[ "$PKU" -gt 0 ] || continue
		_pk_w= _pk_m=
		if [ -z "$PKD" ]; then _pk_w="; no .deb kept"; elif [ "$PKM" = 0 ]; then _pk_w="; the session recorded no members of its .deb"; fi
		[ "$PKU" -gt 1 ] && _pk_m=", +$((PKU - 1))"
		say "packages: $PKN $PKV: $PKU1$_pk_m not put back (its original was not saved$_pk_w); to repair: apt-get install --reinstall $PKN=$PKV"
		PK_BAD=1
	done
	pkg_skipped
	_pk_a=$(lim dpkg --audit 2>&1)
	if [ -n "$_pk_a" ]; then
		say "packages: dpkg --audit:"
		printf '%s\n' "$_pk_a"
		PK_BAD=1
	fi
}

# pkg_skipped: package files the rollback skipped (conflicts left as
# they are), per package they belonged to before the session (PCS), with
# the repair command.
pkg_skipped() {
	[ -n "$NOTRUN" ] || return 0
	_ps_n=0
	while [ $_ps_n -lt "$NPC" ]; do
		pc_$_ps_n
		_ps_n=$((_ps_n + 1))
		_ps_c=0 _ps_f= _ps_seen=' '
		for _ps in $NOTRUN; do
			# NOTRUN names a step once per pass that did not run it.
			case $_ps_seen in *" $_ps "*) continue ;; esac
			_ps_seen="$_ps_seen$_ps "
			eval "_ps_v=\$V_$_ps"
			case $_ps_v in skipped | failed) ;; *) continue ;; esac
			# PCS: the steps on paths the package owned (decided when this
			# script was written, through aliases and diversions).
			case " $PCS " in *" $_ps "*) ;; *) continue ;; esac
			load "$_ps"
			_ps_c=$((_ps_c + 1))
			[ -n "$_ps_f" ] || _ps_f=$P
		done
		[ $_ps_c -gt 0 ] || continue
		_ps_more=
		[ $_ps_c -gt 1 ] && _ps_more=", +$((_ps_c - 1))"
		say "packages: $PCN $PCV: $_ps_c file$(plural $_ps_c) skipped, not put back ($_ps_f$_ps_more); to repair: apt-get install --reinstall $PCN=$PCV"
		PK_BAD=1
	done
}

# ------------------------------------------------------------ units

# Units (docs/rollback.md -> Units): the actions ua_N, decided when this
# script was written (stops and disables before the file steps, the rest
# after), each run only if the live state calls for it. Active states
# are compared only in the session's boot (S_BOOT); after a reboot only
# the enablement goes back, and its unit follows it.
units_on() { [ -d /run/systemd/system ] && has systemctl; }

# links_are LIST: every "PATH TARGET" line of LIST is a symlink to TARGET.
links_are() {
	_la=$1
	while [ -n "$_la" ]; do
		_la_x=${_la%%"$NL"*}
		_la=${_la#*"$NL"}
		[ "$(readlink -- "${_la_x%% *}" 2>/dev/null)" = "${_la_x#* }" ] || return 1
	done
	return 0
}

# links_gone LIST: no PATH of LIST is a symlink.
links_gone() {
	_lg=$1
	while [ -n "$_lg" ]; do
		_lg_x=${_lg%%"$NL"*}
		_lg=${_lg#*"$NL"}
		[ -L "${_lg_x%% *}" ] && return 1
	done
	return 0
}

past() {
	case $1 in
	stop) printf stopped ;; start) printf started ;; restart) printf restarted ;;
	enable) printf enabled ;; disable) printf disabled ;; mask) printf masked ;; unmask) printf unmasked ;;
	reset-failed) printf 'reset the failed state of' ;;
	*) printf '%s' "$1" ;;
	esac
}

# unit_do VERB [OPTION]: systemctl VERB [OPTION] UN, reported.
unit_do() {
	_ud_v=$1
	shift
	if _ud_o=$(lim systemctl "$_ud_v" "$@" -- "$UN" 2>&1 < /dev/null); then
		say "units: $(past "$_ud_v") $UN ($UR)"
		return 0
	fi
	say "units: $_ud_v $UN failed: ${_ud_o##*"$NL"}"
	U_BAD=1
	return 1
}

# unit_has: "PATH TARGET" of every link that enables, masks or names UN.
unit_has() {
	(set +f; for _uh_d in /etc/systemd/system /run/systemd/system; do
		for _uh in "$_uh_d"/* "$_uh_d"/*/"$UN"; do
			[ -L "$_uh" ] && _uh_t=$(readlink -- "$_uh") || continue
			case "${_uh##*/}/${_uh_t##*/}" in "$UN/"* | *"/$UN") printf '%s %s\n' "$_uh" "$_uh_t" ;; esac
		done
	done) | sort
}

# unit_off LINKS: what UN's links are not yet, as "rm PATH TARGET" and
# "ln PATH TARGET". LINKS (before the call) that are not the session's stay.
unit_off() {
	_uo=$(unit_has)
	printf '%s\n' "$_uo" | grep -vxF -e "$UK" | grep -vxF -e "$(printf '%s\n' "$1" | grep -vxF -e "$UH")" | sed 's/^/rm /'
	printf '%s' "$UK" | grep -vxF -e "$_uo" | sed 's/^/ln /'
}

# unit_fix LINKS: compared, not believed: systemctl goes by [Install], which
# need not name the links UN had.
unit_fix() {
	[ -n "$(unit_off "$1")" ] || return 0
	unit_off "$1" | while read -r _uf _uf_p _uf_t; do
		case $_uf in
		rm) rm -f -- "$_uf_p" ;;
		ln) mkdir -p -- "${_uf_p%/*}" && ln -s -- "$_uf_t" "$_uf_p" ;;
		esac
	done
	lim systemctl daemon-reload > /dev/null 2>&1 < /dev/null
	[ -n "$(unit_off "$1")" ] || return 0
	say "units: $UV $UN failed: its links are not as they were"
	U_BAD=1
	return 1
}

# unit_act N: action N. Where nothing is stopped (dry run, --no-units), one
# this run would stop (after a reboot with its enablement) is no restart.
unit_act() {
	ua_$1
	[ $DRY$NO_UNITS = 00 ] || case $UV$BOOT_CHANGED$UA in stop0* | stop11 | disable1* | mask1*) U_STOPS="$U_STOPS $UN " ;; esac
	case $UV in reset-failed | restart) U_ACTS="$U_ACTS $UN " ;; esac
}

# units_list PHASE: the actions of PHASE (pre, post), as the dry run shows them.
# ------------------------------------------------------------- sysctl
# Kernel parameters (docs/rollback.md -> Sysctl): sc_N sets SR (path under
# /proc/sys), SK (key), SW (value to write back), SE and SN (the value the
# session left; SN=0: unknown), SX (1: changed outside the session), SY.

# sc_norm VALUE: SNV is VALUE with its whitespace collapsed (globbing is
# off; the default IFS splits on space, tab and newline).
sc_norm() {
	# shellcheck disable=SC2086
	set -- $1
	SNV="$*"
}

# sc_same A B: the same setting.
sc_same() {
	sc_norm "$1"
	_sc_a=$SNV
	sc_norm "$2"
	[ "$_sc_a" = "$SNV" ]
}

# sc_live REL: SL is the live value; fails when it cannot be read.
sc_live() {
	case $1 in *..* | /*) return 1 ;; esac
	SL=$(cat -- "/proc/sys/$1" 2>/dev/null < /dev/null) || return 1
}

# sc_eval: SCV is done, run, conflict or skipped for the loaded sc_N, SCW why.
sc_eval() {
	SCW=
	if ! sc_live "$SR"; then
		SCV=skipped SCW="cannot read it now"
		return
	fi
	if sc_same "$SL" "$SW"; then SCV=done; return; fi
	sc_norm "$SL"
	_sc_now=$SNV
	if [ "$SN" = 0 ]; then
		SCV=conflict SCW="the value the session left is unknown (now $_sc_now)"
		return
	fi
	if sc_same "$SL" "$SE"; then SCV=run; return; fi
	sc_norm "$SE"
	SCV=conflict SCW="changed after the session: now $_sc_now, the session left $SNV"
}

# sc_show VALUE: SNV for a report line.
sc_show() {
	sc_norm "$1"
	case $SNV in *" "* | "") SNV="\"$SNV\"" ;; esac
}

# sysctl_check: pass 1 for the kernel parameters (not after a reboot).
# Adds to _m_todo, _m_done, _m_conf, _m_forceable; prints with $1 = all
# (dry run) or conflicts.
sysctl_check() {
	[ "$NSC" -gt 0 ] || return 0
	[ "$BOOT_CHANGED" = 0 ] || return 0
	_sc_n=0
	while [ $_sc_n -lt "$NSC" ]; do
		sc_$_sc_n
		_sc_n=$((_sc_n + 1))
		sc_eval
		case $SCV in
		done) _m_done=$((_m_done + 1)) ;;
		run)
			_m_todo=$((_m_todo + 1))
			sc_show "$SW"
			[ "$1" = all ] && say "  sysctl: set $SK back to $SNV ($SY)"
			;;
		conflict)
			# One changed outside the session is judged when it runs.
			if [ "$SX" = 1 ]; then
				[ "$1" = all ] && say "  sysctl: $SK: possible conflict: $SCW"
			elif sc_forcing "$SK"; then
				_m_todo=$((_m_todo + 1))
				[ "$1" = all ] && say "  sysctl: $SK: a conflict: $SCW (forced)"
			else
				_m_conf=$((_m_conf + 1)) _m_forceable=$((_m_forceable + 1))
				say "  sysctl: $SK: a conflict: $SCW"
			fi
			;;
		skipped) [ "$1" = all ] && say "  sysctl: $SK: skipped: $SCW" ;;
		esac
	done
}

# sysctl_run: write the values back, after the units (a unit started may
# set parameters itself). SC_BAD: one was not set back.
sysctl_run() {
	[ "$NSC" -gt 0 ] || [ "$NSCL" -gt 0 ] || return 0
	if [ "$BOOT_CHANGED" = 1 ]; then
		[ "$1" = net ] && return 0
		# The restored files applied at boot only if this boot is clean
		# (R2'): the rollback changed nothing in it, they were back
		# before it started.
		if [ -n "${RTX_DIR:-}" ] && [ "$(mark_boot stepped)" != "$_m_boot" ]; then
			say "sysctl: the host rebooted since the session: runtime values were reset; this boot started after the rollback had put the files back, and they applied"
		else
			say "sysctl: the host rebooted since the session: runtime values were reset and are not written back; the restored files apply at the next boot ('sysctl --system' applies them now)"
		fi
		_sc_n=0
		while [ $_sc_n -lt "$NSC" ]; do
			sc_$_sc_n
			_sc_n=$((_sc_n + 1))
			sc_live "$SR" || continue
			sc_same "$SL" "$SW" && continue
			sc_show "$SL"
			_sc_l=$SNV
			sc_show "$SW"
			say "sysctl: $SK: now $_sc_l, $SNV before the session (not written back)"
		done
		return 0
	fi
	_sc_n=0
	while [ $_sc_n -lt "$NSC" ]; do
		sc_$_sc_n
		_sc_n=$((_sc_n + 1))
		# net.* keys go back with the network (their own pass).
		case $SK in net.*) [ "$1" = net ] || continue ;; *) [ "$1" = net ] && continue ;; esac
		sc_eval
		sc_show "$SW"
		case $SCV in
		done) continue ;;
		skipped)
			say "sysctl: $SK: not set back: $SCW"
			SC_BAD=1
			continue
			;;
		conflict)
			if ! sc_forcing "$SK"; then
				say "sysctl: $SK: not set back: $SCW"
				SC_BAD=1
				continue
			fi
			SY="forced: it had changed after the session"
			;;
		esac
		if ! printf '%s' "$SW" > "/proc/sys/$SR" 2>/dev/null; then
			say "sysctl: $SK: setting it back failed: the kernel refused it"
			SC_BAD=1
			continue
		fi
		_sc_w=$SNV
		if sc_live "$SR" && sc_same "$SL" "$SW"; then
			say "sysctl: set $SK back to $_sc_w ($SY)"
		else
			sc_show "$SL"
			say "sysctl: $SK: setting it back failed: it reads $SNV after the write"
			SC_BAD=1
		fi
	done
	# Changes outside the session that are not its own: reported while
	# they are still there (a side effect of a key put back is back too).
	[ "$1" = net ] && return 0
	_sc_n=0
	while [ $_sc_n -lt "$NSCL" ]; do
		scl_$_sc_n
		_sc_n=$((_sc_n + 1))
		sc_live "$SR" || continue
		sc_same "$SL" "$SB" || say "sysctl: $SK: $SY, left as it is"
	done
}

# ------------------------------------------------------------- network
# The firewall and routing state (docs/rollback.md -> Network ->
# rollback.sh). One group per object the script reads back: ng_N loads
# NK (probe kind), NLB (label), NA1..NA4 (probe arguments), NS and NE (the
# probe's text at the session's start and end), NC (why it is not put
# back), ND (the link group it depends on). na_N loads action N: NG (the
# groups it puts back), NAL (label), NT (tool), NV (its arguments,
# quoted), NI (1: stdin from net/SCRIPT-N.txt), NQ (a tool it needs), NF
# (the action run instead without it) with NM (the limit reported), NO
# (1: only as a fallback).

# net_cut KIND: stdin to the lines of the block or chain NA3/NA4 (KIND
# nftb: `\tKW NAME {` to `\t}`; iptc: `:CH` and `-A CH` lines).
net_cut() {
	_nc_in=
	while IFS= read -r _nc_l; do
		case $1 in
		nftb)
			if [ -z "$_nc_in" ]; then
				[ "$_nc_l" = "$TAB$NA3 $NA4 {" ] || { [ "$NA3" = set ] && [ "$_nc_l" = "${TAB}map $NA4 {" ]; } || continue
				_nc_in=1
			fi
			printf '%s\n' "$_nc_l"
			[ "$_nc_l" = "$TAB}" ] && break
			;;
		iptc)
			# shellcheck disable=SC2086
			set -- iptc $_nc_l
			case ${2-} in
			":$NA2") printf '%s\n' "$_nc_l" ;;
			-A) [ "${3-}" = "$NA2" ] && printf '%s\n' "$_nc_l" ;;
			esac
			;;
		esac
	done
}

# net_probe: NP is the live text of the loaded group, normalized as the
# binary normalized the snapshots ("" when absent). Reading never loads
# a kernel module (or a table). NPE: why it cannot be listed (not: absent).
net_lists() { lim "$@" > /dev/null 2>&1 < /dev/null || NPE="$1 failed, or is not installed"; }
net_probe() {
	NP= NPE=
	case $NK in
	nft | nftb)
		kmod nf_tables || return 0
		lim nft -s list table "$NA1" "$NA2" > "$NTMP" 2> /dev/null || { net_lists nft list tables; return 0; }
		if [ $NK = nft ]; then NP=$(cat "$NTMP"); else NP=$(net_cut nftb < "$NTMP"); fi
		;;
	ipt4* | ipt6* | leg4* | leg6*)
		case $NK in
		ipt4*) _np_t=iptables-nft-save ;;
		ipt6*) _np_t=ip6tables-nft-save ;;
		leg4*) _np_t=iptables-legacy-save ;;
		*) _np_t=ip6tables-legacy-save ;;
		esac
		case $NK in
		ipt*) kmod nf_tables || return 0 ;;
		leg4*) grep -qx "$NA1" /proc/net/ip_tables_names 2> /dev/null || return 0 ;;
		leg6*) grep -qx "$NA1" /proc/net/ip6_tables_names 2> /dev/null || return 0 ;;
		esac
		# The whole output, cut to the table: with -t, iptables-nft-save
		# prints a table that does not exist with its builtin chains.
		case $NA1 in *[!a-z]* | '') return 0 ;; esac
		net_lists $_np_t
		[ -z "$NPE" ] || return 0
		$_np_t 2> /dev/null | sed -n -e '/^#/d' -e "/^\*$NA1\$/,/^COMMIT\$/p" |
			sed -e 's/ \[[0-9]*:[0-9]*\]$//' > "$NTMP" || return 0
		case $NK in
		*c) NP=$(net_cut iptc < "$NTMP") ;;
		*) NP=$(cat "$NTMP") ;;
		esac
		case $NK in leg4 | leg6)
			# An empty legacy table that accepts is no table (it cannot
			# be removed once used).
			if ! grep -q '^-A ' "$NTMP" && ! grep '^:' "$NTMP" | grep -vq ' ACCEPT$'; then
				NP=
			fi
			;;
		esac
		;;
	ipset | ipsete)
		kmod ip_set || return 0
		net_lists ipset list -n
		[ -z "$NPE" ] || return 0
		ipset save "$NA1" 2> /dev/null | sed -e 's/ timeout [0-9]*//g' -e 's/ initval [0-9a-fx]*//g' \
			-e 's/ packets [0-9]*//g' -e 's/ bytes [0-9]*//g' | LC_ALL=C sort > "$NTMP" || return 0
		if [ $NK = ipset ]; then
			NP=$(cat "$NTMP")
		else
			while IFS= read -r _np_l; do
				# shellcheck disable=SC2086
				set -- $_np_l
				[ "${1-}" = add ] && [ "${2-}" = "$NA1" ] && [ "${3-}" = "$NA2" ] && NP=$_np_l && break
			done < "$NTMP"
		fi
		;;
	link)
		_np_l=$(ip -o link show dev "$NA1" 2> /dev/null) || { net_lists ip -o link show; return 0; }
		[ -n "$_np_l" ] || return 0
		_np_f=${_np_l#*<}
		_np_f=${_np_f%%>*}
		case ",$_np_f," in *,UP,*) _np_u=up ;; *) _np_u=down ;; esac
		_np_m=${_np_l#* mtu }
		_np_m=${_np_m%% *}
		case $_np_l in
		*" master "*)
			_np_ms=${_np_l#* master }
			_np_ms=${_np_ms%% *}
			;;
		*) _np_ms=- ;;
		esac
		NP="$_np_m $_np_u $_np_ms"
		;;
	addr)
		ip -o addr show dev "$NA1" 2> /dev/null > "$NTMP" || { net_lists ip -o addr show; return 0; }
		while read -r _np_1 _np_2 _np_3 _np_4 _np_r; do
			[ "$_np_4" = "$NA2" ] && NP=1 && break
		done < "$NTMP"
		;;
	route4 | route6)
		ip -${NK#route} route show table "$NA1" exact "$NA2" 2> /dev/null > "$NTMP" || { net_lists ip -${NK#route} route show; return 0; }
		while read -r _np_l; do
			# shellcheck disable=SC2086
			set -- $_np_l
			_np_ty=unicast
			case $1 in unicast | local | broadcast | multicast | throw | unreachable | prohibit | blackhole | nat | anycast) _np_ty=$1 ;; esac
			_np_me=0
			while [ $# -gt 1 ]; do
				[ "$1" = metric ] && _np_me=$2
				shift
			done
			[ "$_np_ty" = "$NA3" ] && [ "$_np_me" = "$NA4" ] && NP=1 && break
		done < "$NTMP"
		;;
	rule4 | rule6)
		ip -${NK#rule} rule show pref "$NA1" 2> /dev/null > "$NTMP" || { net_lists ip -${NK#rule} rule show; return 0; }
		while read -r _np_l; do
			case "$_np_l " in *" lookup $NA2 "*) NP=1 && break ;; esac
		done < "$NTMP"
		;;
	esac
	return 0
}

# net_eval: NVR and NWY for the loaded group (ND's verdict known):
# run (as the session left it), done (as before the session), same (an
# object at both ends whose change the script cannot read back: an
# address's or route's attributes; put back again while it is there),
# conflict, unread (a conflict that --force does not run), cannot, left.
net_eval() {
	NWY=
	if [ -n "$NC" ]; then NVR=cannot NWY=$NC; return; fi
	if [ -n "$ND" ]; then
		eval "_ne_d=\$NVR_$ND"
		case $_ne_d in
		cannot | left | unread) NVR=left NWY="its link is not put back"; return ;;
		conflict) net_forcing || { NVR=left NWY="its link is not put back"; return; } ;;
		esac
	fi
	net_probe
	if [ -n "$NPE" ]; then NVR=unread NWY="its live state cannot be read ($NPE)"; return; fi
	if [ "$NS" = "$NE" ]; then
		if [ "$NP" = "$NE" ]; then NVR=same; else NVR=conflict NWY="changed after the session"; fi
		return
	fi
	if [ "$NP" = "$NS" ]; then NVR=done; return; fi
	if [ "$NP" = "$NE" ]; then NVR=run; return; fi
	NVR=conflict NWY="changed after the session"
	[ "$NE" != "?" ] || NWY="what the session left is not known"
}

# net_check: pass 1 for the network (not after a reboot). Adds to
# _m_todo, _m_done, _m_conf, _m_forceable; prints with $1 = all (dry
# run) or conflicts.
net_check() {
	[ "$BOOT_CHANGED" = 0 ] || return 0
	if [ "$1" = all ]; then
		[ -z "$NET_WHY" ] || say "  network: $NET_WHY"
		net_unknown "  " || :
	fi
	[ "$NNG" -gt 0 ] || return 0
	NTMP=$(mktemp) || refuse "cannot create a temporary file"
	_nc_n=0
	while [ $_nc_n -lt "$NNG" ]; do
		ng_$_nc_n
		net_eval
		eval "NVR_$_nc_n=\$NVR"
		case $1$NVR$MODE in allrun* | allconflictforce) [ -z "$NG_ALSO" ] || say "  network: $NLB: $NG_ALSO" ;; esac
		case $NVR in
		done) _m_done=$((_m_done + 1)) ;;
		same) [ "$1" = all ] && say "  network: $NLB: put back again (its change is not compared by rollback.sh)" ;;
		run)
			_m_todo=$((_m_todo + 1))
			[ "$1" = all ] && say "  network: $NLB: put back"
			;;
		conflict)
			if net_forcing; then
				_m_todo=$((_m_todo + 1))
				[ "$1" = all ] && say "  network: $NLB: a conflict: $NWY (forced)"
			else
				_m_conf=$((_m_conf + 1)) _m_forceable=$((_m_forceable + 1))
				say "  network: $NLB: a conflict: $NWY"
			fi
			;;
		unread)
			_m_conf=$((_m_conf + 1))
			say "  network: $NLB: a conflict: $NWY"
			;;
		cannot | left) [ "$1" = all ] && say "  network: $NLB: left: $NWY" ;;
		esac
		_nc_n=$((_nc_n + 1))
	done
	rm -f -- "$NTMP"
}

# net_run: the actions, after the unit stops and before the files; each
# group is read again at the end. An action runs when every group it
# puts back is to do or done (a table or set with a conflict is left
# whole, as the binary leaves it). NET_BAD: one was not put back.
net_run() {
	NET_BAD=
	# After a reboot nothing of it is left to undo: reported, no exception.
	if [ "$BOOT_CHANGED" = 1 ]; then
		[ -z "$NET_WHY" ] && [ "$NNG" = 0 ] ||
			say "network: the host rebooted since the session: the boot set the network up again from the files it found; nothing is put back"
		return 0
	fi
	[ -n "$NET_WHY" ] && { say "network: $NET_WHY"; NET_BAD=1; }
	net_unknown "" || NET_BAD=1
	[ "$NNG" -gt 0 ] || return 0
	NTMP=$(mktemp) || refuse "cannot create a temporary file"
	_nr_n=0
	while [ $_nr_n -lt "$NNG" ]; do
		ng_$_nr_n
		net_eval
		[ $NVR = conflict ] && net_forcing && NVR=run
		eval "NVR_$_nr_n=\$NVR NWY_$_nr_n=\$NWY NLIM_$_nr_n="
		_nr_n=$((_nr_n + 1))
	done
	_nr_i=0
	while [ $_nr_i -lt "$NNA" ]; do
		na_$_nr_i
		_nr_a=$_nr_i
		_nr_i=$((_nr_i + 1))
		[ "$NO" = 1 ] && continue
		_nr_any= _nr_bad=
		for _nr_g in $NG; do
			eval "_nr_v=\$NVR_$_nr_g"
			case $_nr_v in
			run | same) _nr_any=1 ;;
			done) ;;
			*) _nr_bad=1 ;;
			esac
		done
		[ -n "$_nr_any" ] || continue
		if [ -n "$_nr_bad" ]; then
			# Another object it puts back has a conflict: left whole.
			for _nr_g in $NG; do
				eval "_nr_v=\$NVR_$_nr_g"
				case $_nr_v in run | same) eval "NVR_$_nr_g=left NWY_$_nr_g=\"\$NAL has a conflict\"" ;; esac
			done
			continue
		fi
		if [ -n "$NQ" ] && ! has "$NQ"; then
			for _nr_g in $NG; do eval "NLIM_$_nr_g=\$NM"; done
			[ -n "$NF" ] || continue
			_nr_a=$NF
			na_$NF
		fi
		has "$NT" || { say "network: $NAL: not put back: $NT is not installed"; NET_BAD=1; continue; }
		eval "set -- $NV"
		if [ "$NI" = 1 ]; then
			lim "$NT" "$@" < "$_m_here/net/${0##*/}-$_nr_a.txt" > "$NTMP" 2>&1
		else
			lim "$NT" "$@" > "$NTMP" 2>&1 < /dev/null
		fi || {
			say "network: $NAL: $NT failed: $(head -n 1 "$NTMP")"
			NET_BAD=1
		}
	done
	# The result, per group.
	_nr_n=0
	while [ $_nr_n -lt "$NNG" ]; do
		ng_$_nr_n
		eval "_nr_v=\$NVR_$_nr_n _nr_w=\$NWY_$_nr_n _nr_l=\$NLIM_$_nr_n"
		_nr_n=$((_nr_n + 1))
		[ -n "$_nr_l" ] && say "network: $NLB: $_nr_l"
		case $_nr_v in
		done) continue ;;
		cannot | left | conflict | unread)
			say "network: $NLB: not put back: $_nr_w"
			NET_BAD=1
			continue
			;;
		esac
		net_probe
		if [ -n "$NPE" ]; then
			say "network: $NLB: not verified: $NPE"
			NET_BAD=1
		elif [ $_nr_v = same ]; then
			if [ "$NP" = "$NS" ]; then
				say "network: $NLB: put back (its change is not compared by rollback.sh)"
			else
				say "network: $NLB: gone after the rollback"
				NET_BAD=1
			fi
		elif [ "$NP" = "$NS" ]; then
			say "network: $NLB: as before the session"
			[ -z "$NG_ALSO" ] || say "network: $NLB: $NG_ALSO"
		else
			say "network: $NLB: not as before the session after the rollback"
			NET_BAD=1
		fi
	done
	rm -f -- "$NTMP"
}

units_list() {
	_ul_n=0 _ul_p="  units:"
	[ "$NO_UNITS" = 0 ] || _ul_p="  units (not done: --no-units):"
	while [ $_ul_n -lt "$NUA" ]; do
		unit_act $_ul_n
		_ul_n=$((_ul_n + 1))
		[ "$UP" = "$1" ] || continue
		[ "$UV" != stop ] || ! unit_down || continue
		[ "$UV" != reset-failed ] || unit_failed || continue
		# (Not where another unit has its name now, until the files are back.)
		[ "$UV$BOOT_CHANGED" != start0 ] || ! unit_up || [ "$(lim systemctl show --value -p Id -- "$UN" 2>/dev/null < /dev/null)" != "$UN" ] || { U_AGAIN="$U_AGAIN $UN "; continue; }
		[ "$UV" != restart ] || restart_due || continue
		[ "$UV" = restart ] && unit_failed && say "$_ul_p reset-failed $UN ($UR)"
		say "$_ul_p $UV $UN ($UR)"
		case $UV$UA in reset-failed1 | start* | restart*) U_STARTED="$U_STARTED $UN " ;; esac
		[ "$UV$UA" != reset-failed1 ] || say "$_ul_p start $UN ($WAS_UP)"
	done
	[ "$1" = pre ] || { units_along; failed_left "  "; }
}

# units_on_now: the units that are not down, on one line. units_were NAME: those
# up in the snapshot NAME (not `activating`: a job that has not ended).
units_on_now() { printf ' %s' "$(lim systemctl list-units --all --plain --no-legend --full 2>/dev/null < /dev/null | sed -nE '/^[^ ]+ +[^ ]+ +(inactive|failed) /!s/^([^ ]+) .*/\1 /p' | tr -d '\n')"; }
units_were() { sed -nE 's/^unit ([^ ]+\.(service|socket|timer|path)) [^ ]+ (active|reloading|refreshing) .*/\1/p' "$_m_here/$BLOBS/systemd-$1.txt" 2>/dev/null; }

# units_along: what went down with a unit this run started or restarted
# (U_STARTED; a dry run: would), or that the session stopped and is up again
# (U_AGAIN), as the binary's takenAlong. U_BEGAN: what ran before this run.
units_along() {
	U_STARTED=$U_STARTED$U_AGAIN
	[ -n "$U_STARTED" ] || return 0
	_uo_b=$(units_were "${TO_N:+cp-}${TO_N:-before}")
	_uo_e=" $(units_were after | tr '\n' ' ')"
	_uo_on=$(units_on_now)
	set --
	for _uo_u in $_uo_b; do
		case "$_uo_on$U_STARTED" in *" $_uo_u "*) continue ;; esac
		# (A connection: its socket is there and does not say Accept=no.)
		case "$_uo_u $NL$_uo_b$NL" in *@*.service\ *"$NL${_uo_u%%@*}.socket$NL"*) [ "$(lim systemctl show --value -p Accept -- "${_uo_u%%@*}.socket" 2>/dev/null < /dev/null)" = no ] || continue ;; esac
		set -- "$@" "$_uo_u"
	done
	[ $# -gt 0 ] || return 0
	[ "$_uo_on" != " " ] && _uo_p=$(lim systemctl show -p Id -p Requires -p Requisite -p BindsTo -p PartOf -p StopPropagatedFrom -- "$@" 2>/dev/null < /dev/null) ||
		{ say "units: start (what went down with the units started) failed: systemctl could not be asked"; U_BAD=1; return 0; }
	_uo_n=
	while [ "$_uo_n" != "$U_STARTED" ]; do
		_uo_n=$U_STARTED
		while IFS= read -r _uo_l; do # (Id= is the first of each unit)
			case $_uo_l in Id=*) UN=${_uo_l#*=} ;; *) for _uo_u in ${_uo_l#*=}; do
				case $U_STARTED in *" $UN "*) break ;; *" $_uo_u "*) ;; *) continue ;; esac
				# (Up at the session's end, down before this run, the other up: somebody stopped it.)
				case $_uo_e in *" $UN "*) case ${U_BEGAN:-$_uo_on} in *" $UN "*) ;; *" $_uo_u "*) continue ;; esac ;; esac
				UR="went down with $_uo_u"
				if [ $DRY = 1 ]; then say "$_ul_p start $UN ($UR)"; elif [ "$NO_UNITS" = 1 ]; then say "units: not done (--no-units): start $UN ($UR)"; else unit_do start; fi
				U_STARTED="$U_STARTED $UN " U_ACTS="$U_ACTS $UN "
			done ;; esac
		done <<EOF
$_uo_p
EOF
	done
}

WAS_UP="active before it failed"
# unit_down: nothing of UN (a unit, or every instance: P@*.service) runs, is on
# its way there or down, or has a job (a line of its own), as the binary's isDown.
unit_down() { _un_s=$(lim systemctl show --value -p ActiveState -p Job -- "$UN" 2>/dev/null < /dev/null) && ! printf '%s\n' "$_un_s" | grep -qvxE '(inactive|failed)?'; }
unit_up() { lim systemctl is-active --quiet -- "$UN" 2>/dev/null < /dev/null; }
unit_failed() { lim systemctl is-failed --quiet -- "$UN" 2>/dev/null < /dev/null; }

# failed_left INDENT: the units failed now without an action here (U_ACTS)
# that were active in the snapshot of the state rolled back to.
failed_left() {
	units_on || return 0
	_fl_t="before the session" _fl_s=before
	[ -z "$TO_N" ] || _fl_t="at the checkpoint" _fl_s=cp-$TO_N
	lim systemctl list-units --all --plain --no-legend --full --state=failed 2>/dev/null < /dev/null | while read -r _fl_u _; do
		case "$_fl_u $U_ACTS" in *" $_fl_u "*) continue ;; *.service\ * | *.socket\ * | *.timer\ * | *.path\ *) ;; *) continue ;; esac
		grep -F -- "unit $_fl_u " "$_m_here/$BLOBS/systemd-$_fl_s.txt" 2>/dev/null | grep -Eq '^([^ ]+ ){3}(active|activating|reloading|refreshing) ' &&
			say "$1units: $_fl_u: failed, was active $_fl_t; nothing the rollback put back is known to affect it, left as it is"
	done
	return 0
}

# restart_due: UN is active, or failed and was active before (UA); this run ran (dry run: would run) a file step
# other than a directory's times and did not start UN, and it is not only
# for configuration in /run, which a reboot discarded.
restart_due() {
	[ "${RANF:-0}" = 1 ] || return 1
	[ "$UT" = 1 ] && [ "$BOOT_CHANGED" = 1 ] && return 1
	case " $U_STARTED $U_STOPS " in *" $UN "*) return 1 ;; esac
	unit_up || { [ "$UA" = 1 ] && unit_failed; }
}

# units_todo: an action on a unit is to do (a stop of one not active is
# not; enablement counts, its links are compared when it runs).
units_todo() {
	[ "$NUA" -gt 0 ] && [ "$NO_UNITS" = 0 ] && [ $AT_BOOT = 0 ] && units_on || return 1
	_ut_n=0 _ut_up=
	while [ $_ut_n -lt "$NUA" ]; do
		ua_$_ut_n
		_ut_n=$((_ut_n + 1))
		case $UV in
		restart) ;;
		stop)
			[ "$BOOT_CHANGED" = 1 ] && [ "$UA" = 0 ] && continue
			unit_down || return 0
			;;
		start)
			[ "$BOOT_CHANGED" = 1 ] && continue
			unit_up || return 0
			_ut_up="$_ut_up $UN "
			;;
		reset-failed) unit_failed && return 0 ;;
		*) return 0 ;;
		esac
	done
	[ -n "$(DRY=1 U_AGAIN=$_ut_up _ul_p=; units_along)" ]
}

# units_again WHY: stop what was to be down before the files and is not.
units_again() {
	_ur_n=0
	while [ $_ur_n -lt "$NUA" ] && [ "$NO_UNITS" = 0 ]; do
		ua_$_ur_n
		_ur_n=$((_ur_n + 1))
		[ "$UV" = stop ] || continue
		[ "$BOOT_CHANGED" = 1 ] && [ "$UA" = 0 ] && continue
		unit_down && continue
		UR=$1
		unit_do stop
	done
}

# sockets_on: the active sockets and what they listen on, a line each; false:
# systemctl failed.
sockets_on() {
	_so=$(lim systemctl show -p Id -p ActiveState -p Listen -- '*.socket' 2>/dev/null < /dev/null) || return 1
	printf '%s\n' "$_so" |
		sed -n 's/$/ /;H;/^ $/!{$!d;};x;s/\n/ /g;/ ActiveState=active /p;s/.*//;x'
}

# units_reload: daemon-reload when unit files changed; after a file step in
# /etc also for the generators, which read files there: U_MOVED, the active
# sockets that listen elsewhere since (ssh.socket's port from sshd_config).
units_reload() {
	U_MOVED= _rl_e=${ETC:-0} _rl_ok=1
	[ "$NO_UNITS" = 0 ] || _rl_e=0
	[ "$U_RELOAD$_rl_e" != 00 ] || return 0
	[ $_rl_e = 0 ] || _rl_was=$(sockets_on) || _rl_ok=0
	if ! lim systemctl daemon-reload > /dev/null 2>&1 < /dev/null; then
		say "units: daemon-reload failed"
		U_BAD=1
	elif [ "$U_RELOAD" = 1 ]; then
		say "units: daemon-reload done (unit files changed)"
	fi
	[ $_rl_e = 1 ] || return 0
	_rl_now=$(sockets_on) && [ $_rl_ok = 1 ] || { say "units: restart (the sockets whose addresses changed) failed: systemctl show failed"; U_BAD=1; return 0; }
	[ -z "$_rl_was" ] || [ -z "$_rl_now" ] || U_MOVED=$(printf '%s\n' "$_rl_was" | grep -vxF -e "$_rl_now" | sed -n 's/.* Id=\([^ ]*\) .*/\1/p')
}

# units_run PHASE
units_run() {
	[ "$NUA" -gt 0 ] || [ "$U_RELOAD" = 1 ] || [ "$1${ETC:-0}" = post1 ] || [ -n "$U_LEFT" ] || { [ "$1" = pre ] || failed_left ""; return 0; }
	if ! units_on; then
		[ "$1" = pre ] && [ "$NUA" -gt 0 ] && say "units: not handled: PID 1 is not systemd, or no systemctl"
		return 0
	fi
	[ "$1" = pre ] || units_reload
	if [ "$1" = pre ]; then U_BEGAN=$(units_on_now); else units_again "active again after the files"; fi
	_ur_n=0
	while [ $_ur_n -lt "$NUA" ]; do
		unit_act $_ur_n
		_ur_n=$((_ur_n + 1))
		[ "$UP" = "$1" ] || continue
		[ "$UV" != stop ] || ! unit_down || continue
		[ "$UV" != reset-failed ] || unit_failed || continue
		[ "$UV$BOOT_CHANGED" != start0 ] || ! unit_up || { U_AGAIN="$U_AGAIN $UN "; continue; }
		[ "$UV" != restart ] || restart_due || continue
		if [ "$NO_UNITS" = 1 ]; then
			say "units: not done (--no-units): $UV $UN ($UR)"
			case $UV$UA in reset-failed1 | start* | restart*) U_STARTED="$U_STARTED $UN " ;; esac
			continue
		fi
		case $UV in
		reset-failed)
			unit_do reset-failed
			[ "$UA" = 0 ] || { UR=$WAS_UP; unit_do start && U_STARTED="$U_STARTED $UN "; }
			;;
		stop)
			# After a reboot only a unit whose file goes (UA): the boot may
			# have started it from the session's links.
			[ "$BOOT_CHANGED" = 1 ] && [ "$UA" = 0 ] && continue
			unit_do stop
			;;
		start)
			[ "$BOOT_CHANGED" = 1 ] && continue
			unit_do start && U_STARTED="$U_STARTED $UN "
			;;
		restart)
			# (systemd refuses a unit that hit its start limit.)
			unit_failed && unit_do reset-failed
			unit_do restart && U_STARTED="$U_STARTED $UN "
			;;
		*)
			# Enablement: the links the session left are there (and those
			# before it are not): put them back.
			links_are "$UW" && links_gone "$UH" && continue
			if ! links_are "$UH" || ! links_gone "$UW"; then
				say "units: $UV $UN not done: its links changed after the session"
				continue
			fi
			_ur_l=$(unit_has)
			if [ "$UT" = 1 ]; then unit_do "$UV" --runtime; else unit_do "$UV"; fi && unit_fix "$_ur_l" || continue
			[ "$BOOT_CHANGED" = 1 ] || continue
			# Another boot: the unit follows the enablement put back.
			_ur_r=$UR
			UR="its enablement went back"
			case $UV in
			disable | mask) unit_down || unit_do stop ;;
			enable) unit_up || { unit_do start && U_STARTED="$U_STARTED $UN "; } ;;
			esac
			UR=$_ur_r
			;;
		esac
	done
	[ "$1" = post ] || units_again "started again by another unit"
	if [ "$1" = post ]; then
		for UN in $U_MOVED; do
			case " $U_STARTED " in *" $UN "*) continue ;; esac
			UR="it listens elsewhere since the files are back"
			unit_do restart && U_STARTED="$U_STARTED $UN "
		done
		units_along
		printf '%s' "$U_LEFT" | while IFS= read -r _ur_l; do
			_ur_u=${_ur_l#units: }
			case "$_ur_l$U_STARTED" in *": stopped during the session, "*" ${_ur_u%%: *} "*) ;; *) say "$_ur_l" ;; esac
		done
		failed_left ""
		[ "$BOOT_CHANGED" = 1 ] && [ "$NUA" -gt 0 ] && say "units: the host rebooted since the session: active states were not compared"
	fi
	return 0
}

mark_stepped() {
	[ "$STEPPED" = 1 ] && return 0
	STEPPED=1
	[ -n "${RTX_DIR:-}" ] || return 0
	printf 'v=1\nboot=%s\nby=rollback.sh\nat=%s\n' "$_m_boot" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | tx_file stepped && return 0
	warn "cannot write $RTX_DIR/stepped durably: a boot part would not know that a file changed in this boot; no file is changed"
	exit 1
}

# tx_file NAME: stdin as the file NAME of the rollback's transaction
# directory, durable (temp name, sync, rename, sync of the directory),
# else 1: not written, or it may be gone after a crash.
tx_file() {
	cat > "$RTX_DIR/.$1.tmp" &&
		syncp "$RTX_DIR/.$1.tmp" &&
		mv -f -T -- "$RTX_DIR/.$1.tmp" "$RTX_DIR/$1" &&
		syncp "$RTX_DIR" && return 0
	rm -f -- "$RTX_DIR/.$1.tmp"
	return 1
}

# mark_boot NAME: the boot a mark of the rollback names (stepped, rebooted).
mark_boot() { sed -n 's/^boot=//p' "$RTX_DIR/$1" 2> /dev/null; }

# unit_links: at boot (R1) the enablement the session changed goes back
# as link files, the boot after them applies it: a link the session left
# (UH) is removed while it is as it left it, a link from before (UW) is
# made where the name is free. Links in /run are left (the reboot
# discards them). One changed after the session is left, reported.
unit_links() {
	LINKS_DONE=1
	[ "$NUA" -gt 0 ] || return 0
	_uk_n=0
	while [ $_uk_n -lt "$NUA" ]; do
		ua_$_uk_n
		_uk_n=$((_uk_n + 1))
		case $UV in enable | disable | mask | unmask) ;; *) continue ;; esac
		[ "$UT" = 1 ] && continue
		if [ "$NO_UNITS" = 1 ]; then
			say "units: not done (--no-units): $UV $UN ($UR)"
			continue
		fi
		_uk_ch=0 _uk_left= _uk_bad=
		_uk_l=$UH
		while [ -n "$_uk_l" ]; do
			_uk_x=${_uk_l%%"$NL"*}
			_uk_l=${_uk_l#*"$NL"}
			_uk_p=${_uk_x%% *} _uk_t=${_uk_x#* }
			case $_uk_p in /run/*) continue ;; esac
			[ -L "$_uk_p" ] || continue
			if [ "$(readlink -- "$_uk_p")" != "$_uk_t" ]; then
				_uk_left="$_uk_left $_uk_p"
				continue
			fi
			mark_stepped
			keep_dir "${_uk_p%/*}"
			rm -f -- "$_uk_p" || { _uk_bad="cannot remove $_uk_p"; break; }
			_uk_ch=$((_uk_ch + 1))
		done
		_uk_l=$UW
		while [ -z "$_uk_bad" ] && [ -n "$_uk_l" ]; do
			_uk_x=${_uk_l%%"$NL"*}
			_uk_l=${_uk_l#*"$NL"}
			_uk_p=${_uk_x%% *} _uk_t=${_uk_x#* }
			case $_uk_p in /run/*) continue ;; esac
			if [ -L "$_uk_p" ]; then
				[ "$(readlink -- "$_uk_p")" = "$_uk_t" ] || _uk_left="$_uk_left $_uk_p"
				continue
			fi
			if [ -e "$_uk_p" ]; then
				_uk_left="$_uk_left $_uk_p"
				continue
			fi
			mark_stepped
			if [ -d "${_uk_p%/*}" ]; then keep_dir "${_uk_p%/*}"; else keep_dir "${_uk_p%/*/*}"; fi
			{ mkdir -p -- "${_uk_p%/*}" && ln -s -- "$_uk_t" "$_uk_p"; } || { _uk_bad="cannot make $_uk_p"; break; }
			_uk_ch=$((_uk_ch + 1))
		done
		if [ -n "$_uk_bad" ]; then
			say "units: $UV $UN failed: $_uk_bad"
			U_BAD=1 U_FAIL="the enablement of $UN was not put back ($_uk_bad)"
		elif [ -n "$_uk_left" ]; then
			say "units: $UV $UN not done: its links changed after the session:$_uk_left"
			U_BAD=1
		elif [ $_uk_ch -gt 0 ]; then
			say "units: $(past "$UV") $UN as files ($UR): $_uk_ch link$(plural $_uk_ch) changed; the next boot applies them"
		fi
	done
	sync_all
}

# needs_passphrase: R5, as bootsplit.needsPassphrase (the same cases:
# src/rollback/crypttab_cases.txt, test/e2e/scenarios/rb-crypttab.sh).
# 0 and NP_WHY when a disk may wait for a typed passphrase at boot (when
# in doubt: yes); 1 when none does. NP_CRYPTTAB and NP_CMDLINE (tests)
# stand for /etc/crypttab and /proc/cmdline.
needs_passphrase() {
	NP_WHY=
	_np_c=${NP_CMDLINE-$(cat /proc/cmdline 2> /dev/null)}
	for _np_t in $_np_c; do
		case $_np_t in
		luks=no | rd.luks=no | luks=0 | rd.luks=0) ;;
		luks.* | rd.luks.* | luks=* | rd.luks=*)
			NP_WHY="the kernel command line names encrypted disks ($_np_t)"
			return 0
			;;
		esac
	done
	_np_f=${NP_CRYPTTAB-/etc/crypttab}
	[ -e "$_np_f" ] || return 1
	if ! _np_x=$(cat -- "$_np_f" 2> /dev/null); then
		NP_WHY="/etc/crypttab cannot be read"
		return 0
	fi
	_np_cr=$(printf '\r')
	_np_n=0
	while IFS= read -r _np_l; do
		_np_n=$((_np_n + 1))
		_np_l=${_np_l%"$_np_cr"}
		set -- $_np_l
		[ $# -gt 0 ] || continue
		case $1 in '#'*) continue ;; esac
		if [ $# -lt 2 ] || [ $# -gt 4 ]; then
			NP_WHY="/etc/crypttab line $_np_n does not parse"
			return 0
		fi
		_np_o=${4-}
		case ",$_np_o," in *,noauto,*) continue ;; esac
		case ",$_np_o," in
		*,keyscript=* | *,tpm2-device=* | *,fido2-device=* | *,pkcs11-uri=*)
			NP_WHY="$1 in /etc/crypttab may ask for a passphrase ($_np_o)"
			return 0
			;;
		esac
		case ${3-} in
		'' | - | none)
			NP_WHY="$1 in /etc/crypttab has no key file: it asks for a passphrase"
			return 0
			;;
		/*:* | [!/]*)
			NP_WHY="$1 in /etc/crypttab: key file $3 is not a plain absolute path"
			return 0
			;;
		esac
		if [ ! -e "$3" ]; then
			NP_WHY="$1 in /etc/crypttab: key file $3 is missing"
			return 0
		fi
	done << NPEOF
$_np_x
NPEOF
	return 1
}

# boot_end (--at-boot, R2', R5): a boot in which this rollback changed
# something (`stepped`) did not start from the restored files: it ends in
# a full reboot, at most two per rollback (`rebooted`: the boots they were
# requested in, synced before each request), exit 6: the late unit
# requests it. Not made (R5) when a step failed (a person
# continues the rollback: the marker removed, exit 4, no `completed`) or
# a disk waits for a typed passphrase (the marker stays: a person's reboot
# completes it, exit 4). Changed again after both reboots: the rollback
# ends with exceptions, a person decides (_m_rc=4, the run finishes).
# Recorded in `needs_person` (reason), said with wall and in the journal.
# A clean boot (nothing changed in it): returns, the run finishes.
boot_end() {
	[ -n "${RTX_DIR:-}" ] || return 0
	# A boot in which the session ran did not start from its files.
	[ "$BOOT_CHANGED" = 1 ] || return 0
	_be_bs=$(sed -n 's/^boots=//p' "$RTX_DIR/rebooted" 2> /dev/null)
	[ -n "$_be_bs" ] || _be_bs=$(mark_boot rebooted)
	# A record that cannot be read: no reboot more (it could be a loop).
	[ -z "$_be_bs" ] && unreadable "$RTX_DIR/rebooted" && _be_bs="not-known its-record-cannot-be-read"
	_be_n=0 _be_last=
	for _be_b in $_be_bs; do _be_n=$((_be_n + 1)) _be_last=$_be_b; done
	if [ -n "$_be_last" ] && [ "$_be_last" = "$_m_boot" ]; then
		say "boot: a reboot requested in this boot is under way: requested again"
		exit 6
	fi
	# One that cannot be read: it did.
	[ "$(mark_boot stepped)" = "$_m_boot" ] || unreadable "$RTX_DIR/stepped" || return 0
	if [ $_be_n -ge 2 ]; then
		_be_why="the rollback changed something again in this boot, after its 2 reboots (requested in boots $_be_bs): something that survives the restore changes it; no further reboot"
		needs_person_why limit
		say "boot: $_be_why; what this boot set up may be that change: a person decides"
		_be_l="hostgraph: rollback of $SHORT: $_be_why; a person is needed"
		printf '%s\n' "$_be_l" | wall 2> /dev/null
		has logger && logger -t hostgraph -- "$_be_l" 2> /dev/null
		_m_rc=4
		return 0
	fi
	_be_why=
	if [ -n "${U_FAIL:-}" ]; then
		# A reboot would not finish it: a person continues the rollback.
		_be_why=$U_FAIL
		# Without the record the marker stays: the next boot says it again.
		if needs_person_why failed; then
			rm -f -- "$PENDING" && syncp "${PENDING%/*}"
		else
			say "marker kept: $PENDING"
		fi
		_be_l="hostgraph: rollback of $SHORT: not rebooted: $_be_why; a person is needed: '$(hg_cmd)' (or sh $0) continues it"
		say "boot: this boot started before the rollback had put the files back, and it did not reboot: $_be_why; a person is needed: '$(hg_cmd)' continues it, then a reboot completes it"
		printf '%s\n' "$_be_l" | wall 2> /dev/null
		has logger && logger -t hostgraph -- "$_be_l" 2> /dev/null
		trap - EXIT
		exit 4
	fi
	if needs_passphrase; then
		_be_why=$NP_WHY
	else
		_be_new=$_m_boot
		[ -n "$_be_bs" ] && _be_new="$_be_bs $_m_boot"
		if printf 'v=2\nboots=%s\nboot=%s\nby=rollback.sh\nat=%s\n' "$_be_new" "$_m_boot" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | tx_file rebooted; then
			say "boot: the rollback changed files in this boot, which started before they were back: the machine reboots ($((_be_n + 1)) of at most 2), and the boot parts after it finish the rollback"
			exit 6
		fi
		_be_why="cannot write $RTX_DIR/rebooted"
	fi
	needs_person_why reboot
	_be_l="hostgraph: rollback of $SHORT: the files are back, not rebooted: $_be_why; a person is needed: a reboot completes it"
	say "boot: this boot started before the rollback had put the files back, and it did not reboot: $_be_why; a reboot completes the rollback"
	printf '%s\n' "$_be_l" | wall 2> /dev/null
	has logger && logger -t hostgraph -- "$_be_l" 2> /dev/null
	trap - EXIT
	exit 4
}

# needs_person_why REASON: the rollback's `needs_person` record with
# REASON (reboot, failed, limit) and _be_why, durable.
needs_person_why() {
	printf 'v=1\nby=rollback.sh\nreason=%s\nboot=%s\nwhy=%s\nat=%s\n' "$1" "$_m_boot" "$_be_why" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | tx_file needs_person && return 0
	warn "cannot write $RTX_DIR/needs_person"
	return 1
}

# finish_pending STATUS EXIT DONE ALREADY SKIPPED VERIFIED: the rollback
# the marker stands for is finished. Its transaction (never the session's)
# gets a `completed` record, so Hostgraph shows it finished, then the
# marker goes. Without the record the marker stays: `hostgraph recover`
# (or this script again) finishes it.
# pkg_left_report: the package part left (unattended, D17): said, and
# the run ends with exceptions (exit 4).
pkg_left_report() {
	[ -n "$PKG_LEFT" ] || return 0
	say "packages: $PKG_LEFT: the package steps and the files they cover were left; \`hostgraph rollback $SHORT\` (or this script) finishes the package part"
	PK_BAD=1
}

# pending_exit CODE (the EXIT trap of a --pending run): a stop (1: a
# failed step, 2: a refusal, 3: conflicts) needs a person. Recorded in the
# rollback's `needs_person` file, the marker removed: the boot does not
# repeat it; `hostgraph rollback TX` (or this script) continues the same
# rollback. `hostgraph list` shows it.
pending_exit() {
	[ -z "${GOT_SIG:-}" ] || return 0
	case $1 in 1 | 2 | 3) ;; *) return 0 ;; esac
	[ -n "$PENDING" ] && [ -f "$PENDING" ] || return 0
	pending_rtx || return 0
	[ -f "$RTX_DIR/completed" ] && return 0
	if printf 'v=1\nby=rollback.sh\nexit_code=%s\nat=%s\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" | tx_file needs_person; then
		rm -f -- "$PENDING" && syncp "${PENDING%/*}" &&
			warn "a person is needed (exit $1): the pending marker $PENDING was removed so the boot does not repeat this; sh $0 or '$(hg_cmd)' continues it"
	else
		warn "cannot write $RTX_DIR/needs_person; marker kept"
	fi
	return 0
}

finish_pending() {
	[ -n "$PENDING$RTX_DIR" ] || return 0
	if ! pending_rtx; then
		warn "$PENDING names no rollback transaction of $TX; marker kept"
		return 0
	fi
	_fp_d=$RTX_DIR
	# The end, after the last change: in seconds, and in nanoseconds where
	# date has %N (a later rollback trusts only ctimes clearly before it).
	_fp_ns=$(date -u +%s%N 2>/dev/null) || _fp_ns=
	case $_fp_ns in '' | *[!0-9]*) _fp_ns= ;; esac
	if ! {
		printf 'v=1\nby=rollback.sh\nstatus=%s\nexit_code=%s\nend=%s\nend_ns=%s\ndone=%s\nalready=%s\nskipped=%s\nverified=%s\n' \
			"$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_fp_ns" "$3" "$4" "$5" "$6" > "$_fp_d/.completed.tmp" &&
			syncp "$_fp_d/.completed.tmp" &&
			mv -f -T -- "$_fp_d/.completed.tmp" "$_fp_d/completed" &&
			syncp "$_fp_d"
	}; then
		rm -f -- "$_fp_d/.completed.tmp"
		warn "cannot write $_fp_d/completed${PENDING:+; marker kept}"
		return 0
	fi
	say "recorded the end in $_fp_d/completed"
	[ -n "$PENDING" ] || { rm -f -- "$_fp_d/needs_person"; return 0; }
	rm -f -- "$PENDING" && syncp "${PENDING%/*}" && say "removed the pending marker $PENDING"
	return 0
}

main "$@"
