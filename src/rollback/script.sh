
# ===================================================================
# The same in every rollback.sh: the transaction's data is above.
#
# How it works: the plan above was made by Hostgraph from the event log.
# Every step is conditional: it runs only when the host is in the state
# the session left (or it is already done). Pass 1 checks every step as
# the steps before it would leave the host, changing nothing; with a
# conflict it stops there (exit 3) unless --skip-conflicts or --force.
# Pass 2 checks each step again right before it runs it. A rerun after an
# interruption finds the steps already done and goes on (no log of its
# own). Then every step that ran is checked again (verified).
#
# Conventions: POSIX sh (dash, bash); GNU coreutils or uutils; sed, grep,
# sort; getfattr/setfattr and lsattr/chattr when present. Helper
# variables carry a per-function prefix (POSIX sh has no local variables).
# ===================================================================

set -u
set -f
umask 077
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
has() { command -v "$1" >/dev/null 2>&1; }
dirof() { DIR=${1%/*}; [ -n "$DIR" ] || DIR=/; }

usage() {
	say "usage: sh rollback.sh [--dry-run] [--skip-conflicts | --force]"
	say "  undo Hostgraph transaction $SHORT ($TX) without Hostgraph"
	say "  --dry-run         check every step, change nothing"
	say "  --skip-conflicts  run every step that does not depend on a conflict"
	say "  --force           also overwrite changes made after the session where that is safe"
	say "  --pending MARKER  finish an interrupted 'hostgraph rollback' (the boot unit's fallback)"
	say "exit: 0 done, 1 error (run it again), 2 refused, 3 conflicts (nothing changed),"
	say "      4 finished with steps skipped, not verified or not fully restored"
}

# ------------------------------------------------------------ tools

tools() {
	for _t_c in stat touch sha256sum readlink mv rm chown chmod mkdir mkfifo ln cat sync \
		base64 mktemp cut tr fold sort sed grep wc id date; do
		has "$_t_c" || refuse "needs $_t_c"
	done
	HAVE_XA=0
	has getfattr && has setfattr && HAVE_XA=1
	HAVE_FL=0
	has lsattr && has chattr && HAVE_FL=1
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

# st PATH: the object at PATH itself (a symlink is not followed); false if
# there is none. Sets S_KIND S_MODE S_UID S_GID S_SIZE S_NLINK S_INO, the
# times S_MT S_CT S_BT as `stat -c %y` prints them, and S_MNT.
st() {
	[ -e "$1" ] || [ -L "$1" ] || return 1
	_st=$(stat -c '%f %u %g %s %h %i|%y|%z|%w|%m' -- "$1" 2>/dev/null) || return 1
	_st_a=${_st%%|*}
	_st=${_st#*|}
	S_MT=${_st%%|*}
	_st=${_st#*|}
	S_CT=${_st%%|*}
	_st=${_st#*|}
	S_BT=${_st%%|*}
	S_MNT=${_st#*|}
	set -- $_st_a
	_st_m=$((0x$1))
	S_UID=$2 S_GID=$3 S_SIZE=$4 S_NLINK=$5 S_INO=$6
	S_MODE=$((_st_m & 4095))
	case $((_st_m & 61440)) in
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
	_ns=${1%/*}
	while [ -n "$_ns" ]; do
		[ -L "$_ns" ] && return 1
		_ns=${_ns%/*}
	done
	return 0
}

sha() { sha256sum < "$1" 2>/dev/null | cut -c1-64; }

# lnk PATH: LNK, the target of symlink PATH (exact, newlines included).
lnk() {
	_l=$(readlink -n -- "$1" 2>/dev/null; printf x)
	LNK=${_l%x}
}

# xa_lines PATH: its xattrs as "name=base64" lines, sorted by name.
xa_lines() {
	getfattr -h -d -m - -e base64 --absolute-names -- "$1" 2>/dev/null |
		sed -n 's/^\([^=]*\)=0s\(.*\)$/\1=\2/p' | sort -t '=' -k1,1
}

# xa_list PATH SKIP: xa_lines without the names in SKIP (one per line).
xa_list() {
	xa_lines "$1" | while IFS= read -r _xl; do
		if [ -n "$2" ] && printf '%s\n' "$2" | grep -Fqx -- "${_xl%%=*}"; then continue; fi
		printf '%s\n' "$_xl"
	done
}

# xa_hash PATH: sha256 over its xattrs as Hostgraph hashes them for
# `final` (sorted by name: name, NUL, length as 4 bytes little-endian,
# value).
xa_hash() {
	xa_lines "$1" | while IFS= read -r _xh; do
		_xh_v=${_xh#*=}
		_xh_n=$(printf '%s' "$_xh_v" | base64 -d | wc -c)
		_xh_n=$((_xh_n))
		printf '%s' "${_xh%%=*}"
		printf '\000'
		printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $((_xh_n & 255)) $((_xh_n >> 8 & 255)) $((_xh_n >> 16 & 255)) $((_xh_n >> 24 & 255)))"
		printf '%s' "$_xh_v" | base64 -d
	done | sha256sum | cut -c1-64
}

# fl PATH MASK: FL, its flags as lsattr letters within MASK, sorted.
fl() {
	_fl=$(lsattr -d -- "$1" 2>/dev/null) || { FL=; return 1; }
	_fl=${_fl%% *}
	FL=$(printf '%s' "$_fl" | tr -cd "$2" | fold -w1 | sort | tr -d '\n')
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
	_pj=$(lsattr -dp -- "$1" 2>/dev/null) || { PROJ=; return 1; }
	set -- $_pj
	PROJ=$1
}

gen() {
	_gn=$(lsattr -dv -- "$1" 2>/dev/null) || { GEN=; return 1; }
	set -- $_gn
	GEN=$1
}

# ------------------------------------------------------------ the plan's view

# res PATH N: PATH as the steps before step N that run would leave it
# (pass 1); while acting, the host itself. R=live (RP the live path),
# absent, or virt (RO: the object a step put there).
res() {
	R=live
	RP=$1
	[ "$OVERLAY" = 1 ] || return 0
	_r=$2
	while [ "$_r" -gt 0 ]; do
		_r=$((_r - 1))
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
	absent) L=absent; return 0 ;;
	virt) L=virt; LO=$RO; return 0 ;;
	esac
	LP=$RP
	if ! nosym "$LP"; then
		conflict_ "a directory on the path is now a symlink" 0
		return 1
	fi
	if st "$LP"; then L=live; else L=absent; fi
	return 0
}

ob() { o_$1; }

# holds OBJ: L is object OBJ (its identity: inode, birth time, mount point).
holds() {
	case $L in
	virt) [ "$LO" = "$1" ]; return ;;
	live) ;;
	*) return 1 ;;
	esac
	eval "_h=\${W_$1-}"
	if [ -n "$_h" ]; then
		[ "$_h" = "$S_INO|$S_BT|$S_MNT" ]
		return
	fi
	ob "$1"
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
	eval "W_$2=\$S_INO'|'\$S_BT'|'\$S_MNT"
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
		[ "$(sha "$LP")" = "$E_SHA" ] || { WHY=content; return 0; }
	elif [ "$S_KIND" = file ] && [ -n "$E_SIZE" ] && [ "$E_SIZE" != "$S_SIZE" ]; then
		WHY=size
		return 0
	fi
	if [ -n "$E_LINK" ]; then
		lnk "$LP"
		[ "$LNK" = "$E_LINK" ] || { WHY="link target"; return 0; }
	fi
	if [ $HAVE_XA = 1 ]; then
		if [ "$E_XAR" = 1 ] && [ "$(xa_list "$LP" "$E_XAU")" != "$E_XA" ]; then WHY=xattrs; return 0; fi
		if [ -n "$E_XAH" ] && [ "$(xa_hash "$LP")" != "$E_XAH" ]; then WHY=xattrs; return 0; fi
	fi
	if [ $HAVE_FL = 1 ]; then
		if [ "$E_FLR" = 1 ]; then
			fl "$LP" "$2" || { WHY=flags; return 0; }
			[ "$FL" = "$(printf '%s' "$E_FL" | tr -cd "$2")" ] || { WHY=flags; return 0; }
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
	if [ "$FS" = 1 ]; then
		E_KIND=$FK E_MODE=$FMODE E_UID=$FUID E_GID=$FGID E_SHA=$FSHA E_SIZE=$FSIZE E_LINK=$FLINK
		E_XAR=0 E_XA= E_XAU= E_XAH=$FXAH E_FLR=$FFLR E_FL=$FFL E_PROJ=$FPROJ E_MTS=$FMTS
		# Not a directory's mtime: earlier steps change entries.
		_fd_mt=1
		[ "$S_KIND" = dir ] && _fd_mt=0
		differs $_fd_mt "$FFLM"
		return
	fi
	[ "$HAS_FINAL" = 1 ] && return 1
	# A crashed session: anything changed at or after its last event.
	if [ $HAVE_NS = 0 ]; then
		WHY="changed after the session's last event? (cannot tell: this stat does not print nanoseconds; --force if not)"
		return 0
	fi
	expr "x$S_CT" \>= "x$CT_THR" >/dev/null || return 1
	if [ "$ATEND" = 1 ]; then
		WHY="changed at or after the session's last event, which changed it too (cannot tell which; --force if it was the session)"
	else
		WHY="changed after the session's last event"
	fi
	return 0
}

# changed_after WHAT: the reason, with the ctime of the live object.
changed_after() {
	case $1 in
	"changed "*) printf '%s (ctime %s UTC)' "$1" "${S_CT%.*}" ;;
	*) printf '%s changed after the session (ctime %s UTC)' "$1" "${S_CT%.*}" ;;
	esac
}

# ------------------------------------------------------------ checks

done_() { V=done; WHY=$1; }
ready_() { V=ready; WHY=; }
conflict_() { V=conflict; WHY=$1; FC=$2; }

load() { eval "K=\$K_$1 P=\$P_$1 F=\$F_$1 O=\$O_$1 X=\$X_$1 Y=\$Y_$1 G=\$G_$1 RF=\$RF_$1"; }

related() {
	[ "$1" = "$2" ] && return 0
	case $2 in "$1"/*) return 0 ;; esac
	case $1 in "$2"/*) return 0 ;; esac
	return 1
}

# blocked_by N PATH: BLK, an earlier step at, above or beneath PATH that
# does not run: what blocks step N is its leftover.
blocked_by() {
	_bb=$1
	while [ "$_bb" -gt 0 ]; do
		_bb=$((_bb - 1))
		eval "_bb_v=\$V_$_bb _bb_p=\$P_$_bb _bb_f=\$F_$_bb"
		case $_bb_v in conflict | skipped | failed) ;; *) continue ;; esac
		if related "$_bb_p" "$2" || { [ -n "$_bb_f" ] && related "$_bb_f" "$2"; }; then
			BLK=$_bb
			return 0
		fi
	done
	return 1
}

depends_on() {
	eval "_do_v=\$V_$1 _do_p=\$P_$1"
	if [ "$_do_v" = conflict ]; then
		conflict_ "depends on the conflict at $_do_p" 0
	else
		conflict_ "depends on the step not run at $_do_p" 0
	fi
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
	_lp=$(($1 + 1))
	while [ "$_lp" -lt "$NSTEPS" ]; do
		eval "_lp_k=\$K_$_lp _lp_p=\$P_$_lp _lp_o=\$O_$_lp _lp_y=\$Y_$_lp"
		_lp=$((_lp + 1))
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

# foreign_entry PATH N: FE, an entry of directory PATH (live LP) that no
# earlier step removes or moves away.
foreign_entry() {
	_fe_d=$LP
	set +f
	for _fe in "$_fe_d"/* "$_fe_d"/.[!.]* "$_fe_d"/..?*; do
		[ -e "$_fe" ] || [ -L "$_fe" ] || continue
		_fe_n=${_fe##*/}
		case $_fe_n in
		.hostgraph-rb-xchg-*) ;;
		.hostgraph-rb-*) continue ;; # a leftover of an interrupted rollback, removed first
		esac
		res "$1/$_fe_n" "$2"
		if [ "$R" != absent ]; then
			set -f
			FE=$_fe_n
			return 0
		fi
	done
	set -f
	# Objects earlier steps put beneath it.
	_fe_j=0
	while [ "$_fe_j" -lt "$2" ]; do
		eval "_fe_v=\$V_$_fe_j _fe_k=\$K_$_fe_j _fe_p=\$P_$_fe_j"
		_fe_j=$((_fe_j + 1))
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
	if [ "$L" = absent ]; then conflict_ "missing (removed after the session)" 1; return 0; fi
	if ! holds "$O"; then
		if orig_differs "$O"; then conflict_ "replaced by another file after the session" 1; else done_ ""; fi
		return 0
	fi
	orig_differs "$O" || { done_ ""; return 0; }
	if final_differs "$O"; then conflict_ "$(changed_after "$WHY")" 1; return 0; fi
	ready_
}

chk_recreate() {
	look "$P" "$1" || return 0
	if [ "$L" != absent ]; then
		orig_differs "$O" || { done_ ""; return 0; }
		if blocked_by "$1" "$P"; then depends_on "$BLK"; return 0; fi
		conflict_ "exists (created after the session)" 1
		return 0
	fi
	if at_start "$1" "$O"; then done_ ""; return 0; fi
	need_parent "$1" "$P" || return 0
	ready_
}

chk_replace() {
	look "$P" "$1" || return 0
	if holds "$X"; then
		if final_differs "$X"; then conflict_ "$(changed_after "$WHY")" 1; else ready_; fi
		return 0
	fi
	if [ "$L" != absent ]; then
		orig_differs "$O" || { done_ ""; return 0; }
		conflict_ "replaced by another file after the session" 1
		return 0
	fi
	if at_start "$1" "$O"; then done_ ""; return 0; fi
	need_parent "$1" "$P" || return 0
	conflict_ "missing (removed after the session)" 1
}

chk_move() {
	look "$P" "$1" || return 0
	_cm_to=$L _cm_toh=0 _cm_tox=0
	holds "$O" && _cm_toh=1
	[ -n "$X" ] && holds "$X" && _cm_tox=1
	look "$F" "$1" || return 0
	_cm_fromh=0
	holds "$O" && _cm_fromh=1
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
		[ $_cm_tox = 1 ] && { ready_; return 0; }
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
	_gl=$NSTEPS
	while [ "$_gl" -gt $(($1 + 1)) ]; do
		_gl=$((_gl - 1))
		eval "_gl_k=\$K_$_gl _gl_o=\$O_$_gl _gl_p=\$P_$_gl"
		[ "$_gl_o" = "$2" ] || continue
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
	done
	return 1
}

# at_start N OBJ: OBJ, and every directory above it that the plan puts
# back, are where they were when the session started. The plan replays the
# session backwards, so a rerun finds an object that went back through
# several steps neither where an intermediate step takes it from nor where
# it puts it.
at_start() {
	eval "_as_p=\${ST_$2-}"
	[ -n "$_as_p" ] || return 1
	is_back "$1" "$_as_p" "$2" || return 1
	_as_d=$_as_p
	while :; do
		case $_as_d in
		*/?*) _as_d=${_as_d%/*} ;;
		*) break ;;
		esac
		[ -n "$_as_d" ] || break
		for _as_o in $STARTS; do
			eval "_as_q=\$ST_$_as_o"
			[ "$_as_q" = "$_as_d" ] || continue
			is_back "$1" "$_as_d" "$_as_o" || return 1
		done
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
	_ib=0
	while [ $_ib -lt $NSTEPS ]; do
		eval "_ib_p=\$P_$_ib _ib_f=\$F_$_ib _ib_o=\$O_$_ib _ib_x=\$X_$_ib _ib_y=\$Y_$_ib"
		_ib=$((_ib + 1))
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

chk_remove() {
	look "$P" "$1" || return 0
	[ "$L" = absent ] && { done_ ""; return 0; }
	if ! holds "$O"; then
		# The session's object is gone from this name; what is there now
		# is never removed.
		if later_put_holds "$1" "$P"; then
			done_ ""
		elif ob "$O" && [ "$FS" = 1 ] && look "$P" "$1" && ! final_differs "$O" && same_dir_as_left "$1"; then
			# Hostgraph knows the copies rollbacks of other transactions put
			# back; this script does not read them. A copy of what the
			# session left is likely one: never skipped without a word.
			conflict_ "another object, the same as the session left it (put back by another rollback?); --force removes it" 1
		else
			done_ "the session's object is gone; another one is there now (kept)"
		fi
		return 0
	fi
	[ "$K" = unlink ] && { ready_; return 0; }
	ob "$O"
	if [ "$OK" = dir ]; then
		if foreign_entry "$P" "$1"; then
			if blocked_by "$1" "$P/$FE"; then
				depends_on "$BLK"
			else
				conflict_ "directory holds $FE, not from the session (kept)" 0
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

# same_dir_as_left N: the directory holding step N's name is the one that
# held it when the session ended (PD_N), or the session did not know it. A
# directory moved back in its place holds its own entries.
same_dir_as_left() {
	eval "_sd=\$PD_$1"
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
	eval "_ct=\$T_$1"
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
	V= WHY= FC=0
	if [ -n "$RF" ]; then conflict_ "$RF" 0; return 0; fi
	chk_$K "$1"
}

# decide_times: for every `times` step, whether its directory is, where the
# session left it, unchanged since then (T_n empty), judged before any
# step runs; else why its times are kept.
decide_times() {
	for _dt in $TIMES_STEPS; do
		load "$_dt"
		eval "_dt_e=\$E_$_dt"
		_dt_why=
		if [ $HAVE_NS = 0 ]; then
			_dt_why="left alone: this stat does not print nanoseconds"
		elif [ -z "$_dt_e" ] || ! nosym "$_dt_e" || ! st "$_dt_e"; then
			_dt_why="not found where the session left it; its times are kept"
		else
			L=live LP=$_dt_e
			if ! holds "$O"; then
				_dt_why="not the directory the session changed; its times are kept"
			else
				ob "$O"
				if [ "$FS" = 1 ]; then
					if [ "$S_MT" != "$FMTS" ] || [ "$S_CT" != "$FCTS" ]; then
						_dt_why=$(changed_after "changed after the session; its times are kept")
					fi
				elif [ "$HAS_FINAL" = 1 ]; then
					_dt_why="its state at session end is not recorded; its times are kept"
				elif expr "x$S_CT" \>= "x$CT_THR" >/dev/null; then
					_dt_why=$(changed_after "changed at or after the session's last event; its times are kept")
				fi
			fi
		fi
		eval "T_$_dt=\$_dt_why"
	done
}

# ------------------------------------------------------------ actions
# Each returns 0 (done), 1 (error: stop; ACT_ERR) or 2 (skip; ACT_ERR).

not_restored() { NOTREST="$NOTREST  $1  ($2)
"; }

# blob SHA: BLOB, the saved original, checked against its hash.
blob() {
	BLOB=$UNDO/${1%"${1#??}"}/$1
	[ -f "$BLOB" ] || { ACT_ERR="saved original is missing"; return 2; }
	[ "$(sha "$BLOB")" = "$1" ] || { ACT_ERR="saved original is corrupted (hash mismatch); nothing written"; return 2; }
	return 0
}

# keep_dir DIR: the directory's times before this run first changes it,
# put back after the last change (KN records: path, inode, mount, times).
keep_dir() {
	[ $HAVE_NS = 1 ] || return 0
	nosym "$1" && st "$1" || return 0
	_kd=0
	while [ "$_kd" -lt "$KN" ]; do
		eval "_kd_i=\$KI_$_kd _kd_m=\$KD_$_kd"
		[ "$_kd_i" = "$S_INO" ] && [ "$_kd_m" = "$S_MNT" ] && return 0
		_kd=$((_kd + 1))
	done
	_kd_a=$(stat -c %x -- "$1" 2>/dev/null) || return 0
	eval "KP_$KN=\$1 KI_$KN=\$S_INO KD_$KN=\$S_MNT KM_$KN=\$S_MT KA_$KN=\$_kd_a"
	KN=$((KN + 1))
}

# rebase_kept FROM TO [swap]: kept directories moved with a rename.
rebase_kept() {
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
	if ! xa_list "$1" "$OXAU" | while IFS= read -r _sx; do
		printf '%s\n' "$OXAN" | grep -Fqx -- "${_sx%%=*}" && continue
		setfattr -h -x "${_sx%%=*}" -- "$1" || exit 1
	done; then
		ACT_ERR="remove an extended attribute of $1: failed"
		return 1
	fi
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
		if [ -n "$(printf '%s' "$OFL" | tr -cd "$FLMASK_NOIA")" ] || { [ -n "$OPROJ" ] && [ "$OPROJ" != 0 ]; }; then
			not_restored "$1" "inode flags or project id: no chattr"
		fi
		return 0
	fi
	if [ -n "$OPROJ" ] && proj "$1" && [ "$PROJ" != "$OPROJ" ]; then
		chattr -p "$OPROJ" -- "$1" || { ACT_ERR="set project id of $1: failed"; return 1; }
	fi
	[ "$OFLR" = 1 ] || return 0
	fl "$1" "$FLMASK_NOIA" || return 0
	_sf_want=$(printf '%s' "$OFL" | tr -cd "$FLMASK_NOIA")
	[ "$FL" = "$_sf_want" ] && return 0
	_sf_args= _sf_l=$FLMASK_NOIA
	while [ -n "$_sf_l" ]; do
		_sf_c=${_sf_l%"${_sf_l#?}"}
		_sf_l=${_sf_l#?}
		case $_sf_want in *"$_sf_c"*) _sf_w=1 ;; *) _sf_w=0 ;; esac
		case $FL in *"$_sf_c"*) _sf_h=1 ;; *) _sf_h=0 ;; esac
		[ $_sf_w = $_sf_h ] && continue
		if [ $_sf_w = 1 ]; then _sf_args="$_sf_args +$_sf_c"; else _sf_args="$_sf_args -$_sf_c"; fi
	done
	chattr $_sf_args -- "$1" || { ACT_ERR="set flags of $1: failed"; return 1; }
	return 0
}

# apply_meta PATH OBJ FLAGS [NAME]: owner, mode, xattrs, times of OBJ's
# original; then (FLAGS 1) its flags. NAME: what PATH (a temp) becomes.
apply_meta() {
	ob "$2"
	chown -h -- "$OUID:$OGID" "$1" || { ACT_ERR="chown $1: failed"; return 1; }
	if [ "$OK" != symlink ] && [ -n "$OMODE" ]; then
		chmod -- "$(printf '0%04o' "$OMODE")" "$1" || { ACT_ERR="chmod $1: failed"; return 1; }
	fi
	set_xattrs "$1" "$2" "${4:-$1}" || return 1
	ob "$2"
	settimes "$1" "$OAT" "$OMT" || { ACT_ERR="set times of $1: failed"; return 1; }
	if [ "$3" = 1 ]; then set_flags "$1" "$2" || return 1; fi
	return 0
}

# settimes PATH ATIME MTIME: (epoch seconds, as recorded) on PATH itself;
# an empty time is left as it is.
settimes() {
	if [ -n "$2" ]; then touch -h -a -d "@$2" -- "$1" || return 1; fi
	if [ -n "$3" ]; then touch -h -m -d "@$3" -- "$1" || return 1; fi
	return 0
}

rm_temp() { [ -d "$1" ] && [ ! -L "$1" ] && rmdir -- "$1" 2>/dev/null || rm -f -- "$1" 2>/dev/null; }

# put_orig N PATH OBJ OVER: OBJ's original, written next to PATH under a
# temp name and renamed into place (over what is there when OVER is 1).
put_orig() {
	ob "$3"
	if [ "$OK" = file ]; then blob "$OSHA" || return; fi
	dirof "$2"
	_po_d=$DIR
	keep_dir "$_po_d"
	_po_t=$_po_d/.hostgraph-rb-$1-sh$$
	ob "$3"
	case $OK in
	file) (set -C && cat -- "$BLOB" > "$_po_t") 2>/dev/null && sync -- "$_po_t" ;;
	symlink) ln -s -- "$OLINK" "$_po_t" ;;
	fifo) mkfifo -m 600 -- "$_po_t" ;;
	dir) mkdir -m 700 -- "$_po_t" ;;
	*) false ;;
	esac || { ACT_ERR="cannot create $_po_t (a $OK)"; rm_temp "$_po_t"; return 1; }
	apply_meta "$_po_t" "$3" 0 "$2" || { rm_temp "$_po_t"; return 1; }
	[ "$4" = 1 ] && clear_ia "$2"
	if [ "$4" = 1 ]; then mv -f -T -- "$_po_t" "$2"; else mv -T -- "$_po_t" "$2"; fi ||
		{ ACT_ERR="rename into $2: failed"; rm_temp "$_po_t"; return 1; }
	sync -- "$_po_d"
	ob "$3"
	if [ "$OK" != dir ]; then set_flags "$2" "$3" || return 1; fi # directories: at the end
	learn "$2" "$3"
	return 0
}

# in_place N PATH OBJ: OBJ's original content written into the file at
# PATH (other hard links share it, or it is a mount point).
in_place() {
	ob "$3"
	blob "$OSHA" || return
	clear_ia "$2"
	cat -- "$BLOB" > "$2" || { ACT_ERR="write $2: failed"; return 1; }
	sync -- "$2"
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
		[ "$(sha "$LP")" = "$OSHA" ] || _ar_cd=1
	fi
	_ar_fo=0
	[ "$V" = conflict ] && ! holds "$O" && _ar_fo=1
	if [ $_ar_cd = 0 ] && [ $_ar_fo = 0 ]; then
		clear_ia "$P"
		apply_meta "$P" "$O" 1
		return
	fi
	ob "$O"
	if [ "$_ar_k" = file ] && [ "$OK" = file ]; then
		# Other names share the inode (they get the content back too), or
		# a mount point (cannot be renamed over): in place.
		if { [ "$_ar_n" -gt 1 ] && [ $_ar_fo = 0 ]; } || [ "$_ar_mnt" = "$P" ]; then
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
	sync -- "$_am_d1"
	sync -- "$_am_d2"
	rebase_kept "$F" "$P"
}

act_exchange() {
	dirof "$P"
	_ax_d1=$DIR
	dirof "$F"
	_ax_d2=$DIR
	keep_dir "$_ax_d1"
	keep_dir "$_ax_d2"
	xchg_temp "$1"
	eval "_ax_s=\$XS_$1"
	if [ "$_ax_s" = 0 ] && has exch; then
		exch -- "$P" "$F" || { ACT_ERR="exchange $P <-> $F: failed"; return 1; }
	else
		# No atomic exchange in coreutils: through a temp name, the same
		# for every run, so a rerun finds an interrupted exchange (XS_N:
		# 1, the first rename done; 2, the second too).
		if [ "$_ax_s" = 0 ]; then
			mv -T -- "$P" "$XT" || { ACT_ERR="exchange $P <-> $F: failed"; return 1; }
			sync -- "$_ax_d1"
		fi
		if [ "$_ax_s" != 2 ]; then
			mv -T -- "$F" "$P" || { ACT_ERR="exchange $P <-> $F: failed; what was at $P is at $XT (run it again)"; return 1; }
			sync -- "$_ax_d1"
			sync -- "$_ax_d2"
		fi
		mv -T -- "$XT" "$F" || { ACT_ERR="exchange $P <-> $F: failed; what goes to $F is at $XT (run it again)"; return 1; }
	fi
	sync -- "$_ax_d1"
	sync -- "$_ax_d2"
	rebase_kept "$P" "$F" swap
}

act_remove() {
	ob "$O"
	_ae_k=$OK
	dirof "$P"
	_ae_d=$DIR
	keep_dir "$_ae_d"
	clear_ia "$P"
	if [ "$K" = remove ] && [ "$_ae_k" = dir ]; then rmdir -- "$P"; else rm -f -- "$P"; fi ||
		{ ACT_ERR="remove $P: failed"; return 1; }
	sync -- "$_ae_d"
}
act_unlink() { act_remove "$@"; }

act_unflag() {
	chattr -i -a -- "$P" || { ACT_ERR="clear flags of $P: failed"; return 1; }
	sync -- "$P"
}

act_flag() {
	_af=
	if [ $((G & 16)) != 0 ]; then _af="+i"; else _af="-i"; fi
	if [ $((G & 32)) != 0 ]; then _af="$_af +a"; else _af="$_af -a"; fi
	chattr $_af -- "$P" || { ACT_ERR="set flags of $P: failed"; return 1; }
	sync -- "$P"
}

act_times() {
	ob "$O"
	if ! settimes "$P" "$OTAT" "$OTMT" 2>/dev/null; then
		ACT_ERR="the directory is immutable or append-only (not planned to be cleared); its times are kept"
		return 2
	fi
	sync -- "$P"
}

act_keep() { return 0; }

act() {
	load "$1"
	ACT_ERR=
	act_$K "$1"
}

# end_times: directories whose entries this run changed and that no times
# step restored get the times they had before its first change to them;
# then recreated directories get their original times (and flags other
# than immutable/append-only), deepest first.
end_times() {
	[ "$ENDED" = 1 ] && return 0
	ENDED=1
	_et=0
	while [ "$_et" -lt "$KN" ]; do
		eval "_et_p=\$KP_$_et _et_i=\$KI_$_et _et_d=\$KD_$_et _et_m=\$KM_$_et _et_a=\$KA_$_et"
		_et=$((_et + 1))
		skip_times "$_et_p" && continue
		nosym "$_et_p" && st "$_et_p" || continue
		[ "$S_INO" = "$_et_i" ] && [ "$S_MNT" = "$_et_d" ] || continue
		[ "$S_MT" = "$_et_m" ] && continue
		touch -h -a -d "$_et_a" -- "$_et_p" 2>/dev/null && touch -h -m -d "$_et_m" -- "$_et_p" 2>/dev/null &&
			sync -- "$_et_p"
	done
	for _et_n in $RECDIRS; do
		eval "_et_v=\$V_$_et_n _et_p=\$P_$_et_n _et_o=\$O_$_et_n"
		case $_et_v in ran | forced | done) ;; *) continue ;; esac
		ob "$_et_o"
		[ -n "$OTMT" ] || continue
		settimes "$_et_p" "$OTAT" "$OTMT" 2>/dev/null
		set_flags "$_et_p" "$_et_o" || ACT_ERR=
	done
	return 0
}

# skip_times PATH: a recreated directory or one a times step restored.
skip_times() {
	for _st_n in $RECDIRS; do
		eval "_st_v=\$V_$_st_n _st_p=\$P_$_st_n"
		case $_st_v in ran | forced | done) [ "$_st_p" = "$1" ] && return 0 ;; esac
	done
	for _st_n in $TIMES_STEPS; do
		eval "_st_v=\$V_$_st_n _st_p=\$P_$_st_n"
		case $_st_v in ran | forced) [ "$_st_p" = "$1" ] && return 0 ;; esac
	done
	return 1
}

# clean_temps: temp names an interrupted rollback left in the directories
# of the plan's steps (originals not yet renamed into place: copies).
clean_temps() {
	_ct_n=0
	while [ "$_ct_n" -lt "$NSTEPS" ]; do
		eval "_ct_p=\$P_$_ct_n"
		_ct_n=$((_ct_n + 1))
		dirof "$_ct_p"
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
	eval "_ln=\$D_$1"
	tag "$2" "$3" "${4-}"
	say "  $_ln$TAG"
}

plural() { [ "$1" = 1 ] || printf s; }

# ------------------------------------------------------------ main

main() {
	DRY=0 MODE=stop PENDING= _m_modes=0
	while [ $# -gt 0 ]; do
		case $1 in
		--dry-run) DRY=1 ;;
		--skip-conflicts) MODE=skip _m_modes=$((_m_modes + 1)) ;;
		--force) MODE=force _m_modes=$((_m_modes + 1)) ;;
		--pending)
			[ $# -gt 1 ] || { usage >&2; exit 2; }
			shift
			PENDING=$1
			;;
		--to) refuse "--to is not available yet (phase 2, step 7); only a full rollback is" ;;
		-h | --help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
		esac
		shift
	done
	[ $_m_modes -le 1 ] || { usage >&2; exit 2; }
	[ "$(id -u)" = 0 ] || refuse "must run as root"
	tools
	case $0 in */*) _m_here=${0%/*} ;; *) _m_here=. ;; esac
	UNDO=$STATE_DIR/tx/$TX/undo
	[ -n "$_m_here" ] && [ -d "$_m_here/undo" ] && UNDO=$_m_here/undo

	# A Hostgraph rollback of this transaction that did not finish has a
	# pending marker; `hostgraph recover` finishes it (or this script with
	# --pending, when the binary is gone).
	if [ -n "$PENDING" ]; then
		[ -f "$PENDING" ] && grep -qx "rolls_back=$TX" "$PENDING" ||
			refuse "$PENDING is not a pending rollback of $TX"
		# Go on as the interrupted rollback started, unless told otherwise
		# (like `hostgraph rollback TX` again).
		if [ $_m_modes = 0 ]; then
			case $(sed -n 's/^conflicts=//p' "$PENDING") in
			skip_conflicts) MODE=skip ;;
			force) MODE=force ;;
			esac
			[ "$MODE" = stop ] || say "conflicts: as the interrupted rollback started (--$([ "$MODE" = skip ] && echo skip-conflicts || echo force))"
		fi
	else
		set +f
		for _m_p in "$PENDING_DIR"/*; do
			[ -f "$_m_p" ] || continue
			if grep -qx "rolls_back=$TX" "$_m_p"; then
				set -f
				refuse "a rollback of $SHORT by hostgraph did not finish ($_m_p): run 'hostgraph recover'; without the hostgraph binary: sh $0 --pending $_m_p"
			fi
		done
		set -f
	fi

	if [ -n "$REFUSED" ]; then refuse "rollback of $TX refused: $REFUSED"; fi
	if [ $DRY = 1 ]; then _m_w="rollback plan for"; else _m_w="rolling back"; fi
	say "$_m_w $SHORT ($TITLE): $NSTEPS action$(plural "$NSTEPS"), by rollback.sh"
	tool_notes
	left

	_m_n=0
	while [ $_m_n -lt "$NSTEPS" ]; do
		eval "V_$_m_n= T_$_m_n= RW_$_m_n= XS_$_m_n=0"
		_m_n=$((_m_n + 1))
	done
	KN=0 NOTREST= CLEARED=0 ENDED=0 STRICT=0
	decide_times

	# Pass 1: every step as the steps before it would leave the host.
	OVERLAY=1
	_m_conf=0 _m_forceable=0 _m_todo=0 _m_done=0 _m_n=0
	while [ $_m_n -lt "$NSTEPS" ]; do
		check $_m_n
		case $V in
		done) _m_done=$((_m_done + 1)) ;;
		ready) _m_todo=$((_m_todo + 1)) ;;
		conflict)
			if [ $MODE = force ] && [ "$FC" = 1 ]; then
				V=forced
				_m_todo=$((_m_todo + 1))
			else
				_m_conf=$((_m_conf + 1))
				[ "$FC" = 1 ] && _m_forceable=$((_m_forceable + 1))
			fi
			;;
		esac
		eval "V_$_m_n=\$V W1_$_m_n=\$WHY FC_$_m_n=\$FC"
		_m_n=$((_m_n + 1))
	done
	if [ $DRY = 1 ] || { [ $_m_conf -gt 0 ] && [ $MODE = stop ]; } || [ $_m_todo = 0 ]; then
		_m_n=0
		while [ $_m_n -lt "$NSTEPS" ]; do
			eval "_m_v=\$V_$_m_n _m_y=\$W1_$_m_n _m_f=\$FC_$_m_n"
			_m_u=
			[ "$_m_f" = 1 ] || _m_u=1
			if [ $DRY = 1 ]; then
				line $_m_n "$_m_v" "$_m_y" $_m_u
			else
				case $_m_v in conflict | forced) line $_m_n "$_m_v" "$_m_y" $_m_u ;; esac
			fi
			_m_n=$((_m_n + 1))
		done
		if [ $_m_conf -gt 0 ] && [ $DRY = 0 ]; then
			say "stopped before changing anything: $_m_conf conflict$(plural $_m_conf), $_m_forceable can be forced."
			say "  --skip-conflicts runs every step that does not depend on a conflict; --force also overwrites those that can be forced"
			exit 3
		fi
		if [ $DRY = 1 ]; then
			say "dry run: $_m_todo to do, $_m_done already done, $_m_conf conflict$(plural $_m_conf); nothing changed"
			[ $_m_conf -gt 0 ] && exit 3
			exit 0
		fi
		say "nothing to do: every step is already done"
		finish_pending finished 0 0 "$_m_done" 0 0
		exit 0
	fi

	# Pass 2: each step checked again against the host, then run.
	OVERLAY=0
	clean_temps
	_m_ran=0 _m_already=0 _m_skipped=0 _m_n=0
	while [ $_m_n -lt "$NSTEPS" ]; do
		load $_m_n
		[ "$K" = flag ] && end_times
		check $_m_n
		_m_v=$V _m_y=$WHY
		case $V in
		done)
			eval "V_$_m_n=done RW_$_m_n=\$_m_y"
			_m_already=$((_m_already + 1))
			line $_m_n done "$_m_y"
			;;
		conflict)
			if [ $MODE = force ] && [ "$FC" = 1 ]; then
				_m_v=forced
			else
				eval "V_$_m_n=skipped"
				_m_skipped=$((_m_skipped + 1))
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
			if [ $_m_rc = 0 ]; then
				[ $CLEARED = 1 ] && _m_y="$_m_y${_m_y:+; }immutable/append-only cleared"
				if [ "$_m_v" = forced ]; then
					eval "V_$_m_n=forced"
					line $_m_n forced "$_m_y"
				else
					eval "V_$_m_n=ran"
					line $_m_n ran "$_m_y"
				fi
				_m_ran=$((_m_ran + 1))
			elif [ $_m_rc = 2 ]; then
				eval "V_$_m_n=skipped"
				_m_skipped=$((_m_skipped + 1))
				line $_m_n skipped "$ACT_ERR" 1
			else
				eval "V_$_m_n=failed"
				line $_m_n failed "${ACT_ERR:-error}"
				say "stopped at a failed step: $_m_ran done, $_m_already already done, $_m_skipped skipped; run it again to go on"
				exit 1
			fi
		fi
		_m_n=$((_m_n + 1))
	done
	end_times

	verify
	if [ -n "$NOTREST" ]; then
		say "not fully restored:"
		printf '%s' "$NOTREST"
	fi
	if [ -n "$BAD" ]; then
		say "verification found differences:"
		printf '%s' "$BAD"
	fi
	_m_w="rolled back"
	_m_rc=0
	if [ $_m_skipped -gt 0 ] || [ -n "$BAD" ] || [ -n "$NOTREST" ]; then
		_m_w="rolled back with exceptions"
		_m_rc=4
	fi
	say "$_m_w $SHORT: $_m_ran step$(plural $_m_ran) done, $_m_already already done, $_m_skipped skipped; $VER path$(plural $VER) verified"
	if [ $_m_rc = 0 ]; then _m_st=finished; else _m_st=incomplete; fi
	finish_pending $_m_st $_m_rc "$_m_ran" "$_m_already" "$_m_skipped" "$VER"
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
		eval "_vf_v=\$V_$_vf_n _vf_k=\$K_$_vf_n _vf_o=\$O_$_vf_n _vf_y=\$Y_$_vf_n"
		_vf_n=$((_vf_n + 1))
		for _vf_x in $_vf_o $_vf_y; do
			case $_vf_v in ran | done | forced) ;; *) eval "VOK_$_vf_x=0" ;; esac
			case $_vf_k in restore | recreate | replace) eval "VCC_$_vf_x=1" ;; esac
		done
	done
	for _vf_o in $STARTS; do
		eval "_vf_ok=\$VOK_$_vf_o _vf_cc=\$VCC_$_vf_o _vf_p=\$ST_$_vf_o"
		[ "$_vf_ok" = 1 ] || continue
		if ! look "$_vf_p" 0; then bad "$_vf_p" "cannot examine"; continue; fi
		if ! holds "$_vf_o"; then
			if ! { [ "$_vf_cc" = 1 ] && [ "$L" != absent ] && ! orig_differs "$_vf_o"; }; then
				if [ "$L" = absent ]; then bad "$_vf_p" missing; else bad "$_vf_p" "another object is there"; fi
				continue
			fi
		fi
		if [ "$_vf_cc" = 1 ] && orig_differs "$_vf_o"; then
			bad "$_vf_p" "$WHY differs from the original"
			continue
		fi
		VER=$((VER + 1))
	done
	# Directory times put back (or found as the original already).
	for _vf_n in $TIMES_STEPS; do
		eval "_vf_v=\$V_$_vf_n _vf_w=\$RW_$_vf_n _vf_p=\$P_$_vf_n _vf_o=\$O_$_vf_n"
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
		eval "_vf_v=\$V_$_vf_n _vf_k=\$K_$_vf_n _vf_o=\$O_$_vf_n _vf_p=\$P_$_vf_n"
		_vf_n=$((_vf_n + 1))
		case $_vf_k in remove | unlink) ;; *) continue ;; esac
		case $_vf_v in ran | done | forced) ;; *) continue ;; esac
		look "$_vf_p" 0 || continue
		if holds "$_vf_o"; then bad "$_vf_p" "still there"; else VER=$((VER + 1)); fi
	done
}

bad() { BAD="$BAD  $1: $2
"; }

# finish_pending STATUS EXIT DONE ALREADY SKIPPED VERIFIED: the rollback
# the marker stands for is finished. Its transaction (never the session's)
# gets a `completed` record, so Hostgraph shows it finished, then the
# marker goes. Without the record the marker stays: `hostgraph recover`
# (or this script again) finishes it.
finish_pending() {
	[ -n "$PENDING" ] || return 0
	_fp_r=$(sed -n 's/^rollback=//p' "$PENDING")
	_fp_s=$(sed -n 's/^state_dir=//p' "$PENDING")
	_fp_d=$_fp_s/tx/$_fp_r
	case $_fp_r in
	"" | */* | . | .. | "$TX") _fp_d= ;;
	esac
	if [ -z "$_fp_d" ] || [ ! -f "$_fp_d/meta.json" ] ||
		! grep -Eq '"kind": ?"rollback"' "$_fp_d/meta.json" ||
		! grep -Eq "\"rolls_back\": ?\"$TX\"" "$_fp_d/meta.json"; then
		warn "$PENDING names no rollback transaction of $TX; marker kept"
		return 0
	fi
	if ! {
		printf 'v=1\nby=rollback.sh\nstatus=%s\nexit_code=%s\nend=%s\ndone=%s\nalready=%s\nskipped=%s\nverified=%s\n' \
			"$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$3" "$4" "$5" "$6" > "$_fp_d/.completed.tmp" &&
			sync -- "$_fp_d/.completed.tmp" &&
			mv -f -T -- "$_fp_d/.completed.tmp" "$_fp_d/completed" &&
			sync -- "$_fp_d"
	}; then
		rm -f -- "$_fp_d/.completed.tmp"
		warn "cannot write $_fp_d/completed; marker kept"
		return 0
	fi
	say "recorded the end in $_fp_d/completed"
	rm -f -- "$PENDING" && sync -- "${PENDING%/*}" && say "removed the pending marker $PENDING"
	return 0
}

main "$@"
