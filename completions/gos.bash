#!/usr/bin/env bash
# Bash completion for gos

_gos_completions() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  # gos-commands:bash:begin
  local fallback_commands="latest install rollback uninstall use pin run each bisect check current list platforms status which verify prune doctor env completions self-update self-verify self-uninstall version help"
  # gos-commands:bash:end
  local commands="$fallback_commands"
  local cmd_index=1 cmd words="" line slot
  local versions=""

  if command -v gos >/dev/null 2>&1; then
    commands="$(gos __commands 2>/dev/null || printf '%s\n' "$fallback_commands")"
  fi

  # A leading --json shifts the command to the next position (gos --json list).
  if [ "${COMP_WORDS[1]:-}" = "--json" ]; then
    cmd_index=2
  fi

  COMPREPLY=()
  if [ "$COMP_CWORD" -le "$cmd_index" ]; then
    words="$commands"
    if [ "$cmd_index" -eq 1 ]; then
      words="$words --json"
    fi
  else
    cmd="${COMP_WORDS[$cmd_index]:-}"
    case "$cmd" in
      latest)
        words="--pre --json"
        ;;
      prune)
        words="--rollback --dry-run --json"
        ;;
      self-uninstall)
        words="--dry-run --all"
        ;;
      bisect)
        if [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--good" ] || [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--bad" ]; then
          if command -v gos >/dev/null 2>&1; then
            versions=$(gos __versions --remote-cached 2>/dev/null || true)
          fi
          words="$versions"
        elif [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--toolchain" ]; then
          words="local inherit"
          [ "$cur" != "=" ] || cur=""
        elif [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "=" ] && [ "${COMP_WORDS[$((COMP_CWORD - 2))]:-}" = "--toolchain" ]; then
          words="local inherit"
        elif [[ "$cur" == --toolchain=* ]]; then
          words="--toolchain=local --toolchain=inherit"
        else
          words="--good --bad --pre --toolchain --"
        fi
        ;;
      install | platforms)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions --remote-cached 2>/dev/null || true)
        fi
        words="--from-file --sha256 --pre --json latest $versions"
        [ "$cmd" = "platforms" ] && words="--json $versions"
        ;;
      run | each)
        # Slot after the command is the version (or a bare -- for run's
        # project mode); for each, leading --toolchain options may precede it.
        # The slot after that (past an optional --) is the command to run,
        # then its arguments as files.
        slot=$((cmd_index + 1))
        if [ "$cmd" = "each" ]; then
          while [ "$slot" -lt "$COMP_CWORD" ]; do
            if [ "${COMP_WORDS[$slot]:-}" = "--toolchain" ]; then
              if [ "${COMP_WORDS[$((slot + 1))]:-}" = "=" ]; then
                slot=$((slot + 3))
              else
                slot=$((slot + 2))
              fi
            elif [[ "${COMP_WORDS[$slot]:-}" == --toolchain=* ]]; then
              slot=$((slot + 1))
            else
              break
            fi
          done
        fi
        if [ "$cmd" = "each" ] && [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "--toolchain" ] && { [ "$COMP_CWORD" -eq "$((slot - 1))" ] || { [ "$cur" = "=" ] && [ "$COMP_CWORD" -eq "$((slot - 2))" ]; }; }; then
          words="local inherit"
          [ "$cur" != "=" ] || cur=""
        elif [ "$cmd" = "each" ] && [ "${COMP_WORDS[$((COMP_CWORD - 1))]:-}" = "=" ] && [ "${COMP_WORDS[$((COMP_CWORD - 2))]:-}" = "--toolchain" ] && [ "$COMP_CWORD" -eq "$((slot - 1))" ]; then
          words="local inherit"
        elif [ "$COMP_CWORD" -eq "$slot" ]; then
          if [ "$cmd" = "each" ] && [[ "$cur" == --toolchain=* ]]; then
            words="--toolchain=local --toolchain=inherit"
          elif [ "$cmd" = "each" ] && [[ "$cur" == -* ]]; then
            words="--toolchain"
          else
            if command -v gos >/dev/null 2>&1; then
              versions=$(gos __versions --remote-cached 2>/dev/null || true)
            fi
            words="$versions"
            [ "$cmd" != "run" ] || words="-- $words"
            [ "$cmd" != "each" ] || words="--toolchain $words"
          fi
        else
          [ "${COMP_WORDS[$slot]:-}" = "--" ] || slot=$((slot + 1))
          [ "${COMP_WORDS[$slot]:-}" != "--" ] || slot=$((slot + 1))
          if [ "$COMP_CWORD" -eq "$slot" ]; then
            while IFS= read -r line; do
              COMPREPLY+=("$line")
            done < <(compgen -c -- "$cur")
          else
            while IFS= read -r line; do
              COMPREPLY+=("$line")
            done < <(compgen -f -- "$cur")
          fi
          return
        fi
        ;;
      pin)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="$versions"
        ;;
      uninstall)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="--inactive --dry-run $versions"
        ;;
      which | verify)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions 2>/dev/null || true)
        fi
        words="--json $versions"
        ;;
      self-verify)
        words="--json"
        ;;
      list)
        words="--installed --minor --supported --json"
        ;;
      rollback)
        words="--dry-run --json"
        ;;
      help)
        words="$commands"
        ;;
      env)
        words="--fish --auto --direnv --json"
        ;;
      completions)
        words="bash zsh fish --install"
        ;;
      doctor)
        words="--fix --json"
        ;;
      check | current | status | version)
        words="--json"
        ;;
      use)
        if command -v gos >/dev/null 2>&1; then
          versions=$(gos __versions --remote-cached 2>/dev/null || true)
        fi
        while IFS= read -r line; do
          COMPREPLY+=("$line")
        done < <(compgen -d -- "$cur")
        while IFS= read -r line; do
          COMPREPLY+=("$line")
        done < <(compgen -W "--print --json latest $versions" -- "$cur")
        return
        ;;
      *)
        return
        ;;
    esac
  fi

  while IFS= read -r line; do
    COMPREPLY+=("$line")
  done < <(compgen -W "$words" -- "$cur")
}

complete -F _gos_completions gos
