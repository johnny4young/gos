#compdef gos
# Zsh completion for gos

_gos() {
  local context state state_descr line
  typeset -A opt_args
  local -a commands versions
  local cmd slot
  # gos-commands:zsh:begin
  commands=(
    'latest:Install the latest stable Go version (or newest pre-release with --pre)'
    'install:Install a specific Go version, optionally from a local archive (air-gapped) verified by an explicit digest'
    'rollback:Restore the previous Go installation, if available; --dry-run only previews the swap'
    'uninstall:Remove an installed version (side-by-side mode); --inactive removes all but the active and rollback'
    'use:Switch to a version or install the Go version from .go-version, .tool-versions, go.work, or go.mod; --print only resolves it'
    'pin:Write .go-version in the current directory (active version by default)'
    'run:Run a command with a side-by-side Go version without activating it globally; a bare -- uses the project version'
    'each:Run a command against several side-by-side Go versions and report a pass/fail summary (defaults to GOTOOLCHAIN=local)'
    'bisect:Binary search Go versions in side-by-side mode to find the first release where a command fails (defaults to GOTOOLCHAIN=local)'
    'check:Check whether newer stable Go or gos releases are available (no install)'
    'current:Show the currently active Go version'
    'list:List available Go versions (or locally installed ones); --minor keeps the newest per minor, --supported limits to security-supported lines'
    'platforms:List supported OS/arch archives for a Go version'
    'status:Show an offline dashboard for gos and the active Go'
    'which:Show the active or side-by-side Go binary path'
    'verify:Re-verify an installed Go file by file against the official go.dev archive and its checksum'
    'prune:Remove cached Go archives; --rollback also removes the rollback copy, --dry-run only previews'
    'doctor:Diagnose gos, Go, PATH, and local tool dependencies; --fix creates safe missing directories and prints the shell setup line'
    'env:Print the PATH setup line, per-shell auto-switch hook, or direnv helper'
    'completions:Print a Bash, Zsh, or Fish completion script (or install it with --install)'
    'self-update:Update gos itself to the latest verified release'
    'self-verify:Verify the running gos script against its release checksums and build attestation'
    'self-uninstall:Remove gos cache, completions, and script safely (add --all to also remove managed Go toolchains)'
    'version:Show gos version'
    'help:Show this help message, or usage for one command'
  )
  # gos-commands:zsh:end

  _arguments '--json[Output machine-readable JSON where supported]' '1:command:->cmds' '*::arg:->args'

  case "$state" in
    cmds)
      _describe -t commands 'gos command' commands
      ;;
    args)
      case "${line[1]}" in
        latest)
          _arguments '--pre[Include pre-release (rc/beta) versions]' '--json[Output machine-readable JSON]'
          ;;
        prune)
          _arguments '--rollback[Also remove the rollback installation]' '--dry-run[Preview removals without deleting]' '--json[Output machine-readable JSON]'
          ;;
        self-uninstall)
          _arguments '--dry-run[Preview removals without deleting]' '--all[Also remove managed Go installations and versions]'
          ;;
        bisect)
          versions=()
          if command -v gos >/dev/null 2>&1; then
            versions=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments "--good[Known-good older Go version]:version:(${versions[*]})" \
            "--bad[Known-bad newer Go version]:version:(${versions[*]})" \
            '--pre[Include pre-release versions in the range]' \
            '--toolchain=[Toolchain policy for each probe (default: local)]:mode:(local inherit)'
          ;;
        install)
          versions=(latest)
          if command -v gos >/dev/null 2>&1; then
            versions+=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments '--from-file[Install from a local Go archive instead of downloading]:archive:_files' \
            '--sha256[Expected SHA256 digest of the local archive]:digest:' \
            '--pre[With latest, include pre-release (rc/beta) versions]' \
            '--json[Output machine-readable JSON]' \
            "1:Go version:(${versions[*]})"
          ;;
        run | each)
          # _arguments shifts words to start with run/each for the args
          # state. Count the version/optional separator explicitly: -- is a
          # real version-slot value for run, not an _arguments option marker.
          cmd="${line[1]}"
          slot=2
          if [ "$cmd" = "each" ]; then
            while ((slot < CURRENT)); do
              if [ "${words[$slot]}" = "--toolchain" ]; then
                ((slot += 2))
              elif [[ "${words[$slot]}" == --toolchain=* ]]; then
                ((slot += 1))
              else
                break
              fi
            done
          fi
          if [ "$cmd" = "each" ] && [ "${words[$((CURRENT - 1))]}" = "--toolchain" ] && ((CURRENT == slot - 1)); then
            _values 'Toolchain policy' local inherit
          elif ((CURRENT == slot)); then
            versions=()
            if command -v gos >/dev/null 2>&1; then
              versions=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
            fi
            if [ "$cmd" = "each" ]; then
              if [[ "${words[$CURRENT]}" == --toolchain=* ]]; then
                compadd -- --toolchain=local --toolchain=inherit
              elif [[ "${words[$CURRENT]}" == -* ]]; then
                _arguments '--toolchain[Toolchain policy for each version (default: local)]:mode:(local inherit)'
              else
                compadd -- "${versions[@]}"
              fi
            else
              versions=(-- "${versions[@]}")
              compadd -- "${versions[@]}"
            fi
          else
            if [ "$cmd" != "run" ] || [ "${words[$slot]}" != "--" ]; then
              ((slot += 1))
              [ "${words[$slot]}" != "--" ] || ((slot += 1))
            else
              ((slot += 1))
            fi
            # Give _normal the nested command as words[1], preserving its
            # arguments and their own -- terminators verbatim.
            shift "$((slot - 1))" words
            ((CURRENT -= slot - 1))
            _normal
          fi
          ;;
        pin)
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        platforms)
          _arguments '--json[Output machine-readable JSON]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Go version' ${(f)"$(gos __versions --remote-cached 2>/dev/null)"}
          fi
          ;;
        uninstall)
          _arguments '--inactive[Remove all inactive versions]' '--dry-run[Preview removals without deleting]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        which | verify)
          _arguments '--json[Output machine-readable JSON]'
          if command -v gos >/dev/null 2>&1; then
            _values 'Installed Go version' ${(f)"$(gos __versions 2>/dev/null)"}
          fi
          ;;
        self-verify)
          _arguments '--json[Output machine-readable JSON]'
          ;;
        list)
          _arguments '--installed[List locally installed versions]' '--minor[Keep only the newest version per minor]' '--supported[Limit to security-supported Go release lines]' '--json[Output machine-readable JSON]'
          ;;
        rollback)
          _arguments '--dry-run[Preview the rollback without switching]' '--json[Output machine-readable JSON]'
          ;;
        help)
          _describe -t commands 'gos command' commands
          ;;
        env)
          _arguments '--fish[Emit fish shell syntax]' '--auto[Emit opt-in auto-switch hook]' '--direnv[Emit direnv use_gos helper]' '--json[Output machine-readable JSON]'
          ;;
        completions)
          _arguments '--install[Write the completion to the standard per-user directory]' '*:shell:(bash zsh fish)'
          ;;
        doctor)
          _arguments '--fix[Apply safe non-destructive fixes]' '--json[Output machine-readable JSON]'
          ;;
        check | current | status | version)
          _arguments '--json[Output machine-readable JSON]'
          ;;
        use)
          versions=(latest)
          if command -v gos >/dev/null 2>&1; then
            versions+=(${(f)"$(gos __versions --remote-cached 2>/dev/null)"})
          fi
          _arguments '--print[Only resolve the project version]' '--json[Output machine-readable JSON]' \
            "*:version or directory:_alternative 'versions:Go version:(${versions[*]})' 'directories:Project directory:_files -/'"
          ;;
      esac
      ;;
  esac
}

_gos "$@"
