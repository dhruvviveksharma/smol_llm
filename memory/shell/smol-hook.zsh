# Smol shell hook (zsh): lets Smol remember which terminal commands you ran.
#
# OPT-IN. Nothing here runs until YOU add this line to ~/.zshrc (Smol never edits it):
#
#     source "<path to this file>"
#
# To turn it off again, delete that line (or just pause tracking in Smol's menu).
#
# What it records, per command you run in an interactive shell: the command text, the folder,
# the exit status, how long it took, and which terminal app. It writes one line to a private
# file in ~/Library/Application Support/Smol/ (folder mode 0700) that Smol reads and then deletes.
#
# What it never records:
#   * anything while Smol is not running, or while tracking is paused (the flag file below is gone)
#   * commands you start with a SPACE (the same convention as HISTCONTROL=ignorespace)
#   * commands that look like they carry a secret (the words below). Smol redacts what is left
#     once more on its side before storing it.
#
# It adds one small file append after each command and nothing else: no network, no subprocess.

[[ -o interactive ]] || return 0
(( ${+_smol_hook_loaded} )) && return 0
typeset -g _smol_hook_loaded=1

zmodload zsh/datetime 2>/dev/null || return 0     # for $EPOCHREALTIME

typeset -g _smol_dir="$HOME/Library/Application Support/Smol"
typeset -g _smol_inbox="$_smol_dir/shell-inbox.tsv"
typeset -g _smol_flag="$_smol_dir/shell-hook-enabled"
typeset -g _smol_cmd="" _smol_cwd="" _smol_start=0

# Commands containing any of these (case-insensitive) are dropped entirely.
typeset -g _smol_secret_re='(authorization|bearer |passw(or)?d|secret|api[_-]?key|access[_-]?key|private[_-]?key|token=|--token|credential)'

_smol_preexec() {
  _smol_cmd=""
  [[ -e $_smol_flag ]] || return 0                 # Smol not running, or tracking paused
  local cmd=$1
  [[ $cmd == [[:space:]]* ]] && return 0           # leading space = "do not record"
  [[ ${(L)cmd} =~ $_smol_secret_re ]] && return 0
  _smol_cmd=$cmd
  _smol_cwd=$PWD
  _smol_start=$EPOCHREALTIME
}

_smol_precmd() {
  local rc=$?                                      # exit status of the command that just finished
  [[ -n $_smol_cmd ]] || return 0
  local cmd=${_smol_cmd//$'\t'/ }                  # one line, tab separated: no tabs or newlines inside fields
  cmd=${cmd//$'\n'/ ⏎ }
  local ms=$(( (EPOCHREALTIME - _smol_start) * 1000 ))
  printf '%s\t%d\t%d\t%s\t%s\t%s\n' \
    "$_smol_start" "$rc" "${ms%.*}" "${_smol_cwd//$'\t'/ }" "${TERM_PROGRAM:-}" "$cmd" \
    >>| "$_smol_inbox" 2>/dev/null
  _smol_cmd=""
}

autoload -Uz add-zsh-hook
add-zsh-hook preexec _smol_preexec
add-zsh-hook precmd _smol_precmd
