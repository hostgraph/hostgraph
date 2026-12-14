# Hostgraph demo: nginx, a kernel tweak from a blog post, a typo, and one
# rollback that puts the machine back as it was.
#
# Recorded by demo/make.sh, which runs it in a work directory with DEMO_HOST
# set to the test machine's ssh alias, after `demo/node.sh prepare` there.
# Everything on screen runs for real on that machine. Hidden (Hide/Show):
# the ssh login, and typing "$TX" plus readline's shell-expand-line
# (Ctrl+Alt+E), which puts the session's real short id on the command line;
# the viewer sees the id appear at once instead of typed.

Output raw.mp4
Output transcript.txt

Require ssh

Set Shell bash
Set FontFamily "JetBrains Mono"
Set FontSize 28
Set Width 1920
Set Height 1080
Set Padding 32
Set Margin 28
Set MarginFill "#11111b"
Set BorderRadius 14
Set WindowBar Colorful
Set Theme "Catppuccin Mocha"
Set CursorBlink false
Set TypingSpeed 42ms
Set WaitTimeout 90s
# The demo shell's prompt is "# ", the session's "[hgr 3fa9c1] # " (trailing
# blanks are not part of the line VHS matches).
Set WaitPattern /^(\[hgr [0-9a-f]+\] )?#$/

# --- hidden: log in to the test machine as root with the demo shell
Hide
Type `ssh -t -o BatchMode=yes "$DEMO_HOST" 'HOME=/var/tmp/hg-demo/home exec bash -i'`
Enter
Wait+Line /^#$/
Type "clear"
Enter
Wait+Line /^#$/
Sleep 300ms
Show

Sleep 800ms
Type "hgr begin"
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 1.2s

Type "apt-get install -y nginx"
Sleep 300ms
Enter
Wait+Line@180s /^\[hgr [0-9a-f]+\] #$/
Sleep 1.5s

Type "curl -sSI localhost | head -1"
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 1.5s

Type "# tuning from a blog post"
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Type `printf 'net.core.somaxconn = 65535\nnet.ipv4.tcp_tw_reuse = 1\n' > /etc/sysctl.d/99-tuning.conf && sysctl -q --system`
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 1s

Type "sed -i 's/768;/65535/' /etc/nginx/nginx.conf"
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 500ms

Type "systemctl restart nginx"
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 2s

Type "curl -sSI localhost"
Sleep 300ms
Enter
Wait+Line /^\[hgr [0-9a-f]+\] #$/
Sleep 2s

Type "exit"
Sleep 300ms
Enter
Wait+Line /^#$/
Sleep 2s

# --- what the session did
Type "hostgraph show "
Hide
Type "$TX"
Ctrl+Alt+E
Sleep 300ms
Show
Sleep 400ms
Enter
Wait+Line /^#$/
Sleep 6s

# --- one command back
Type "hostgraph rollback "
Hide
Type "$TX"
Ctrl+Alt+E
Sleep 300ms
Show
Sleep 400ms
Enter
Wait+Line /^#$/
Sleep 3s

Type "curl -sSI localhost; dpkg -l nginx; sysctl net.core.somaxconn"
Sleep 300ms
Enter
Wait+Line /^#$/
Sleep 2.5s

Type `test/e2e/fingerprint.sh | diff /var/tmp/hg-demo/before.txt - && echo "host identical to before the session"`
Sleep 400ms
Enter
# (Not Wait+Screen for the line: the typed command contains the same text.
# make.sh checks the transcript for it as a line of its own.)
Wait+Line /^#$/
Sleep 3s
Screenshot poster.png

# --- hidden: leave the machine (node.sh finish cleans up)
Hide
Type "exit"
Enter
Sleep 500ms
