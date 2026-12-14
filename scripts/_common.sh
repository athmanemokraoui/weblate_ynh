#!/bin/bash

#=================================================
# COMMON VARIABLES AND CUSTOM HELPERS
#=================================================

debian_maj_version=$(sed 's/\..*//' /etc/debian_version)

if [ "$debian_maj_version" -eq 9 ] ; then
    weblate_pypath="python3.5"
elif [ "$debian_maj_version" -eq 10 ] ; then
    weblate_pypath="python3.7"
elif [ "$debian_maj_version" -eq 11 ] ; then
    weblate_pypath="python3.9"
elif [ "$debian_maj_version" -eq 12 ] ; then
    weblate_pypath="python3.11"
elif [ "$debian_maj_version" -eq 13 ] ; then
    weblate_pypath="python3.13"
elif [ "$debian_maj_version" -eq 14 ] ; then
    weblate_pypath="python3.15"
else
    ynh_die "Unsupported Debian version: $debian_maj_version (only Debian 9-14 are supported)"
fi

# Set the forge-related variables (github_username, github_token, gitlab_username, gitlab_token)
# based on the user's choice of forge.
#
# Handles case-insensitive matching: "github", "GitHub", "GITHUB" all work.
# This fixes a long-standing bug where the original `if [ "${used_forge:-}" = "GitHub" ]`
# never matched because the manifest stores the lowercase key "github".
set_forge_variables() {
    case "${used_forge:-}" in
        github|GitHub|GITHUB)
            github_username="${forge_username:-}"
            github_token="${forge_token:-}"
            gitlab_username="None"
            gitlab_token="None"
            ;;
        gitlab|GitLab|GITLAB)
            github_username="None"
            github_token="None"
            gitlab_username="${forge_username:-}"
            gitlab_token="${forge_token:-}"
            ;;
        "")
            # No forge configured — that's OK, user can configure later via web UI
            github_username="None"
            github_token="None"
            gitlab_username="None"
            gitlab_token="None"
            ;;
        *)
            ynh_die "Unknown forge: '$used_forge' (expected: github or gitlab)"
            ;;
    esac
}

# Returns 0 (true) if the user selected GitHub as their forge, 1 (false) otherwise.
# Case-insensitive — matches "github", "GitHub", "GITHUB".
is_github_forge() {
    case "${used_forge:-}" in
        github|GitHub|GITHUB) return 0 ;;
        *) return 1 ;;
    esac
}

# Get the OpenSSL library directory for the current Debian architecture.
# Used as BORG_OPENSSL_PREFIX when building borgbackup from source via pip.
# Returns the directory containing libssl.so.* — falls back to a hardcoded
# list of known paths if pkg-config is not available or returns nothing.
get_openssl_libdir() {
    local libdir
    if command -v pkg-config >/dev/null 2>&1; then
        libdir="$(pkg-config --variable=libdir openssl 2>/dev/null || true)"
    fi
    if [ -n "$libdir" ] && [ -d "$libdir" ]; then
        echo "$libdir"
        return
    fi
    case "$(dpkg --print-architecture)" in
        amd64) echo /usr/lib/x86_64-linux-gnu ;;
        arm64) echo /usr/lib/aarch64-linux-gnu ;;
        armhf) echo /usr/lib/arm-linux-gnueabihf ;;
        i386)  echo /usr/lib/i386-linux-gnu ;;
        riscv64) echo /usr/lib/riscv64-linux-gnu ;;
        s390x) echo /usr/lib/s390x-linux-gnu ;;
        powerpc) echo /usr/lib/powerpc-linux-gnu ;;
        ppc64el) echo /usr/lib/powerpc64le-linux-gnu ;;
        *)     echo /usr/lib ;;
    esac
}

# Create the gunicorn environment file on first use only, so that manual
# tuning survives upgrades. Workers follow the CPU count, bounded to 2-4
# because each Weblate worker uses a lot of memory.
generate_gunicorn_env() {
    local env_file="$install_dir/gunicorn.env"
    local workers

    if [ ! -f "$env_file" ]; then
        workers="$(nproc 2>/dev/null || echo 2)"
        if [ "$workers" -lt 2 ]; then workers=2; fi
        if [ "$workers" -gt 4 ]; then workers=4; fi
        printf 'GUNICORN_WORKERS=%s\nGUNICORN_THREADS=8\n' "$workers" > "$env_file"
    fi

    chown "$app:$app" "$env_file"
    chmod 600 "$env_file"
}

# Set $key to the Django SECRET_KEY, keeping the existing one when there is one.
load_secret_key() {
    key="$(ynh_app_setting_get --key=secret_key)"
    if [ -z "$key" ] && [ -f "$install_dir/settings.py" ]; then
        key="$(sed -n 's/^SECRET_KEY = "\(.*\)"$/\1/p' "$install_dir/settings.py" | head -n1)"
    fi
    if [ -z "$key" ]; then
        key="$(ynh_string_random --length=50)"
    fi
    ynh_app_setting_set --key=secret_key --value="$key"
}

# Create the virtual environment and install Weblate with its dependencies.
# Optional argument: a "pip freeze" file to install from.
install_weblate_venv() {
    local requirements="${1:-}"
    local pip="$install_dir/venv/bin/pip"
    local openssl_prefix
    openssl_prefix="$(get_openssl_libdir)/"

    pushd "$install_dir" || ynh_die "Cannot enter $install_dir"
        ynh_exec_as_app python3 -m venv "$install_dir/venv"
        ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir --upgrade pip setuptools wheel pkgconfig gunicorn

        if [ -n "$requirements" ] && [ -f "$requirements" ]; then
            ynh_hide_warnings ynh_exec_as_app BORG_OPENSSL_PREFIX="$openssl_prefix" "$pip" install --no-cache-dir -r "$requirements"
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir --force-reinstall --no-deps --no-binary :all: cffi
        else
            # Workaround for https://github.com/WeblateOrg/weblate/issues/17573
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir --upgrade django-otp==1.6.3
            # PyGObject >= 3.51 needs girepository-2.0, missing on Debian 12
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir --upgrade pip PyGObject==3.50.0
            # https://docs.weblate.org/en/weblate-4.11/admin/install/venv-debian.html#python-modules
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir --force-reinstall --no-binary :all: cffi
            ynh_hide_warnings ynh_exec_as_app BORG_OPENSSL_PREFIX="$openssl_prefix" "$pip" install --no-cache-dir Weblate=="$(ynh_app_upstream_version)"
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir psycopg2-binary ruamel.yaml aeidon phply boto3 google openai
            ynh_hide_warnings ynh_exec_as_app "$pip" install --no-cache-dir django_sendmail_backend
        fi

        ynh_exec_as_app "$pip" freeze > "$install_dir/venv_requirements.txt"
        ynh_safe_rm "$install_dir/.cache/pip"
    popd || ynh_die "Cannot leave $install_dir"
}

# Write the hub configuration used for GitHub pull requests.
configure_hub() {
    mkdir -p "$install_dir/.config"
    ynh_config_add --template="hub_config" --destination="$install_dir/.config/hub"
    echo 'eval "$(hub alias -s /bin/bash)"' > "$install_dir/.bashrc"
}

# Create a dedicated systemd socket config
#
# usage: ynh_config_add_systemd_socket [--socket=socket] [--template=template]
# | arg: --socket=      - Socket name (optional, `$app` by default)
# | arg: --template=    - Name of template file (optional, this is 'systemd' by default, meaning `../conf/systemd.socket` will be used as template)
#
# This will use the template `../conf/<templatename>.socket`.
#
# See the documentation of `ynh_config_add` for a description of the template
# format and how placeholders are replaced with actual variables.
ynh_config_add_systemd_socket() {
    # ============ Argument parsing =============
    local -A args_array=([s]=socket= [t]=template=)
    local socket
    local template
    ynh_handle_getopts_args "$@"
    socket="${socket:-$app}"
    template="${template:-systemd.socket}"
    # ===========================================

    ynh_config_add --template="$template" --destination="/etc/systemd/system/$socket.socket"

    systemctl enable "$socket.socket" --quiet
    systemctl daemon-reload
}


# Remove the dedicated systemd socket config
#
# usage: ynh_config_remove_systemd socket
# | arg: socket   - Socket name (optionnal, $app by default)
ynh_config_remove_systemd_socket() {
    local socket="${1:-$app}"
    if [ -e "/etc/systemd/system/$socket.socket" ]; then
        # NOTE: must target "$socket.socket" explicitly — `systemctl stop $socket`
        # would resolve to "$socket.service" and silently leave the socket unit
        # enabled in systemd, causing errors on next boot.
        ynh_systemctl --service="$socket.socket" --action=stop
        systemctl disable "$socket.socket" --quiet
        ynh_safe_rm "/etc/systemd/system/$socket.socket"
        systemctl daemon-reload
    fi
}
