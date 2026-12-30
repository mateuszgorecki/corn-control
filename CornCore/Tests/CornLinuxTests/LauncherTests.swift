import CornCore
import CornWindow
import Foundation
import Testing

/// A file system in memory for `LinuxLaunchers`.
struct FakeFiles {
    var files: [String: Data] = [:]
    var links: [String: String] = [:]

    static let elf = Data([0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0])

    mutating func script(_ path: String, _ text: String) { files[path] = Data(text.utf8) }
    mutating func program(_ path: String, size: Int = 4096, naming: [String] = []) {
        var data = Self.elf
        for name in naming { data += Data([0]) + Data(name.utf8) + Data([0]) }
        files[path] = data + Data(repeating: 0, count: max(0, size - data.count))
    }

    func files(path: [String] = ["/usr/local/bin", "/usr/bin"]) -> LinuxLaunchers.Files {
        let all = files
        let links = links
        @Sendable func resolve(_ p: String) -> String {
            var p = p
            for _ in 0 ..< 8 { if let to = links[p] { p = to } }
            return p
        }
        return LinuxLaunchers.Files(read: { p, limit in all[resolve(p)].map { $0.prefix(limit) } },
                                    isExecutable: { all[resolve($0)] != nil }, resolve: resolve, path: path)
    }
}

/// Abridged from `ardia-launch` in Ardia 0.2.53's archive: every `exec`, every program it runs, and every kind of
/// construct it uses (functions, `[[ ]]`, `case` arms with `|`, arithmetic, pipelines, `$'…'`, nested `${…}`), with
/// shorter bodies.
let ardiaLaunch = #"""
#!/usr/bin/env bash
set -u
here=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
browser="$here/ardia"
helper="$here/chrome-sandbox"
why=""
allow=""
if [[ -n "${APPDIR:-}" && "$here" != "$(readlink -f -- "$APPDIR" 2>/dev/null)/lib/ardia" ]]; then
  unset APPIMAGE APPDIR
fi

ardia_command=""
resolve_ardia_command() {
  local data_home=${XDG_DATA_HOME:-} gpui_data_home=${XDG_DATA_HOME:-${HOME:-}/.local/share} candidate
  [[ "$data_home" == /* ]] || data_home="${HOME:-}/.local/share"
  local candidates=()
  if [[ -n "${ARDIA_CLI_HOME:-}" ]]; then
    candidates+=("${ARDIA_CLI_HOME%/}/current/bin/ardia")
  fi
  candidates+=("$gpui_data_home/ardia-gpui/ProgramsV3/cli/current/bin/ardia")
  for candidate in "${candidates[@]}"; do
    if [[ -f "$candidate" && -x "$candidate" ]]; then
      ardia_command=$candidate
      return 0
    fi
  done
  return 1
}
resolve_ardia_command || true
command_word='^[abcdefghijklmnopqrstuvwxyz][abcdefghijklmnopqrstuvwxyz0123456789-]*$'
names_a_command() {
  local argument
  while [[ $# -gt 0 ]]; do
    argument=$1
    shift
    case "$argument" in
      --skill | --version | --help | -h) return 0 ;;
      --port | --ws | --timeout | --data-dir) [[ $# -gt 0 && "$1" != -* ]] && shift ;;
      --port=* | --json | --data-dir=*) ;;
      *) [[ "$argument" =~ $command_word && ! -f "$argument" ]]; return ;;
    esac
  done
  return 1
}

if [[ $EUID -ne 0 && -f "$ardia_command" && -x "$ardia_command" ]] && names_a_command "$@"; then
  exec "$ardia_command" "$@"
fi

number() {
  if [[ -r "$1" ]]; then tr -dc '0-9' < "$1"; else printf '%s' "$2"; fi
}

apparmor_grants_userns() {
  local binary profile
  binary=$(readlink -f -- "$browser")
  for profile in /etc/apparmor.d/*; do
    [[ -f "$profile" ]] || continue
    grep -qF -- "profile ardia $binary " "$profile" 2>/dev/null && grep -qE '^[[:space:]]*userns,' "$profile" 2>/dev/null && return 0
  done
  return 1
}

userns_ready() {
  if [[ "$(number /proc/sys/user/max_user_namespaces 1)" == 0 ]]; then
    why="user namespaces are off (user.max_user_namespaces=0)"
    allow="sudo sysctl -w user.max_user_namespaces=15000"
    return 1
  fi
  if [[ "$(number /proc/sys/kernel/apparmor_restrict_unprivileged_userns 0)" == 1 ]] && ! apparmor_grants_userns; then
    why="AppArmor restricts unprivileged user namespaces"
    return 1
  fi
  return 0
}

setuid_ready() {
  local mode
  [[ -f "$helper" && "$(stat -c %u -- "$helper" 2>/dev/null)" == 0 ]] || return 1
  mode=$(stat -c %a -- "$helper" 2>/dev/null)
  [[ ${#mode} == 4 && "${mode:0:1}" =~ [4567] ]] || return 1
  ! findmnt -n -o OPTIONS --target "$helper" 2>/dev/null | tr , '\n' | grep -qx nosuid
}

resolved_folder() {
  local resolved
  resolved=$(readlink -m -- "$1" 2>/dev/null && printf x) || return 1
  [[ "$resolved" == *$'\n'x ]] || return 1
  resolved=${resolved%x}
  printf '%s' "${resolved%$'\n'}"
}

same_folder() {
  local first second
  [[ "$1" -ef "$2" ]] && return 0
  first=$(resolved_folder "$1" && printf x) && second=$(resolved_folder "$2" && printf x) || return 1
  [[ -n "$first" && "$first" == "$second" ]]
}

ascii_trimmed() {
  local value=$1 space=$' \t\n\v\f\r'
  while [[ -n "$value" && "$space" == *"${value:0:1}"* ]]; do value=${value:1}; done
  while [[ -n "$value" && "$space" == *"${value: -1}"* ]]; do value=${value:0:${#value}-1}; done
  printf '%s' "$value"
}

kept_linux_folder() {
  local config_home=${XDG_CONFIG_HOME:-}
  [[ "$config_home" == /* ]] || { [[ -n "${HOME:-}" ]] || return 1; config_home="$HOME/.config"; }
  [[ -f "$config_home/ardia/Local State" && ! -L "$config_home/ardia/Local State" ]] || return 1
  printf '%s' "$config_home/ardia"
}

app_crash_folder() {
  local raw argument named="" kept data_dir=${ARDIA_DATA_DIR:-}
  for raw in "$@"; do
    argument=$(ascii_trimmed "$raw")
    [[ "$argument" == -- ]] && break
    case "$argument" in
      --data-dir=) return 1 ;;
      --data-dir=?* | -data-dir=?*)
        named=${argument#*-data-dir=}
        [[ -z "$data_dir" ]] || same_folder "$named" "$data_dir" || return 1
        data_dir=$named
        ;;
    esac
  done
  if [[ -n "$named" || -z "$data_dir" ]] && { [[ -z "$named" ]] || same_folder "$named" "$data_dir"; } &&
    kept=$(kept_linux_folder); then
    printf '%s' "$kept"
  else
    printf '%s' "${data_dir%/}/Chromium"
  fi
}

keep_page_memory_out_of_core_dumps() {
  local settings=/proc/self/coredump_filter kernel_default=0x33 file_headers=0x10 was
  unset ARDIA_MAIN_CORE_DUMP_FILTER
  read -r was < "$settings" || return 0
  [[ "$was" =~ ^[0123456789abcdef]{1,8}$ ]] || return 0
  (( (16#$was & ~kernel_default) == 0 )) || return 0
  if printf '0x%x' $(( 16#$was & file_headers )) 2>/dev/null > "$settings"; then
    export ARDIA_MAIN_CORE_DUMP_FILTER=$was
  fi
}

if [[ -f "$here/libardia_app.so" ]]; then
  if crash_folder=$(app_crash_folder "$@"); then
    export BREAKPAD_DUMP_LOCATION="$crash_folder/Ardia Crash Reports"
    keep_page_memory_out_of_core_dumps
  fi
elif [[ -z "${BREAKPAD_DUMP_LOCATION:-}" ]]; then
  for argument in "$@"; do
    [[ "$argument" == -- ]] && break
  done
fi

wayland_socket='^[0123456789]+$'
wayland_session() {
  [[ -n "${WAYLAND_DISPLAY:-}" || "${WAYLAND_SOCKET:-}" =~ $wayland_socket ]] || return 1
  [[ "${XDG_SESSION_TYPE:-wayland}" != x11 && -f "$here/libwayland-client.so.0" ]]
}

if [[ -f "$here/libardia_app.so" ]]; then
  platform_chosen=""
  case "${ARDIA_OZONE_PLATFORM:-}" in
    x11 | wayland) platform_chosen="$ARDIA_OZONE_PLATFORM" ;;
    *) if wayland_session; then platform_chosen=wayland; else platform_chosen=x11; fi ;;
  esac
  set -- "--ozone-platform=$platform_chosen" "$@"
fi
for argument in "$@"; do
  [[ "$argument" == -- ]] && break
  if [[ "$argument" == --no-sandbox ]]; then
    exec "$browser" "--ardia-sandbox-decision=Ardia was started with --no-sandbox" "$@"
  fi
done

if [[ -f /.flatpak-info && "${FLATPAK_ID:-}" == dev.ardia.Ardia ]]; then
  [[ -n "${ZYPAK_EXPOSE_WIDEVINE_PATH:-}" ]] || export ZYPAK_EXPOSE_WIDEVINE_PATH="$(app_crash_folder "$@")/WidevineCdm"
  exec cobalt "$@"
fi

if userns_ready || setuid_ready; then
  exec "$browser" "$@"
fi

installer=$(readlink -f -- "$here/../../install.sh" 2>/dev/null || true)
{
  printf 'Ardia can'"'"'t start Chromium'"'"'s sandbox here: %s.\n' "$why"
  if [[ -n "${APPIMAGE:-}" ]]; then
    printf 'An AppImage can'"'"'t carry the setuid sandbox helper.\n'
  elif [[ -n "$installer" && -f "$installer" ]]; then
    printf 'Install it with sudo %s.\n' "$installer"
  else
    printf 'Reinstall Ardia'"'"'s package as root.\n'
  fi
} >&2
exit 1
"""#

@Suite struct LauncherTests {
    var fs: FakeFiles = {
        var fs = FakeFiles()
        // Ardia as `ardia-bin` installs it, and as its archive ships it (`bin/ardia` beside `lib/ardia`).
        fs.script("/usr/bin/ardia", "#!/usr/bin/env sh\nexec \"/usr/lib/ardia/ardia-launch\" \"$@\"\n")
        fs.script("/usr/lib/ardia/ardia-launch", ardiaLaunch)
        fs.script("/usr/lib/ardia/chrome", "#!/bin/sh\nexec \"$(dirname -- \"$(readlink -f -- \"$0\")\")/ardia\" \"$@\"\n")
        fs.program("/usr/lib/ardia/ardia")
        fs.program("/usr/lib/ardia/chrome-sandbox")
        fs.script("/opt/ardia/bin/ardia", """
            #!/usr/bin/env sh
            ardia_bin_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
            exec "$ardia_bin_dir/../lib/ardia/ardia-launch" "$@"
            """)
        fs.script("/opt/ardia/lib/ardia/ardia-launch", ardiaLaunch)
        fs.program("/opt/ardia/lib/ardia/ardia")
        // Firefox and Zen start their program from a one-line script; Arch's Chromium from a small program.
        fs.script("/usr/bin/firefox", "#!/bin/sh\nexec /usr/lib/firefox/firefox \"$@\"\n")
        fs.program("/usr/lib/firefox/firefox")
        fs.links["/usr/lib/firefox/firefox-bin"] = "/usr/bin/firefox"
        fs.script("/usr/bin/zen-browser", "#!/bin/bash\n\nexec /opt/zen-browser-bin/zen-bin \"$@\"\n")
        fs.program("/opt/zen-browser-bin/zen-bin")
        fs.program("/usr/bin/chromium", size: 14424, naming: ["/lib64/ld-linux-x86-64.so.2", "/usr/lib/chromium/chromium",
                                                                "/usr/lib/chromiuromium/chromium", "chromium.desktop"])
        fs.program("/usr/lib/chromium/chromium", size: 300_000)
        fs.program("/usr/bin/bash")
        fs.links["/usr/bin/sh"] = "/usr/bin/bash"
        fs.program("/usr/bin/python3.13")
        fs.links["/usr/bin/python3"] = "/usr/bin/python3.13"
        // What Ardia's launcher runs besides its program.
        for name in ["dirname", "readlink", "stat", "tr", "grep", "findmnt"] { fs.program("/usr/bin/" + name) }
        return fs
    }()

    func program(_ path: String, _ fs: FakeFiles? = nil) -> LinuxLaunchers.Program {
        LinuxLaunchers.program(of: path, files: (fs ?? self.fs).files())
    }

    @Test func ardiasChainLeadsToItsProgram() {
        #expect(program("/usr/bin/ardia") == .program("/usr/lib/ardia/ardia"))
        #expect(program("/usr/lib/ardia/ardia-launch") == .program("/usr/lib/ardia/ardia"))
        #expect(program("/usr/lib/ardia/chrome") == .program("/usr/lib/ardia/ardia"))
        #expect(program("/opt/ardia/bin/ardia") == .program("/opt/ardia/lib/ardia/ardia"))
        #expect(program("/usr/lib/ardia/ardia") == .itself)
        // Its command-line tool, once installed, is one more program it can start: then it can't be told.
        var both = fs
        both.program("/usr/bin/cobalt")
        guard case .unknown = program("/usr/bin/ardia", both) else { Issue.record("two programs were told as one"); return }
    }

    @Test func firefoxZenAndArchsChromiumLeadToTheirPrograms() {
        #expect(program("/usr/bin/firefox") == .program("/usr/lib/firefox/firefox"))
        #expect(program("/usr/lib/firefox/firefox-bin") == .program("/usr/lib/firefox/firefox"))
        #expect(program("/usr/bin/zen-browser") == .program("/opt/zen-browser-bin/zen-bin"))
        #expect(program("/usr/bin/chromium") == .launcher("/usr/lib/chromium/chromium"))
        #expect(program("/usr/lib/chromium/chromium") == .itself)
    }

    @Test func aSmallProgramIsALauncherOnlyForOneProgramOfItsNameInAFolderOfItsOwn() {
        var fs = fs
        fs.program("/usr/bin/big", size: LinuxLaunchers.launcherLimit + 1, naming: ["/opt/big/big"])
        fs.program("/opt/big/big")
        fs.program("/usr/bin/tool", naming: ["/usr/lib/tool"])
        fs.files["/usr/lib/tool"] = FakeFiles.elf
        fs.program("/usr/bin/two", naming: ["/opt/a/two", "/opt/b/two"])
        fs.program("/opt/a/two")
        fs.program("/opt/b/two")
        fs.program("/usr/bin/runs", naming: ["/opt/runs/runs"])
        fs.script("/opt/runs/runs", "#!/bin/sh\nexec /opt/runs/real\n")
        for p in ["/usr/bin/big", "/usr/bin/tool", "/usr/bin/two", "/usr/bin/runs"] {
            #expect(program(p, fs) == .itself, "\(p)")
        }
    }

    @Test func aScriptThatCantBeToldClosesNothing() {
        var fs = fs
        fs.program("/opt/tool/tool")
        fs.script("/usr/bin/tool-cd", "#!/bin/sh\ncd /opt/tool && ./tool \"$@\"\n")
        fs.script("/usr/bin/tool-noexec", "#!/bin/sh\n/opt/tool/tool \"$@\"\n")
        fs.script("/usr/bin/tool-home", "#!/bin/sh\nexec \"$HOME/tool/tool\" \"$@\"\n")
        fs.script("/usr/bin/tool-twice", "#!/bin/sh\nTOOL=/opt/tool/tool\n[ -n \"$X\" ] && TOOL=/opt/other/tool\nexec \"$TOOL\" \"$@\"\n")
        fs.script("/usr/bin/tool-py", "#!/bin/sh\nexec python3 /opt/tool/main.py \"$@\"\n")
        fs.script("/usr/bin/tool-env-py", "#!/bin/sh\nexec /usr/bin/env PYTHONPATH=/opt/tool python3 -m tool \"$@\"\n")
        fs.script("/usr/bin/tool-sh", "#!/bin/sh\nexec sh /opt/tool/run.sh\n")
        fs.script("/usr/bin/tool-deep", "#!/bin/sh\nexec /usr/bin/tool-deep \"$@\"\n")
        // Another language's script is not read as a shell's, whatever it holds.
        fs.script("/usr/bin/tool-python", "#!/usr/bin/env python3\nimport os\nexec /opt/tool/tool \"$@\"\n")
        fs.script("/usr/bin/tool-perl", "#!/usr/bin/perl -w\nexec /opt/tool/tool \"$@\"\n")
        for p in ["/usr/bin/tool-cd", "/usr/bin/tool-noexec", "/usr/bin/tool-home", "/usr/bin/tool-twice", "/usr/bin/tool-py",
                  "/usr/bin/tool-env-py", "/usr/bin/tool-sh", "/usr/bin/tool-deep", "/usr/bin/tool-python", "/usr/bin/tool-perl"] {
            guard case let .unknown(why) = program(p, fs) else { Issue.record("\(p) was told: \(program(p, fs))"); continue }
            #expect(!why.isEmpty)
        }
        guard case let .unknown(why) = program("/usr/bin/tool-py", fs) else { return }
        #expect(why.contains("interpreter"))
        // The shells a `#!` line names, also through `env`.
        #expect(LinuxLaunchers.shell(of: "#!/usr/bin/env -S bash -e\n") == "bash")
        #expect(LinuxLaunchers.shell(of: "#! /bin/sh\n") == "sh")
        #expect(LinuxLaunchers.shell(of: "#!/usr/bin/python3\n") == "python3")
        #expect(LinuxLaunchers.shell(of: "echo\n") == nil)
    }

    /// What the chooser stores for `path`, through the real reading: chosen as a file, and as an entry's `Exec`.
    func stored(_ path: String, _ fs: FakeFiles) -> (chosen: [AppRule], entry: [AppRule], problem: String?) {
        let files = fs.files()
        let launched: (String) -> LinuxLaunchers.Program = { LinuxLaunchers.program(of: $0, files: files) }
        let chosen = DesktopApps.rules(chosen: path, isFolder: false, isExecutable: true, launched: launched)
        let entry = DesktopApps.app(id: "x.desktop", text: "[Desktop Entry]\nType=Application\nName=X\nExec=\(path) %U\n",
                                    locale: nil, path: files.path, isExecutable: files.isExecutable, resolve: files.resolve,
                                    launched: launched)
        return (chosen.rules, entry?.rules ?? [.binary(path: "not offered")], chosen.problem)
    }

    @Test func aScriptWhoseProgramIsNotCertainGivesNoRule() {
        var fs = fs
        for p in ["/usr/bin/sleep", "/usr/bin/zenity", "/usr/bin/flatpak", "/usr/bin/setsid", "/opt/app/app", "/opt/other/other",
                  "/opt/runtime/runtime", "/opt/app/dialog", "/opt/app/helper", "/opt/app/uninstaller", "/opt/game/game",
                  "/opt/dialog/dialog", "/home/u/apps/game"] {
            fs.program(p)
        }
        let scripts: [String: String] = [
            // A here-document's text is data, not commands.
            "heredoc": "#!/bin/sh\n: <<'DOC'\nexec /usr/bin/sleep \"$@\"\nDOC\nexec \"$HOME/apps/game\" \"$@\"\n",
            "heredoc-own": "#!/bin/sh\ncat <<EOF >&2\nexec /opt/other/other\nEOF\nexec \"$HOME/apps/game\" \"$@\"\n",
            "heredoc-exit": "#!/bin/sh\n/opt/app/app \"$@\" &\n: <<exit\nexec /opt/other/other \"$@\"\nexit\n",
            "herestring": "#!/bin/bash\nread -r X <<< /opt/other/other\nexec /opt/app/app \"$@\"\n",
            // An `exec` whose program can't be worked out is never passed over for another one.
            "unresolved": "#!/bin/sh\nif [ -n \"$GAME_HOME\" ]; then exec \"$GAME_HOME/game\" \"$@\"; fi\nexec /opt/app/app \"$@\"\n",
            "arguments": "#!/bin/sh\n[ $# -gt 0 ] && exec \"$@\"\nexec /opt/app/app\n",
            "substitution": "#!/bin/sh\nexec \"$(cat /etc/app-path)\" \"$@\"\n",
            "backquotes": "#!/bin/sh\nAPP=`cat /etc/app-path`\nexec /opt/app/app \"$@\"\n",
            // A program that runs a file it is given, or runs everything else: `flatpak run` closes every flatpak app.
            "flatpak": "#!/bin/sh\nexec /usr/bin/flatpak run org.x \"$@\"\n",
            "runtime": "#!/bin/sh\nexec /opt/runtime/runtime /opt/game/game.pck \"$@\"\n",
            // A program the whole system shares is never stored from a script, whatever the reading says.
            "shared": "#!/bin/sh\nexec /usr/bin/sleep \"$@\"\n",
            // An `exec` only where something failed, while the app itself runs without `exec`.
            "zenity": "#!/bin/sh\n[ -x /opt/app/app ] || exec /usr/bin/zenity --error --text=\"The app is missing\"\n/opt/app/app \"$@\"\n",
            "dialog": "#!/bin/sh\n[ -x /opt/app/app ] || exec /opt/app/dialog --error\n",
            "dialog-group": "#!/bin/sh\n[ -x /opt/app/app ] || {\n  exec /opt/app/dialog --error\n}\n",
            "dialog-if": "#!/bin/sh\nif [ ! -x /opt/app/app ]; then\n  exec /opt/app/dialog --error\nfi\n/opt/app/app \"$@\"\n",
            // Text run as commands, another script read, a trap, an alias, an `exec` in a function, a function
            // that takes the place of a command the reading relies on.
            "eval": "#!/bin/sh\nAPP=/opt/app/app\neval \"APP=/opt/other/other\"\nexec \"$APP\" \"$@\"\n",
            "source": "#!/bin/sh\nAPP=/opt/app/app\n. /etc/app.conf\nexec \"$APP\" \"$@\"\n",
            "trap": "#!/bin/bash\ntrap 'exec /opt/other/other' EXIT\nexec /opt/app/app \"$@\"\n",
            "alias": "#!/bin/sh\nalias exec='exec /opt/other/other'\nexec /opt/app/app \"$@\"\n",
            "function": "#!/bin/sh\nrun() {\n  exec /opt/app/app \"$@\"\n}\nrun \"$@\"\n",
            "function-line": "#!/bin/sh\nrun() { exec /usr/bin/sleep \"$@\"; }\n[ -n \"$X\" ] && run\nexec /opt/app/app \"$@\"\n",
            "case": "#!/bin/sh\ncase \"$1\" in\n  --cli) exec /opt/other/other ;;\nesac\nexec /opt/app/app \"$@\"\n",
            "dirname": "#!/bin/bash\ndirname() { echo /opt/other; }\nhere=$(dirname \"$0\")\nexec \"$here/other\" \"$@\"\n",
            "path": "#!/bin/sh\nPATH=/opt/other:$PATH\nexec other \"$@\"\n",
            // Something else runs after the last `exec`.
            "after": "#!/bin/sh\nif [ -n \"$X\" ]; then exec /opt/app/app \"$@\"; fi\n/opt/other/other \"$@\"\n",
            // The last `exec` in a place that isn't on the list: an `else`, a `case` arm on its own lines, after `&&`,
            // a guard that doesn't fail otherwise, a function with a `( )` body, a pipeline, a loop.
            "else-branch": "#!/bin/sh\nif [ \"$1\" != --uninstall ]; then\n/opt/app/app \"$@\"\nelse\nexec /opt/app/uninstaller\nfi\n",
            "case-lines": "#!/bin/sh\ncase \"$1\" in\n--run|\"\")\n/opt/app/app \"$@\"\n;;\n--uninstall)\nexec /opt/app/uninstaller\n;;\nesac\n",
            "and": "#!/bin/sh\nfalse && exec /opt/app/helper\n",
            "guard": "#!/bin/sh\nif ! [ -x /opt/app/app ]\nthen\nexec /opt/app/helper\nfi\n",
            "subshell-function": "#!/bin/sh\n/opt/app/app \"$@\"\nf() ( exec /opt/app/helper )\nexit 0\n",
            "pipe": "#!/bin/sh\n/opt/app/app \"$@\" | exec /opt/app/helper\n",
            "loop": "#!/bin/sh\n/opt/app/app \"$@\" &\nwhile false; do\nexec /opt/app/helper\ndone\n",
            // The app started without `exec` before an `exec` of something else, in either guard's form.
            "guard-and": "#!/bin/sh\n/opt/game/game \"$@\" &\n[ ! -x /opt/game/game ] && exec /opt/dialog/dialog --error\nexit 0\n",
            "guard-if": "#!/bin/sh\n/opt/game/game \"$@\" &\nif [ ! -x /opt/game/game ]; then\n  exec /opt/dialog/dialog --error\nfi\nexit 0\n",
            "before": "#!/bin/sh\n/opt/app/app \"$@\"\nexec /opt/app/helper --cleanup\n",
            "bgonly": "#!/bin/sh\n/opt/app/app \"$@\" &\nexec /opt/app/helper\n",
            // A program started through another one, in a substitution, in arithmetic, or in a process substitution.
            "setsid": "#!/bin/sh\nsetsid /opt/app/app \"$@\" &\nexec /opt/app/helper\n",
            "in-substitution": "#!/bin/sh\nX=$(/opt/app/app &)\nexec /opt/app/helper\n",
            "exec-in-substitution": "#!/bin/sh\nX=$(exec /opt/app/helper)\nexec /opt/app/app\n",
            "arithmetic": "#!/bin/bash\n((/opt/app/app &))\nexec /opt/app/helper\n",
            "process-substitution": "#!/bin/bash\ngrep x <(/opt/app/app)\nexec /opt/app/helper\n",
            "default-value": "#!/bin/bash\nAPP=/opt/app/app\n: \"${APP:=/opt/app/helper}\"\nexec \"$APP\"\n",
        ]
        for (name, text) in scripts { fs.script("/usr/bin/s-" + name, text) }
        for name in scripts.keys.sorted() {
            let path = "/usr/bin/s-" + name
            guard case .unknown = program(path, fs) else { Issue.record("\(name) was told: \(program(path, fs))"); continue }
            let rules = stored(path, fs)
            #expect(rules.chosen.isEmpty && rules.entry.isEmpty, "\(name) gave rules: \(rules)")
            #expect(rules.problem?.contains("would close nothing") == true, "\(name)")
        }
    }

    /// `program` for a script with `text` at `/usr/bin/s` (with `/opt/app/app` and `/opt/app/helper` installed), and the
    /// rules the chooser stores for it both ways.
    func told(_ text: String) -> (program: LinuxLaunchers.Program, chosen: [AppRule], entry: [AppRule]) {
        var fs = fs
        fs.program("/opt/app/app")
        fs.program("/opt/app/helper")
        fs.script("/usr/bin/s", text)
        let rules = stored("/usr/bin/s", fs)
        return (program("/usr/bin/s", fs), rules.chosen, rules.entry)
    }

    @Test func anExecAtTheTopLevelIsTold() {
        let result = told("""
            #!/bin/sh
            here=$(dirname "$(readlink -f "$0")")
            log() { printf '%s\n' "$*" >&2; }
            [ -d "$HOME/.cache" ] || log "no cache"
            export APP_MODE=window
            exec /opt/app/app --window "$@"
            """)
        #expect(result.program == .program("/opt/app/app"))
        #expect(result.chosen == [.binary(path: "/opt/app/app")] && result.entry == [.binary(path: "/opt/app/app")])
        // Not as one of a list, in a pipeline, in the background, in a group, a `case` arm, a loop or a function
        // (whatever its body), even with nothing else in the script.
        for text in ["true && exec /opt/app/app", "exec /opt/app/app || exit 1", "printf x | exec /opt/app/app",
                     "exec /opt/app/app &", "{ exec /opt/app/app; }", "( exec /opt/app/app )",
                     "case \"$1\" in\n  *) exec /opt/app/app ;;\nesac", "while :; do exec /opt/app/app; done",
                     "for a in 1; do exec /opt/app/app; done", "run() if :; then exec /opt/app/app; fi\nrun\nexit 1"] {
            guard case .unknown = told("#!/bin/sh\n\(text)\n").program else { Issue.record("\(text) was told"); continue }
        }
    }

    @Test func anExecInAPlainIfIsToldWhenTheScriptOtherwiseFails() {
        let result = told("""
            #!/bin/sh
            if [ -x /opt/app/app ] && [ -n "$DISPLAY" ]; then
              exec /opt/app/app "$@"
            fi
            echo "can't start the app" >&2
            exit 1
            """)
        #expect(result.program == .program("/opt/app/app"))
        #expect(result.chosen == [.binary(path: "/opt/app/app")] && result.entry == [.binary(path: "/opt/app/app")])
        // With an `else` or `elif`, inside another `if`, or when the script ends well otherwise, it is not told.
        for text in ["if [ -x /opt/app/app ]; then exec /opt/app/app; else echo no; fi\nexit 1",
                     "if [ -n \"$A\" ]; then :; elif [ -x /opt/app/app ]; then exec /opt/app/app; fi\nexit 1",
                     "if [ -n \"$A\" ]; then if [ -x /opt/app/app ]; then exec /opt/app/app; fi; fi\nexit 1",
                     "if [ -x /opt/app/app ]; then exec /opt/app/app; fi\nexit 0",
                     "if [ -x /opt/app/app ]; then exec /opt/app/app; fi\necho missing"] {
            guard case .unknown = told("#!/bin/sh\n\(text)\n").program else { Issue.record("\(text) was told"); continue }
        }
    }

    @Test func anEarlierExecOfTheSameProgramIsTold() {
        // Ardia's launcher starts its program with another switch from inside a loop, before its last `exec`.
        let same = told("""
            #!/bin/sh
            for argument in "$@"; do
              if [ "$argument" = --safe ]; then exec /opt/app/app --safe-mode "$@"; fi
            done
            exec /opt/app/app "$@"
            """)
        #expect(same.program == .program("/opt/app/app"))
        #expect(same.chosen == [.binary(path: "/opt/app/app")] && same.entry == [.binary(path: "/opt/app/app")])
        let other = told("#!/bin/sh\nfor a in \"$@\"; do\n  [ \"$a\" = --x ] && exec /opt/app/helper\ndone\nexec /opt/app/app \"$@\"\n")
        guard case .unknown = other.program else { Issue.record("another program was passed over"); return }
        // Never from a function, even the same program.
        let function = told("#!/bin/sh\nsafe() { exec /opt/app/app --safe-mode; }\n[ -n \"$SAFE\" ] && safe\nexec /opt/app/app \"$@\"\n")
        guard case .unknown = function.program else { Issue.record("an exec in a function was read"); return }
    }

    @Test func aScriptThatChecksForAnOptionalProgramIsToldByItsOwn() {
        var fs = fs
        fs.program("/opt/app/app")
        // An `exec` of a program the script runs only after checking it is executable, and of one by name that isn't
        // installed: neither can run instead of the app here, so they are passed over (Ardia's command-line tool).
        fs.script("/usr/bin/optional", """
            #!/bin/sh
            exec >/dev/null 2>&1
            if [ -n "$TOOL" ] && [ -x "$TOOL" ]; then
              exec "$TOOL" "$@"
            fi
            if [ -f /.flatpak-info ]; then exec cobalt "$@"; fi
            exec /opt/app/app "$@" 2>/dev/null
            echo "can't start the app" >&2
            exit 1
            """)
        #expect(program("/usr/bin/optional", fs) == .program("/opt/app/app"))
        #expect(stored("/usr/bin/optional", fs).chosen == [.binary(path: "/opt/app/app")])
        #expect(stored("/usr/bin/optional", fs).entry == [.binary(path: "/opt/app/app")])
        // Checked under another name, or in an `else`, it is not optional.
        fs.script("/usr/bin/other-check", "#!/bin/sh\nif [ -x \"$A\" ]; then exec \"$B\"; fi\nexec /opt/app/app\n")
        fs.script("/usr/bin/else", "#!/bin/sh\nif [ -x \"$A\" ]; then :; else exec \"$A\"; fi\nexec /opt/app/app\n")
        // Passed over only directly in a plain `if`'s `then`, as Ardia has them: not in a loop or an `&&` list.
        fs.script("/usr/bin/loop-missing", "#!/bin/sh\nfor a in \"$@\"; do exec cobalt; done\nexec /opt/app/app\n")
        fs.script("/usr/bin/and-checked", "#!/bin/sh\n[ -x \"$A\" ] && exec \"$A\"\nexec /opt/app/app\n")
        for p in ["/usr/bin/other-check", "/usr/bin/else", "/usr/bin/loop-missing", "/usr/bin/and-checked"] {
            guard case .unknown = program(p, fs) else { Issue.record("\(p) was told"); continue }
        }
        // Ardia, the real way: through the chooser too.
        #expect(stored("/usr/bin/ardia", fs).entry == [.binary(path: "/usr/lib/ardia/ardia")])
        #expect(stored("/usr/bin/chromium", fs).entry == [.binary(path: "/usr/bin/chromium"), .binary(path: "/usr/lib/chromium/chromium")])
    }

    @Test func aScriptInTheUsersFolderIsReadTheSameWay() {
        var fs = fs
        fs.script("/home/u/.local/bin/notes", """
            #!/bin/bash
            # Starts the notes app with the work profile.
            export NOTES_PROFILE=work
            exec -a notes env GDK_BACKEND=wayland /home/u/apps/notes/notes-bin --profile="$NOTES_PROFILE" "$@"
            """)
        fs.program("/home/u/apps/notes/notes-bin")
        fs.links["/home/u/bin/notes"] = "/home/u/.local/bin/notes"
        fs.script("/home/u/.local/bin/beside", "#!/bin/sh\nhere=\"$(dirname \"$0\")\"\nexec \"$here/beside-bin\" \"$@\"\n")
        fs.program("/home/u/.local/bin/beside-bin")
        #expect(program("/home/u/.local/bin/notes", fs) == .program("/home/u/apps/notes/notes-bin"))
        #expect(program("/home/u/bin/notes", fs) == .program("/home/u/apps/notes/notes-bin"))
        #expect(program("/home/u/.local/bin/beside", fs) == .program("/home/u/.local/bin/beside-bin"))
        // Without `readlink`, `$0`'s folder is the one it was started from: here a link's, where nothing is.
        fs.links["/home/u/bin/beside"] = "/home/u/.local/bin/beside"
        guard case .unknown = program("/home/u/bin/beside", fs) else { Issue.record("the link's folder was not used"); return }
    }

    @Test func interpretersAreToldByTheirNameWithoutAVersion() {
        for p in ["/usr/bin/python3", "/usr/bin/python3.13", "/usr/bin/bash", "/bin/sh", "/usr/bin/node", "/usr/lib/jvm/bin/java",
                  "/usr/bin/electron33", "/usr/bin/lua5.4", "/usr/bin/env"] {
            #expect(LinuxLaunchers.isInterpreter(p), "\(p)")
        }
        for p in ["/usr/lib/firefox/firefox", "/usr/bin/shotwell", "/usr/bin/nodejs-tool", "/usr/lib/ardia/ardia", "/usr/bin/x264"] {
            #expect(!LinuxLaunchers.isInterpreter(p), "\(p)")
        }
    }

    @Test func aRuleForAScriptOrAnInterpreterIsShownAsClosingNothing() {
        let script: (String) -> Bool = { $0 == "/usr/bin/ardia" }
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/bin/ardia"), resolve: { $0 }, isScript: script)?.contains("script") == true)
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/bin/python3"), resolve: { $0 }, isScript: script)?.contains("interpreter") == true)
        #expect(LinuxAppRules.notEnforced(.binary(path: "/usr/lib/ardia/ardia"), resolve: { $0 }, isScript: script) == nil)
        // A real script on disk, read by default.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("launch").path
        FileManager.default.createFile(atPath: file, contents: Data("#!/bin/sh\nexec /opt/x/x\n".utf8))
        #expect(LinuxAppRules.notEnforced(.binary(path: file)) != nil)
        #expect(LinuxAppRules.notEnforced(.binary(path: folder.path + "/missing")) == nil)
    }

    @Test func theBackstopDropsInterpreterRulesWithoutReadingScripts() {
        let config = Configuration(blocks: [Block(name: "Apps", apps: [.binary(path: "/usr/bin/python3"), .binary(path: "/usr/lib/ardia/ardia"),
                                                                       .binary(path: "/usr/bin/ardia")])])
        let policy = EffectivePolicy(configuration: config, at: Date(), usage: [:], allowancesSuspended: true, clock: WeekClock())
        let apps = LinuxAppRules.enforced(policy, resolve: { $0 }).active.flatMap(\.block.apps)
        #expect(apps == [.binary(path: "/usr/lib/ardia/ardia"), .binary(path: "/usr/bin/ardia")])
    }
}
