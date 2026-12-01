#!/usr/bin/env bash
set -euo pipefail

# If a pinentry program has not already been specified via the
# PINENTRY_TMUX_PROGRAM environment variable, look within the path for an
# executable named "pinentry".
if [[ -z "${PINENTRY_TMUX_PROGRAM:-}" ]]; then
	while read -r pinentry_program; do
		if [[ "$pinentry_program" = "$0" || ! -x "$pinentry_program" ]]; then
			continue
		fi

		PINENTRY_TMUX_PROGRAM="$pinentry_program"
		break
	done < <(which -a pinentry)
fi

# -----------------------------------------------------------------------------
# Popup: run the real pinentry and forward its input and output to the caller
# pinentry-tmux process.
# -----------------------------------------------------------------------------
if [[ -n "${PINENTRY_TMUX_CALLER:-}" ]]; then
	exec 1>"$PINENTRY_TMUX_STDOUT" 0<"$PINENTRY_TMUX_STDIN"
	unset TMUX_TMPDIR TMUX

	# Tell the original pinentry-tmux to cancel on SIGINT.
	trap 'kill -USR1 "$PINENTRY_TMUX_CALLER"' INT

	# Force the TTY type to xterm for compatibility.
	"$PINENTRY_TMUX_PROGRAM" --ttyname="$(tty)" --ttytype=xterm
	exit
fi

# -----------------------------------------------------------------------------
# pinentry-tmux
# -----------------------------------------------------------------------------

# If we're not running in a pane, call the original pinentry directly.
if ! tmux display-message -p "#{client_name}" &>/dev/null; then
	exec "$PINENTRY_TMUX_PROGRAM" "$@"
fi

# Make a pair of FIFOs to communicate with the popup.
fifodir=$(mktemp -d)
PINENTRY_TMUX_STDOUT="$fifodir/r2t.sock"
PINENTRY_TMUX_STDIN="$fifodir/t2r.sock"
mkfifo "$PINENTRY_TMUX_STDOUT" "$PINENTRY_TMUX_STDIN"

cleanup() {
	rm -rf "$fifodir"

	if [[ -n "${pid_popup:-}" ]] && kill -0 "$pid_popup" &>/dev/null; then
		tmux display-popup -C
	fi

	if [[ -n "${pid_in_sock:-}" ]] && kill -0 "$pid_in_sock" &>/dev/null; then
		kill -INT "$pid_in_sock"
	fi

	echo "BYE"
}

abort() {
	echo "ERR 83886179 Operation cancelled <Pinentry-Tmux>"
	exit 1
}

trap abort USR1
trap cleanup EXIT INT

# Forward the popup's output to STDOUT.
cat <"$PINENTRY_TMUX_STDIN" &
pid_in_sock=$!

# Create the popup, forwarding all environment variables to it.
{
	envs=()
	while read -r envvar; do
		envs+=(-e "$envvar")
	done < <(env)

	tmux display-popup -E \
		"${envs[@]}" \
		-e "PINENTRY_TMUX_CALLER=$$" \
		-e "PINENTRY_TMUX_STDIN=$PINENTRY_TMUX_STDOUT" \
		-e "PINENTRY_TMUX_STDOUT=$PINENTRY_TMUX_STDIN" \
		-T "[ pinentry-tmux ]" \
		-B \
		-w 78 \
		-h 18 \
		"$0"
} &>/dev/null &
pid_popup=$!

# Forward STDIN to the popup.
# A couple options need to be intercepted for this to work properly.
exec 3>"$PINENTRY_TMUX_STDOUT"
while IFS='' read -r line; do
	case "$line" in
		"OPTION ttyname="*) echo "OK" ;;
		"GETINFO flavor"*) echo "D pinentry-tmux"; echo "OK" ;;
		*) printf '%s\n' "$line" >&3 ;;
	esac
done

# Wait for the real pinentry to finish.
wait "$pid_in_sock"
