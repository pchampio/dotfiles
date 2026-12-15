---
name: rex-task
description: Run a command in the RexTerm task panel when the user explicitly requests $rex-task. Use it only for the requested command or task.
---

Run the selected command once with the shell tool in its intended working directory. Rex runs the command on its server outside the Codex tool sandbox. Use this skill only when the user requests it and the active permissions allow that execution. Pass the command as one shell-quoted argument.

    ~/dotfiles/bin/rex-agent-shell --codex 'cargo test --locked'

Quote embedded single quotes correctly. Keep unrelated commands and follow-up checks in the ordinary Codex shell. Never include Rex environment assignments in the command. Do not enable a persistent hook.

Report the result and mention that the terminal is available from the bottom-right agent panel. If the wrapper reports a launch failure, explain what happened. Avoid repeating a command whose outcome is uncertain.
