# Sourced by run.sh: the host's sshd is never the subject of a scenario
# (docs/phases/phase-3.md -> Risky work: no console, a broken sshd is a
# lost machine). Checked, not only agreed: run.sh notes the host's ssh
# units before each scenario and compares after it; a difference (a start,
# stop, restart or reload, by the scenario or by a rollback it runs)
# fails that scenario by name. A scenario that must touch them is in
# host-ssh-allowed with its reason: the change is then printed, not
# failed.
#
# InvocationID: a new one at every start. StateChangeTimestampMonotonic:
# also a reload (active -> reloading -> active) and a stop.
# HG_HOST_UNITS="UNIT..." checks other units (the proof of the check).
HOST_UNITS=${HG_HOST_UNITS:-ssh.service ssh.socket}

hostunits_take() { # one line per unit
    local u p
    for u in $HOST_UNITS; do
        p=$(systemctl show -p ActiveState -p InvocationID -p StateChangeTimestampMonotonic -p StateChangeTimestamp "$u" 2>&1) || p="unreadable: $p"
        echo "$u $(printf '%s' "$p" | tr '\n' ' ')"
    done
}

# hostunits_reason NAME: its reason in host-ssh-allowed ("NAME: REASON");
# false if it is not listed. A line without a reason lists nothing.
hostunits_reason() {
    sed -n "s/^$1: *\\(..*\\)$/\\1/p" "$E2E/host-ssh-allowed" | grep .
}
