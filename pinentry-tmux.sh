#!/usr/bin/env bash
set -euo pipefail

# If a pinentry program has not already been specified via the
# PINENTRY_TMUX_PROGRAM environment variable, look within the path for an
# executable named "pinentry-curses", then "pinentry".
if [[ -z "${PINENTRY_TMUX_PROGRAM:-}" ]]; then
	self=$(realpath -- "$0")
	while read -r pinentry_program; do
		if [[ ! -x "$pinentry_program" || "$(realpath -- "$pinentry_program")" = "$self" ]]; then
			continue
		fi

		PINENTRY_TMUX_PROGRAM="$pinentry_program"
		break
	done < <(which -a pinentry-curses pinentry)
fi

if [[ "${PINENTRY_TMUX_PROGRAM:-}" != /* || ! -x "$PINENTRY_TMUX_PROGRAM" ]]; then
	echo "pinentry-tmux: PINENTRY_TMUX_PROGRAM must be an absolute path to an executable" >&2
	exit 1
fi

# Inside the popup: run the real pinentry, with its input and output
# forwarded to the caller pinentry-tmux process.
if [[ -n "${PINENTRY_TMUX_CALLER:-}" ]]; then
	# Read the popup's tty before stdin is redirected to the FIFO.
	popup_tty=$(tty)
	exec 1>"$PINENTRY_TMUX_STDOUT" 0<"$PINENTRY_TMUX_STDIN"
	unset TMUX_TMPDIR TMUX

	# Tell the original pinentry-tmux to cancel on SIGINT.
	trap 'kill -USR1 "$PINENTRY_TMUX_CALLER"' INT

	# Force the TTY type to xterm for compatibility.
	"$PINENTRY_TMUX_PROGRAM" --ttyname="$popup_tty" --ttytype=xterm
	exit
fi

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
		tmux display-popup ${client:+-c "$client"} -C
	fi

	if [[ -n "${pid_in_sock:-}" ]] && kill -0 "$pid_in_sock" &>/dev/null; then
		kill -INT "$pid_in_sock"
	fi
}

abort() {
	echo "ERR 83886179 Operation cancelled <Pinentry-Tmux>"
	exit 1
}

trap abort USR1
trap cleanup EXIT INT

# Only forward variables the popup needs; the values appear in the tmux
# client's argv, which other local users can read.
forward_env=()
for name in TERM LANG HOME PATH GPG_TTY PINENTRY_USER_DATA DISPLAY \
	WAYLAND_DISPLAY XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS $(compgen -e LC_ || true); do
	if [[ -n "${!name+x}" ]]; then
		forward_env+=(-e "$name=${!name}")
	fi
done

start_popup() {
	local ttyname="$1"

	client=""
	if [[ -n "$ttyname" ]]; then
		client=$(tmux list-clients -F '#{client_tty} #{client_name}' |
			awk -v tty="$ttyname" '$1 == tty { print $2; exit }') || true
	fi

	{
		tmux display-popup -E \
			${client:+-c "$client"} \
			"${forward_env[@]}" \
			-e "PINENTRY_TMUX_PROGRAM=$PINENTRY_TMUX_PROGRAM" \
			-e "PINENTRY_TMUX_CALLER=$$" \
			-e "PINENTRY_TMUX_STDIN=$PINENTRY_TMUX_STDOUT" \
			-e "PINENTRY_TMUX_STDOUT=$PINENTRY_TMUX_STDIN" \
			-T "[ pinentry-tmux ]" \
			-B \
			-w 78 \
			-h 18 \
			"$0" || kill -USR1 $$
	} &>/dev/null &
	pid_popup=$!
}

# The popup needs the client tty from the OPTION lines, so answer them here
# and replay them to the real pinentry once the popup exists.
echo "OK Pleased to meet you"

buffered=()
ttyname=""
started=""
while IFS='' read -r line; do
	case "$line" in
		"OPTION ttyname="*)
			ttyname="${line#OPTION ttyname=}"
			echo "OK"
			continue
			;;
		"GETINFO flavor"*)
			printf 'D pinentry-tmux\nOK\n'
			continue
			;;
		OPTION*)
			if [[ -z "$started" ]]; then
				buffered+=("$line")
				echo "OK"
				continue
			fi
			;;
	esac

	if [[ -z "$started" ]]; then
		started=1
		start_popup "$ttyname"

		# Drop the real pinentry's greeting and its replies to replayed lines.
		{
			for ((i = 0; i <= ${#buffered[@]}; i++)); do
				IFS='' read -r _
			done
			cat
		} <"$PINENTRY_TMUX_STDIN" &
		pid_in_sock=$!

		# Read-write open so a dead popup cannot block this script.
		exec 3<>"$PINENTRY_TMUX_STDOUT"
		for buffered_line in ${buffered[@]+"${buffered[@]}"}; do
			printf '%s\n' "$buffered_line" >&3
		done
	fi

	printf '%s\n' "$line" >&3
done

if [[ -n "${pid_in_sock:-}" ]]; then
	wait "$pid_in_sock"
fi
