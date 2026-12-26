#!/bin/sh
set -eu
helper="${1:-$HOME/Applications/Claude Switch.app}/Contents/Helpers/ClaudeCLI"
case "$helper" in /*) ;; *) helper="$PWD/$helper" ;; esac
command="$HOME/.local/bin/claude"
test -x "$helper" || { echo "לא נמצא כלי המסוף באפליקציה." >&2; exit 1; }
"$helper" --claude-switch-check-install
mkdir -p "$HOME/.local/bin"
if [ -L "$command" ]; then
    original=$(readlink "$command")
    [ "$original" != "$helper" ] || exit 0
    ln -s "$original" "$command.before-switch-$(date +%Y%m%d-%H%M%S)"
elif [ -e "$command" ]; then
    echo "הפקודה הקיימת אינה קישור. ההתקנה נעצרה." >&2
    exit 1
fi
ln -s "$helper" "$command.switch-$$"
mv -fh "$command.switch-$$" "$command"
