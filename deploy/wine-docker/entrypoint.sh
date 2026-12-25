#!/usr/bin/env bash
set -euo pipefail

display="${DISPLAY:-:99}"
screen="${XVFB_SCREEN:-1024x768x16}"

# A container restart (docker restart, or restart: unless-stopped kicking in
# after the process exits) reuses the container filesystem, so the lock and
# socket from the previous run are still in /tmp and Xvfb aborts with
#   Fatal server error: Server is already active for display N
# Nothing else can hold them - this is our own container - so clear them first.
display_num="${display#:}"
display_num="${display_num%%.*}"
rm -f "/tmp/.X${display_num}-lock" "/tmp/.X11-unix/X${display_num}"

Xvfb "${display}" -screen 0 "${screen}" >/tmp/xvfb.log 2>&1 &
xvfb_pid="$!"

cleanup() {
    kill "${xvfb_pid}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

sleep 2

if [ "$#" -gt 0 ]; then
    exec "$@"
fi

python_exe='C:\Python311\python.exe'
ready_marker="${WINEPREFIX}/.mt5-grpc-python-ready"
packages_marker="${WINEPREFIX}/.mt5-grpc-python-packages-v2-ready"
vcrun_marker="${WINEPREFIX}/.mt5-grpc-vcrun2022-ready"
numpy_spec="${NUMPY_SPEC:-numpy<2}"
mt5_setup_url="${MT5_SETUP_URL:-https://download.mql5.com/cdn/web/metaquotes.software.corp/mt5/mt5setup.exe}"
mt5_terminal_path="${MT5_TERMINAL_PATH:-C:\Program Files\MetaTrader 5\terminal64.exe}"
mt5_terminal_file="${WINEPREFIX}/drive_c/Program Files/MetaTrader 5/terminal64.exe"
mt5_installer="/tmp/mt5setup.exe"
mt5_install_timeout="${MT5_INSTALL_TIMEOUT:-180}"

wait_for_file() {
    local path="$1"
    local timeout="$2"
    local elapsed=0

    while [ "${elapsed}" -lt "${timeout}" ]; do
        if [ -f "${path}" ]; then
            return 0
        fi

        sleep 5
        elapsed=$((elapsed + 5))
    done

    return 1
}

# On the first start with a new Wine version, wineboot upgrades the prefix and
# offers to install Mono and Gecko in a dialog. Nobody can answer it under Xvfb,
# so the start hangs there for good. MT5 and Python need neither, so both are
# switched off for this one command.
WINEDLLOVERRIDES="mscoree,mshtml=" wineboot --init
wine reg add "HKEY_CURRENT_USER\\Software\\Wine" /v Version /t REG_SZ /d "win10" /f


if [ ! -f "${vcrun_marker}" ]; then
    echo "Installing Microsoft VC++ runtime into Wine prefix."
    WINETRICKS_SUPER_QUIET=1 winetricks -q vcrun2022
    wineserver -w
    touch "${vcrun_marker}"
fi

if [ ! -f "${ready_marker}" ]; then
    wine /opt/installers/python-installer.exe /quiet InstallAllUsers=1 PrependPath=1 Include_test=0 TargetDir=C:\\Python311
    wineserver -w
    touch "${ready_marker}"
fi

if [ ! -f "${packages_marker}" ]; then
    wine "${python_exe}" -m pip install --upgrade pip setuptools wheel
    wine "${python_exe}" -m pip install --force-reinstall "${numpy_spec}"
    wine "${python_exe}" -m pip install -e 'Z:\app\mt5_grpc_proto' -e 'Z:\app\mt5_grpc_server'
    touch "${packages_marker}"
fi

if [ ! -f "${mt5_terminal_file}" ]; then
    echo "MetaTrader 5 is missing. Downloading installer from ${mt5_setup_url}."
    wget -O "${mt5_installer}" "${mt5_setup_url}"

    installer_exit=0
    wine "${mt5_installer}" /auto || installer_exit="$?"
    wineserver -w || true
    rm -f "${mt5_installer}"

    if [ "${installer_exit}" -ne 0 ]; then
        echo "MetaTrader 5 installer exited with code ${installer_exit}; checking whether installation completed anyway."
    fi

    wait_for_file "${mt5_terminal_file}" "${mt5_install_timeout}" || true
fi

if [ ! -f "${mt5_terminal_file}" ]; then
    echo "MetaTrader 5 installation failed: ${mt5_terminal_file} was not found after ${mt5_install_timeout}s." >&2
    echo "Try increasing MT5_INSTALL_TIMEOUT or run an interactive shell to inspect /wineprefix." >&2
    exit 1
fi

echo "MetaTrader 5 found at ${mt5_terminal_file}."

# Generate an MT5 startup config so the headless terminal enables AutoTrading
# automatically (there is no GUI to click the "Algo Trading" button under Xvfb).
# [Experts] Enabled=1 turns on the AutoTrading toolbar button; AllowLiveTrading=1
# is the "Allow Algorithmic Trading" option. A [Common] section is added only when
# MT5_LOGIN is provided, so the terminal can also auto-login. MT5 expects CRLF.
autostart_ini="${WINEPREFIX}/drive_c/mt5-autostart.ini"
autostart_ini_win='C:\mt5-autostart.ini'
{
    if [ -n "${MT5_LOGIN:-}" ]; then
        printf '[Common]\r\n'
        printf 'Login=%s\r\n' "${MT5_LOGIN}"
        printf 'Password=%s\r\n' "${MT5_PASSWORD:-}"
        printf 'Server=%s\r\n' "${MT5_SERVER:-}"
    fi
    printf '[Experts]\r\n'
    printf 'AllowLiveTrading=1\r\n'
    printf 'Enabled=1\r\n'
    printf 'AllowDllImport=1\r\n'
    printf 'Account=0\r\n'
    printf 'Profile=0\r\n'
} > "${autostart_ini}"

# MT5 LiveUpdate downloads a new build in the background and applies it at the
# next start. In a container that means a plain restart can swap the terminal
# binary, days after the download and with nobody watching. The terminal keeps
# its downloads in <data dir>/liveupdate, so a regular file under that name
# leaves it nowhere to put them. The data dir is named after the MD5 of the
# upper-cased install path in UTF-16LE.
mt5_install_dir="${mt5_terminal_path//\//\\}"
mt5_install_dir="${mt5_install_dir%\\*}"
mt5_data_id="$(printf '%s' "${mt5_install_dir^^}" | iconv -f UTF-8 -t UTF-16LE | md5sum | cut -c1-32)"
mt5_data_dir="${WINEPREFIX}/drive_c/users/$(id -un)/AppData/Roaming/MetaQuotes/Terminal/${mt5_data_id^^}"
liveupdate_path="${mt5_data_dir}/liveupdate"

if [ "${MT5_LIVEUPDATE:-false}" = "true" ]; then
    if [ -f "${liveupdate_path}" ]; then
        rm -f "${liveupdate_path}"
    fi
    echo "MT5 LiveUpdate is allowed: the terminal may replace itself at any start."
else
    if [ -d "${liveupdate_path}" ]; then
        rm -rf "${liveupdate_path}"
    fi
    mkdir -p "${mt5_data_dir}"
    echo "LiveUpdate is blocked on purpose, see MT5_LIVEUPDATE." > "${liveupdate_path}"
    echo "MT5 LiveUpdate is blocked (set MT5_LIVEUPDATE=true to allow it)."
fi

wine "${mt5_terminal_path}" "/config:${autostart_ini_win}" >/tmp/mt5-terminal.log 2>&1 &
sleep "${MT5_STARTUP_DELAY:-20}"

host="${GRPC_HOST:-0.0.0.0}"
port="${GRPC_PORT:-50051}"

verbose_args=()
if [ "${GRPC_VERBOSE:-false}" = "true" ]; then
    verbose_args+=(--verbose)
fi

exec wine "${python_exe}" -m mt5_grpc_server.grpc_server \
    --host "${host}" \
    --port "${port}" \
    "${verbose_args[@]}" \
    "$@"
