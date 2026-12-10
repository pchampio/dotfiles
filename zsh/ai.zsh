# ai.zsh - shell command suggestions from the local claude / codex agent CLI
#
#   - <what you want> [# notes for the AI] -
#
# A line that starts with "-" is an AI request; ending it with "-" asks the
# agent (spinner while it works). The answer shows as ghost text:
#   Enter / Ctrl-N / Right   put the suggestion in the buffer (never runs it)
#   Tab                      next alternative (re-asks when there is only one)
#   Shift-Tab                previous alternative
# Ask for comments ("- ... # add a comment -") and the command ends with a
# trailing "# comment" that stays in the buffer (and history) after Enter.
# Deleting the final "-" cancels the request and hides the suggestion.
# Typing text (not spaces) after the final "-" cancels a running request but
# keeps the previous suggestion on display; end with "-" again to re-ask.
# Every answer is checked (zsh -n syntax, single line, known commands); a bad
# answer goes back to the agent with the errors, up to ZSH_AI_MAX_TRIES times.
#
# Based on https://github.com/kylesnowschwartz/zsh-ai-cmd (MIT), including its
# syntax validation (shell-syntax.zsh).

typeset -g ZSH_AI_PROMPT='Translate natural language to a shell command for an interactive zsh prompt.

OUTPUT FORMAT:
- One suggestion per line, at most 3 lines, best first
- Each line is a flag, a TAB, then the command: S<TAB>command for a safe command, D<TAB>command for a destructive one (deletes or overwrites data, kills processes, rewrites git history, or is otherwise hard to undo)
- Extra lines are alternatives: a meaningfully different approach (another tool or strategy, not flag variations); omit them when one approach is clearly best
- Nothing else: no explanations, no markdown, no code blocks, no backticks

RULES:
- Each command is a single line with no heredocs (<<), and does not end with \, && or ||; write text with printf or echo and a redirection instead
- No # comments, except when the user asks for comments or an explanation: then end the command with ONE short trailing comment on the same line (command # comment)
- If ambiguous, pick the most reasonable interpretation
- A "Notes:" line in the request holds extra context or constraints from the user, not text to put in the command

EFFICIENCY:
- Avoid spawning processes per item: use -exec {} + not -exec {} \; (fd: -X not -x)
- Use built-in formatting where available (not piping to awk/sed)
- Add limits on unbounded searches: head, --max-depth/-maxdepth, 2>/dev/null for errors
- Prefer human-readable output where appropriate (-h flags for sizes)

PLATFORM:
- Check <context> for OS before suggesting commands
- Use BSD-compatible flags on macOS, GNU flags on Linux - they are not interchangeable
- Prefer POSIX-compatible commands when platform-agnostic alternatives exist

TOOLS:
- Use the natural tool for the job directly (ffmpeg, convert, git, curl, ...); every command is checked against the programs installed here and you are told if one is missing
- Do not wrap tools in containers or package runners (docker, podman, uvx, npx, pipx) unless asked
- Prefer rg over grep and fd over find
- <context> Available lists modern tools found on this machine: prefer them over their classic equivalents (rg over grep, fd over find, eza over ls, bat over cat)
- On macOS, if a GNU variant is listed in Available (gdate, gsed, gawk), use it instead of working around BSD flag limitations

<examples>
User: list files
S	ls -la

User: find 10 largest files
S	fd -t f -X du -h | sort -rh | head -10
S	find . -type f -printf "%s %p\n" 2>/dev/null | sort -rn | head -10

User: find python files modified today
S	fd -e py --changed-within 1d

User: search for TODO in js files
S	rg TODO -g "*.js"
S	grep -rn TODO --include="*.js" .

User: delete all .pyc files
D	fd -e pyc -X rm

User: consolidate git worktree into primary repo
D	git worktree remove .

User: kill process on port 3000
D	lsof -ti:3000 | xargs kill -9

User: show disk usage by folder sorted by size
S	du -h -d 1 | sort -hr | head -20

User: what time is it in tokyo
S	TZ="Asia/Tokyo" date "+%H:%M:%S %Z"

User: edit crontab with nano
Notes: just for this time
S	EDITOR=nano crontab -e

User: show listening ports
Notes: add a comment
S	ss -tlnp # TCP sockets in LISTEN state, with the owning process
</examples>'

# ============================================================================
# Configuration
# ============================================================================
# Agent CLI: claude or codex (default: claude when installed)
(( $+commands[claude] )) && : ${ZSH_AI_AGENT:=claude} || : ${ZSH_AI_AGENT:=codex}
typeset -g ZSH_AI_MODEL=${ZSH_AI_MODEL:-''}          # empty: the CLI's default model
typeset -g ZSH_AI_EFFORT=${ZSH_AI_EFFORT:-low}       # reasoning effort
typeset -g ZSH_AI_MAX_TRIES=${ZSH_AI_MAX_TRIES:-3}   # attempts when answers are invalid
typeset -g ZSH_AI_DEBOUNCE=${ZSH_AI_DEBOUNCE:-25}    # centiseconds before the agent starts
typeset -g ZSH_AI_HIGHLIGHT=${ZSH_AI_HIGHLIGHT:-'fg=8'}
typeset -g ZSH_AI_HIGHLIGHT_DESTRUCTIVE=${ZSH_AI_HIGHLIGHT_DESTRUCTIVE:-'fg=red'}
typeset -g ZSH_AI_DEBUG=${ZSH_AI_DEBUG:-false}
typeset -g ZSH_AI_LOG=${ZSH_AI_LOG:-${TMPDIR:-/tmp}/zsh-ai.log}

# Tools probed for the <context> Available list (standard utilities are assumed)
typeset -ga ZSH_AI_PROBE_TOOLS=(
  rg fd eza bat fzf delta zoxide sd jq yq trash
  gdate gsed gawk gtimeout
  gh docker kubectl terraform podman uv
)

zmodload zsh/system zsh/zselect 2>/dev/null

# ============================================================================
# State
# ============================================================================
typeset -gi _ZAI_ACTIVE=0      # buffer is an AI line, our key bindings are in place
typeset -gi _ZAI_FD=0          # fd of the running job (0: none)
typeset -gi _ZAI_PID=0
typeset -gi _ZAI_FRAME=0
typeset -gi _ZAI_INDEX=1
typeset -gi _ZAI_AS_OFF=0      # we disabled zsh-autosuggestions
typeset -g  _ZAI_JOB_KEY="" _ZAI_JOB_LINE="" _ZAI_STATUS="" _ZAI_ERROR=""
typeset -g  _ZAI_RESULT_KEY="" _ZAI_RESULT_LINE="" _ZAI_SEEN="" _ZAI_CONTEXT=""
typeset -ga _ZAI_NEW=() _ZAI_SUGG=() _ZAI_DESTR=()
typeset -gA _ZAI_ORIG_KEYS=()

# ============================================================================
# Output checks
# ============================================================================
# Strip escape sequences and control chars (keeps tab), trim. Result in REPLY.
_zai_sanitize() {
  emulate -L zsh -o extended_glob
  local s=$1 esc=$'\x1b'
  while [[ $s == *${esc}\[* ]]; do
    s=${s//${esc}\[[0-9;]#[A-Za-z]/}
  done
  s=${s//${esc}/}
  s=${s//[$'\x00'-$'\x08'$'\x0a'-$'\x1f'$'\x7f']/}
  s=${s##[[:space:]]##}
  REPLY=${s%%[[:space:]]##}
}

# Is $1 a complete, single-line command we can put in the buffer?
# On failure REPLY holds the reason (sent back to the agent).
_zai_validate() {
  emulate -L zsh -o extended_glob
  local cmd=$1 w i=${#1} bs=0
  REPLY=""
  [[ -z $cmd ]] && { REPLY="empty command"; return 1 }

  # An odd run of final backslashes escapes Enter (continuation prompt)
  while (( i > 0 )) && [[ ${cmd[i]} == $'\\' ]]; do (( bs++, i-- )); done
  (( bs % 2 )) && { REPLY="ends with a backslash"; return 1 }

  # Lexer words: quoted strings and $(...) stay one word; (Z+c+) returns a
  # comment, which runs to the end of the line, as the last word. A trailing
  # comment is allowed (asked-for explanations); the code before it is checked.
  local -a words=(${(Z+c+)cmd})
  if [[ ${words[-1]} == '#'* ]]; then
    cmd=${cmd%"${words[-1]}"}
    cmd=${cmd%%[[:space:]]#}
    [[ -z $cmd ]] && { REPLY="only a comment, no command"; return 1 }
    words[-1]=()
  fi
  for w in $words; do
    [[ $w == '#'* ]] && { REPLY="comment in the middle of the command"; return 1 }
    [[ $w == *'<<'(|-) && $w != *'<<<' ]] && { REPLY="uses a heredoc"; return 1 }
  done
  [[ ${words[-1]} == ('&&'|'||'|'|') ]] && { REPLY="ends with ${words[-1]}"; return 1 }

  local err
  if ! err=$(command zsh -f -n -c "$cmd" 2>&1); then
    err=${err%%$'\n'*}; REPLY="zsh syntax error: ${err#zsh:1: }"
    return 1
  fi

  # The first word of each pipeline/list segment must be something that runs
  local -i start=1
  for w in $words; do
    if [[ $w == ('|'|'||'|'&&'|';'|'|&'|'&'|'('|'{'|'!') ]]; then
      start=1
      continue
    fi
    (( start )) || continue
    start=0
    [[ $w == [A-Za-z_][A-Za-z0-9_]#=* ]] && { start=1; continue }   # VAR=x cmd
    [[ $w == *[/\$\"\'\`\\]* || $w == ('[['|'(('|'}'|')') ]] && continue
    (( $+commands[$w] || $+builtins[$w] || $+functions[$w] || $+aliases[$w] || ${reswords[(Ie)$w]} )) && continue
    REPLY="unknown command: $w (not installed here)"
    return 1
  done
  return 0
}

# ============================================================================
# Agent
# ============================================================================
# _zai_agent <system prompt> <request> <scratch dir>: print the agent's answer
_zai_agent() {
  emulate -L zsh
  local sys=$1 req=$2 dir=$3
  local -a cmd
  case $ZSH_AI_AGENT in
    claude)
      cmd=(claude -p --no-session-persistence --effort $ZSH_AI_EFFORT
        --disable-slash-commands --strict-mcp-config --setting-sources ""
        --no-chrome --tools "")
      [[ -n $ZSH_AI_MODEL ]] && cmd+=(--model $ZSH_AI_MODEL)
      command "${cmd[@]}" --system-prompt "$sys" "$req" </dev/null
      ;;
    codex)
      cmd=(codex exec --skip-git-repo-check --ephemeral --sandbox read-only
        --color never -c model_reasoning_effort=$ZSH_AI_EFFORT -o $dir/codex.out)
      [[ -n $ZSH_AI_MODEL ]] && cmd+=(-m $ZSH_AI_MODEL)
      command "${cmd[@]}" "$sys

Do not run any commands or read any files; answer directly.

<request>
$req
</request>" </dev/null >/dev/null || return
      [[ -r $dir/codex.out ]] && print -r -- "$(<$dir/codex.out)"
      ;;
    *) print -u2 "unknown ZSH_AI_AGENT '$ZSH_AI_AGENT' (claude or codex)"; return 1 ;;
  esac
}

# Background job (runs in a process substitution). Protocol, one line each:
#   .          spinner tick          @text   status
#   S<TAB>cmd  safe suggestion       D<TAB>cmd  destructive suggestion
#   !text      error
_zai_job() {
  emulate -L zsh -o extended_glob
  local key=$1 sys=$2 dir
  dir=$(command mktemp -d "${TMPDIR:-/tmp}/zsh-ai.XXXXXX") || { print -r -- "!mktemp failed"; return 1 }
  trap "command rm -rf ${(q)dir}" EXIT
  trap "command rm -rf ${(q)dir}; exit 143" TERM HUP PIPE INT

  # Debounce: a "-" typed in the middle of a request is usually followed by
  # more text, which cancels us before the agent is even started
  local -i t
  for (( t = 0; t < ZSH_AI_DEBOUNCE; t += 10 )); do print .; zselect -t 10; done

  local req=$key raw line flag cmd err
  local -a good bad
  local -i try apid rc
  for (( try = 1; try <= ZSH_AI_MAX_TRIES; try++ )); do
    (( try > 1 )) && print -r -- "@fixing ${try}/${ZSH_AI_MAX_TRIES}"
    _zai_agent "$sys" "$req" $dir >$dir/out 2>$dir/err &
    apid=$!
    while kill -0 $apid 2>/dev/null; do print .; zselect -t 10; done
    wait $apid
    rc=$?
    raw=$(<$dir/out)

    if [[ $ZSH_AI_DEBUG == true ]]; then
      print -r -- "=== $(command date '+%F %T') [$ZSH_AI_AGENT try $try]
--- request ---
$req
--- answer ---
$raw
--- stderr ---
$(<$dir/err)
" >>$ZSH_AI_LOG
    fi

    if (( rc )) || [[ -z ${raw//[[:space:]]/} ]]; then
      err=$(<$dir/err)
      [[ -z ${err//[[:space:]]/} ]] && err=$raw
      err=${${err%%[[:space:]]#}##*$'\n'}
      print -r -- "!$ZSH_AI_AGENT failed${err:+: $err}"
      return 1
    fi

    good=() bad=()
    for line in ${(f)raw}; do
      _zai_sanitize "$line"; line=$REPLY
      [[ -z $line || $line == '```'* ]] && continue
      if [[ $line == (#b)([SD])([[:blank:]]##|'<TAB>')(*) ]]; then
        flag=$match[1]
        _zai_sanitize "$match[3]"; cmd=$REPLY
      else
        bad+=("$line  -> missing the S<TAB> or D<TAB> flag")
        continue
      fi
      if _zai_validate "$cmd"; then
        good+=("$flag"$'\t'"$cmd")
      else
        bad+=("$cmd  -> $REPLY")
      fi
    done

    if (( $#good )); then
      print -rl -- $good[1,3]
      return 0
    fi
    req="$key

Your previous answer was rejected:
${(F)bad}
Answer again, following the OUTPUT FORMAT exactly."
  done
  print -r -- "!no valid command after $ZSH_AI_MAX_TRIES tries (${bad[1]})"
  return 1
}

_zai_context() {
  local os=Linux tool
  local -a present
  [[ $OSTYPE == darwin* ]] && os="macOS $(command sw_vers -productVersion 2>/dev/null)"
  for tool in $ZSH_AI_PROBE_TOOLS; do
    (( $+commands[$tool] )) && present+=$tool
  done
  _ZAI_CONTEXT="OS: $os
Shell: zsh
Available: ${(j:, :)present}"
}

# ============================================================================
# Job control
# ============================================================================
_zai_kill_tree() {
  local -a pids=($1)
  local -i i=1
  while (( i <= $#pids )); do
    pids+=(${(f)"$(command pgrep -P $pids[i] 2>/dev/null)"})
    (( i++ ))
  done
  kill -TERM $pids 2>/dev/null
}

_zai_cancel() {
  (( _ZAI_FD )) || return 0
  local fd=$_ZAI_FD
  (( _ZAI_PID )) && _zai_kill_tree $_ZAI_PID
  zle -F $fd 2>/dev/null
  exec {fd}<&-
  _ZAI_FD=0 _ZAI_PID=0 _ZAI_JOB_KEY="" _ZAI_JOB_LINE="" _ZAI_STATUS=""
}

_zai_start() {
  local key=$1 line=$2 fd
  _zai_cancel
  [[ -z $_ZAI_CONTEXT ]] && _zai_context
  local sys="$ZSH_AI_PROMPT

<context>
$_ZAI_CONTEXT
PWD: $PWD
</context>"
  exec {fd}< <(_zai_job "$key" "$sys" 2>/dev/null)
  _ZAI_FD=$fd
  _ZAI_PID=${sysparams[procsubstpid]:-0}
  _ZAI_JOB_KEY=$key _ZAI_JOB_LINE=$line _ZAI_STATUS="" _ZAI_ERROR="" _ZAI_FRAME=0
  _ZAI_NEW=()
  zle -F -w $fd _zai_on_output
}

# zle -F handler: one protocol line per call
_zai_on_output() {
  emulate -L zsh
  local fd=$1 line
  if (( fd != _ZAI_FD )); then   # stale job
    zle -F $fd 2>/dev/null
    exec {fd}<&-
    return
  fi
  if read -r -u $fd line; then
    case $line in
      .)   (( _ZAI_FRAME++ )) ;;
      @*)  _ZAI_STATUS=${line#@} ;;
      !*)  _ZAI_ERROR=${line#!} ;;
      [SD]$'\t'*) _ZAI_NEW+=("$line") ;;
    esac
  else
    _zai_finish
  fi
  _zai_render
  zle -R
}

_zai_finish() {
  local fd=$_ZAI_FD key=$_ZAI_JOB_KEY line=$_ZAI_JOB_LINE l cmd
  local -i n
  zle -F $fd 2>/dev/null
  exec {fd}<&-
  _ZAI_FD=0 _ZAI_PID=0 _ZAI_JOB_KEY="" _ZAI_JOB_LINE="" _ZAI_STATUS=""

  if (( ! $#_ZAI_NEW )); then
    zle -M "ai: ${_ZAI_ERROR:-no suggestion}"
    return
  fi
  _ZAI_SUGG=() _ZAI_DESTR=()
  for l in $_ZAI_NEW; do
    _zai_sanitize "${l#?$'\t'}"; cmd=$REPLY
    [[ -z $cmd ]] && continue
    n=${_ZAI_SUGG[(Ie)$cmd]}
    if (( n )); then
      [[ $l == D* ]] && _ZAI_DESTR[n]=1
      continue
    fi
    _ZAI_SUGG+=("$cmd")
    if [[ $l == D* ]]; then _ZAI_DESTR+=(1); else _ZAI_DESTR+=(0); fi
  done
  _ZAI_INDEX=1
  _ZAI_RESULT_KEY=$key _ZAI_RESULT_LINE=$line
  zle -M ""
}

# ============================================================================
# Display
# ============================================================================
_zai_visible() {
  (( $#_ZAI_SUGG )) && [[ -n $_ZAI_RESULT_LINE && $BUFFER == "$_ZAI_RESULT_LINE"* ]]
}

_zai_render() {
  emulate -L zsh
  region_highlight=("${(@)region_highlight:#*memo=zsh-ai}")
  (( _ZAI_ACTIVE )) || return
  local spin='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' busy="" ghost="" style=$ZSH_AI_HIGHLIGHT
  if (( _ZAI_FD )); then
    busy="  ${spin[_ZAI_FRAME % 10 + 1]} ${ZSH_AI_AGENT}${_ZAI_STATUS:+ · $_ZAI_STATUS}"
  fi
  if _zai_visible; then
    local warn="" annot=""
    (( _ZAI_DESTR[_ZAI_INDEX] )) && { warn="⚠ "; style=$ZSH_AI_HIGHLIGHT_DESTRUCTIVE }
    (( $#_ZAI_SUGG > 1 )) && annot="  ⟲ ${_ZAI_INDEX}/${#_ZAI_SUGG}"
    ghost="  ⇥  ${warn}${_ZAI_SUGG[_ZAI_INDEX]}${annot}"
  fi
  POSTDISPLAY="$busy$ghost"
  local -i s=$#BUFFER
  [[ -n $busy ]] && region_highlight+=("$s $(( s + $#busy )) $ZSH_AI_HIGHLIGHT memo=zsh-ai")
  (( s += $#busy ))
  [[ -n $ghost ]] && region_highlight+=("$s $(( s + $#ghost )) $style memo=zsh-ai")
}

# ============================================================================
# Request parsing and state machine
# ============================================================================
# "- prompt [# notes] -" -> REPLY="prompt[\nNotes: notes]"; fails otherwise
_zai_parse() {
  emulate -L zsh -o extended_glob
  local s=${1##[[:space:]]#} prompt notes=""
  [[ $s == -* ]] || return 1
  s=${s#-}
  s=${s%%[[:space:]]#}
  [[ $s == *- ]] || return 1
  s=${s%-}
  if [[ $s == [[:space:]]#\#* ]]; then
    prompt="" notes=${s#*\#}
  elif [[ $s == *[[:space:]]\#* ]]; then
    prompt=${s%%[[:space:]]\#*}
    notes=${s#"$prompt"}
    notes=${notes#*\#}
  else
    prompt=$s
  fi
  # trim spaces and the "-" separators left around the parts ("- foo - # bar -")
  prompt=${${prompt##[[:space:]-]#}%%[[:space:]-]#}
  notes=${${notes##[[:space:]-]#}%%[[:space:]-]#}
  [[ -n $prompt ]] || return 1
  REPLY=$prompt
  [[ -n $notes ]] && REPLY+=$'\n'"Notes: $notes"
  return 0
}

_zai_update() {
  emulate -L zsh -o extended_glob
  if [[ $BUFFER != [[:space:]]#-* ]]; then
    _zai_deactivate
    return
  fi
  _zai_activate
  if _zai_parse "$BUFFER"; then
    local key=$REPLY line=${BUFFER%%[[:space:]]#}
    [[ $key == "$_ZAI_JOB_KEY" ]] && return
    if [[ $key == "$_ZAI_RESULT_KEY" ]] && (( $#_ZAI_SUGG )); then
      _zai_cancel
      _ZAI_RESULT_LINE=$line
      return
    fi
    _zai_start "$key" "$line"
  else
    # final "-" deleted, or text typed after it: stop asking
    _zai_cancel
  fi
}

_zai_activate() {
  (( _ZAI_ACTIVE )) && return
  _ZAI_ACTIVE=1
  if (( ! ${+_ZSH_AUTOSUGGEST_DISABLED} )); then
    typeset -g _ZSH_AUTOSUGGEST_DISABLED
    _ZAI_AS_OFF=1
  fi
  local key widget
  for key widget in '^I' _zai_next '^[[C' _zai_right '^[OC' _zai_right \
                    '^[[Z' _zai_prev '^M' _zai_enter '^N' _zai_ctrl_n; do
    _ZAI_ORIG_KEYS[$key]=${${(z)"$(bindkey -M main $key)"}[2]}
    bindkey -M main $key $widget
  done
}

_zai_deactivate() {
  _zai_cancel
  _ZAI_SUGG=() _ZAI_DESTR=() _ZAI_RESULT_KEY="" _ZAI_RESULT_LINE="" _ZAI_INDEX=1
  (( _ZAI_ACTIVE )) || return 0
  _ZAI_ACTIVE=0
  if zle; then
    POSTDISPLAY=""
    region_highlight=("${(@)region_highlight:#*memo=zsh-ai}")
  fi
  if (( _ZAI_AS_OFF )); then
    unset _ZSH_AUTOSUGGEST_DISABLED
    _ZAI_AS_OFF=0
  fi
  local key widget
  for key widget in ${(kv)_ZAI_ORIG_KEYS}; do
    [[ $widget == (|undefined-key|_zai_*) ]] && bindkey -M main -r $key || bindkey -M main $key $widget
  done
  _ZAI_ORIG_KEYS=()
}

# ============================================================================
# Widgets
# ============================================================================
_zai_orig() { zle ${_ZAI_ORIG_KEYS[$1]:-$2} }

_zai_accept() {
  BUFFER=${_ZAI_SUGG[_ZAI_INDEX]}
  CURSOR=$#BUFFER
  _ZAI_SEEN=$BUFFER
  _zai_deactivate
}

_zai_right() {
  if _zai_visible && (( CURSOR == $#BUFFER )); then
    _zai_accept
  else
    [[ $KEYS == $'\eOC' ]] && _zai_orig '^[OC' forward-char || _zai_orig '^[[C' forward-char
  fi
}

# Tab: next alternative; with a single one, ask again for another
_zai_next() {
  if ! _zai_visible; then
    _zai_orig '^I' expand-or-complete
  elif (( $#_ZAI_SUGG > 1 )); then
    _ZAI_INDEX=$(( _ZAI_INDEX % $#_ZAI_SUGG + 1 ))
  else
    _zai_start "$_ZAI_RESULT_KEY" "$_ZAI_RESULT_LINE"
  fi
  _zai_render
}

# Shift-Tab: previous alternative
_zai_prev() {
  if ! _zai_visible; then
    _zai_orig '^[[Z' reverse-menu-complete
  elif (( $#_ZAI_SUGG > 1 )); then
    _ZAI_INDEX=$(( (_ZAI_INDEX + $#_ZAI_SUGG - 2) % $#_ZAI_SUGG + 1 ))
  fi
  _zai_render
}

# Ctrl-N: accept like Enter, otherwise its usual widget
_zai_ctrl_n() {
  if _zai_visible; then _zai_accept; else _zai_orig '^N' down-line-or-history; fi
}

_zai_enter() {
  if _zai_visible; then
    _zai_accept
  elif (( _ZAI_FD )); then
    zle -M "ai: waiting for $ZSH_AI_AGENT (delete the final - to cancel)"
  else
    zle -M "ai: end the line with - to ask $ZSH_AI_AGENT"
  fi
}

_zai_pre_redraw() {
  if [[ $BUFFER != "$_ZAI_SEEN" ]]; then
    _ZAI_SEEN=$BUFFER
    _zai_update
  fi
  (( _ZAI_ACTIVE )) && _zai_render
}

_zai_line_finish() { _ZAI_SEEN=""; _zai_deactivate }
_zai_precmd() { _ZAI_SEEN=""; _zai_deactivate }

zle -N _zai_on_output
zle -N _zai_next
zle -N _zai_right
zle -N _zai_prev
zle -N _zai_enter
zle -N _zai_ctrl_n
zle -N _zai_pre_redraw
zle -N _zai_line_finish

autoload -Uz add-zle-hook-widget add-zsh-hook
add-zle-hook-widget line-pre-redraw _zai_pre_redraw
add-zle-hook-widget line-finish _zai_line_finish
add-zsh-hook precmd _zai_precmd
