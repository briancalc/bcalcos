#!/bin/bash
#
# BcalcOS Action Center privileged helper.
#
# Invoked once per user action through:
#   pkexec /usr/lib/bcalcos-welcome/action-helper.sh <verb> [args...]
# so the polkit authentication prompt appears exactly once per action.
#
# This script runs as root. It must stay root-owned and mode 755
# (pkexec refuses programs that are not root-owned or are
# group/other-writable). Every argument is validated before use.
# The create-user password arrives on stdin only and must never
# appear in a command line, argument, or environment variable.

set -u
umask 022

export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive

APT_GET=/usr/bin/apt-get
USERADD=/usr/sbin/useradd
CHPASSWD=/usr/sbin/chpasswd
USERDEL=/usr/sbin/userdel
SERVICE=/usr/sbin/service
KEYBOARD_FILE=/etc/default/keyboard

# Keep unattended apt runs from stopping on conffile prompts.
APT_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

STAGED_DIR=/usr/share/bcalcosbrand/librewolfrepo
STAGED_KEYRING=librewolf-archive-keyring.gpg
STAGED_SOURCES=librewolf.sources
LIVE_KEYRING=/usr/share/keyrings/librewolf-archive-keyring.gpg
LIVE_SOURCES=/etc/apt/sources.list.d/librewolf.sources

QEMU_PACKAGES=(
	qemu-system-x86
	qemu-utils
	libvirt-daemon-system
	libvirt-clients
	virt-manager
	bridge-utils
)

# Must stay synchronized with the values in KEYBOARD_LAYOUTS in bcalcos_welcome.
VALID_LAYOUTS="us gb fr de es it pt nl ru ar in jp cn kr"

usage() {
	echo "usage: $0 <install <pkg> | remove <pkg> | update | create-user <user> [fullname] | keyboard <layout> | librewolf-install | librewolf-remove | qemu-install | qemu-remove>" >&2
	exit 2
}

die() {
	local message=$1
	local code=${2:-1}
	echo "action-helper: $message" >&2
	exit "$code"
}

is_valid_package() {
	[ ${#1} -gt 0 ] && [ ${#1} -le 100 ] || return 1
	case $1 in
		*[!A-Za-z0-9.+-]*) return 1 ;;
	esac
	return 0
}

is_valid_username() {
	[ ${#1} -gt 0 ] && [ ${#1} -le 32 ] || return 1
	case $1 in
		-*|*[!a-z0-9_-]*) return 1 ;;
	esac
	return 0
}

is_valid_layout() {
	case " $VALID_LAYOUTS " in
		*" $1 "*) return 0 ;;
	esac
	return 1
}

verb_install() {
	is_valid_package "$1" || die "invalid package name" 2
	$APT_GET update || exit $?
	$APT_GET "${APT_OPTS[@]}" install -y "$1" || exit $?
}

verb_remove() {
	is_valid_package "$1" || die "invalid package name" 2
	$APT_GET "${APT_OPTS[@]}" remove -y "$1"
	local rc=$?
	# Autoremove is best-effort: its failure must not report the
	# removal itself as failed.
	$APT_GET autoremove -y || true
	exit $rc
}

verb_update() {
	$APT_GET update || exit $?
	$APT_GET "${APT_OPTS[@]}" upgrade -y || exit $?
}

verb_create_user() {
	local username=$1
	local fullname=${2:-}
	is_valid_username "$username" || die "invalid username" 2
	case $fullname in
		*$'\n'*|*$'\r'*) die "invalid full name" 2 ;;
	esac

	local line
	IFS= read -r line || die "no password line received on stdin" 2
	case $line in
		"$username":*) ;;
		*) die "stdin line does not match the requested username" 2 ;;
	esac
	local password=${line#"$username":}

	if [ -n "$fullname" ]; then
		$USERADD -m -s /bin/bash -c "$fullname" "$username" || exit $?
	else
		$USERADD -m -s /bin/bash "$username" || exit $?
	fi

	if ! printf '%s:%s\n' "$username" "$password" | $CHPASSWD; then
		$USERDEL -r "$username" || true
		die "chpasswd failed; the new account was removed" 1
	fi
}

verb_keyboard() {
	local layout=$1
	is_valid_layout "$layout" || die "invalid layout code" 2
	[ -f "$KEYBOARD_FILE" ] || die "$KEYBOARD_FILE not found" 1
	if grep -q '^[[:space:]]*XKBLAYOUT=' "$KEYBOARD_FILE"; then
		# Replace only the XKBLAYOUT line, preserving leading
		# whitespace and every other line of the file.
		sed -i "s|^\\([[:space:]]*\\)XKBLAYOUT=.*|\\1XKBLAYOUT=\"$layout\"|" "$KEYBOARD_FILE" || exit $?
	else
		printf 'XKBLAYOUT="%s"\n' "$layout" >> "$KEYBOARD_FILE" || exit $?
	fi
}

verb_librewolf_install() {
	local staged_keyring=$STAGED_DIR/$STAGED_KEYRING
	local staged_sources=$STAGED_DIR/$STAGED_SOURCES
	[ -f "$staged_keyring" ] || die "staged keyring missing: $staged_keyring (run updates first)" 3
	[ -f "$staged_sources" ] || die "staged sources missing: $staged_sources (run updates first)" 3

	# Copy, never move: the staged originals stay in place and are
	# re-copied on every install to refresh repo churn.
	cp "$staged_keyring" "$LIVE_KEYRING" || exit $?
	chmod 644 "$LIVE_KEYRING" || exit $?
	cp "$staged_sources" "$LIVE_SOURCES" || exit $?
	chmod 644 "$LIVE_SOURCES" || exit $?

	$APT_GET update || exit $?
	$APT_GET "${APT_OPTS[@]}" install -y librewolf || exit $?
}

verb_librewolf_remove() {
	$APT_GET "${APT_OPTS[@]}" purge -y librewolf
	local rc=$?
	rm -f "$LIVE_KEYRING" "$LIVE_SOURCES"
	$APT_GET update || true
	exit $rc
}

verb_qemu_install() {
	$APT_GET update || exit $?
	$APT_GET "${APT_OPTS[@]}" install -y "${QEMU_PACKAGES[@]}" || exit $?
	$SERVICE libvirtd start || exit $?
}

verb_qemu_remove() {
	$SERVICE libvirtd stop || true
	$APT_GET "${APT_OPTS[@]}" remove -y "${QEMU_PACKAGES[@]}"
	local rc=$?
	$APT_GET autoremove -y || true
	exit $rc
}

main() {
	[ "$(id -u)" -eq 0 ] || die "must be run as root (via pkexec)" 1

	local verb=${1:-}
	shift || true

	case $verb in
		install)           [ $# -eq 1 ] || usage; verb_install "$1" ;;
		remove)            [ $# -eq 1 ] || usage; verb_remove "$1" ;;
		update)            [ $# -eq 0 ] || usage; verb_update ;;
		create-user)       [ $# -ge 1 ] && [ $# -le 2 ] || usage; verb_create_user "$1" "${2:-}" ;;
		keyboard)          [ $# -eq 1 ] || usage; verb_keyboard "$1" ;;
		librewolf-install) [ $# -eq 0 ] || usage; verb_librewolf_install ;;
		librewolf-remove)  [ $# -eq 0 ] || usage; verb_librewolf_remove ;;
		qemu-install)      [ $# -eq 0 ] || usage; verb_qemu_install ;;
		qemu-remove)       [ $# -eq 0 ] || usage; verb_qemu_remove ;;
		*) usage ;;
	esac
}

main "$@"
