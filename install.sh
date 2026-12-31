#!/usr/bin/env bash
set -euo pipefail
umask 077

install_command() {
    cat > "$1" <<'SH'
#!/usr/bin/env bash
set -u

install_dir=/opt/hitch-panel
config="$install_dir/config.json"
service=hitch-panel.service
case "${1:-}" in
    start|stop|restart|status) exec systemctl --no-pager "$1" "$service" ;;
    logs) shift; exec journalctl -u "$service" "$@" ;;
    "") [[ -t 0 && -t 1 ]] || exec systemctl --no-pager status "$service" ;;
    *) cd "$install_dir" || exit 1; exec "$install_dir/hitch-panel" --config "$config" "$@" ;;
esac

[[ $EUID -eq 0 ]] || { echo "请以 root 运行 Hitch Panel 管理菜单。" >&2; exit 1; }

while true; do
    printf '\nHitch Panel 管理\n'
    printf ' 1. 查看服务状态\n 2. 重置管理员密码\n 3. 更换面板域名\n'
    printf ' 4. 启动服务\n 5. 停止服务\n 6. 重启服务\n 7. 查看日志\n 8. 一键更新面板\n 9. 卸载面板\n 0. 退出\n'
    read -rp "请选择: " choice || break
    case "$choice" in
        0) break ;;
        1) systemctl --no-pager status "$service" ;;
        2)
            user=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("default_user") or "admin")' "$config") || continue
            read -rp "管理员用户名 [$user]: " new_user || break
            user="${new_user:-$user}"
            read -rsp "为 $user 输入新密码（至少 8 位）: " password || break
            printf '\n'
            read -rsp "再次输入新密码: " confirm || break
            printf '\n'
            if [[ ${#password} -lt 8 || "$password" != "$confirm" ]]; then
                echo "密码至少需要 8 位，两次输入须一致。"
            else
                if printf '%s\n' "$password" | (cd "$install_dir" && "$install_dir/hitch-panel" --config "$config" --reset-user "$user"); then
                    echo "管理员 $user 的密码已重置。"
                fi
            fi
            unset password confirm
            ;;
        3)
            echo "请先将新域名解析到本机，并在 Telegram「我的授权」中修改绑定域名。"
            read -rp "新面板域名（留空返回）: " domain || break
            [[ -n "$domain" ]] || continue
            installer=$(mktemp) || continue
            if curl -fsSL --connect-timeout 10 --max-time 45 \
                https://raw.githubusercontent.com/Grandova/Hitch/main/install.sh -o "$installer"; then
                bash "$installer" --domain "$domain"
            fi
            rm -f -- "$installer"
            ;;
        4) systemctl start "$service" ;;
        5) systemctl stop "$service" ;;
        6) systemctl restart "$service" ;;
        7) journalctl -u "$service" -n 100 --no-pager ;;
        8)
            installer=$(mktemp) || continue
            ref=$(curl -fsSL --connect-timeout 5 --max-time 10 -H 'Accept: application/vnd.github.sha' \
                https://api.github.com/repos/Grandova/Hitch/commits/main 2>/dev/null)
            [[ "$ref" =~ ^[0-9a-f]{40}$ ]] || ref=main
            if curl -fsSL --retry 2 --connect-timeout 10 --max-time 45 \
                "https://raw.githubusercontent.com/Grandova/Hitch/$ref/install.sh" -o "$installer" &&
                bash "$installer" --update-only; then
                rm -f -- "$installer"
                exec /usr/local/bin/hitch-panel
            fi
            rm -f -- "$installer"
            ;;
        9)
            read -rp "确认卸载面板程序和服务，保留配置和数据？输入 YES: " confirm || break
            [[ "$confirm" == YES ]] || continue
            if systemctl disable --now "$service" && systemctl disable --now hitch-panel-renew.timer; then
                rm -f -- /etc/systemd/system/hitch-panel.service /etc/systemd/system/hitch-panel-renew.service \
                    /etc/systemd/system/hitch-panel-renew.timer /etc/letsencrypt/renewal-hooks/deploy/hitch-panel \
                    "$install_dir/hitch-panel" /usr/local/bin/hitch-panel
                systemctl daemon-reload
                echo "已卸载 Hitch Panel。配置、授权和数据保存在 $install_dir。"
                exit 0
            fi
            ;;
        *) echo "无效选项。" ;;
    esac
done
SH
    install -Dm755 "$1" /usr/local/bin/hitch-panel
}

copy_database() {
    python3 - "$1" "$2" <<'PY'
import pathlib
import sqlite3
import sys

source, target = map(pathlib.Path, sys.argv[1:])
with sqlite3.connect(source.as_uri() + "?mode=ro", uri=True) as old:
    old.execute("SELECT 1 FROM users LIMIT 1")
    with sqlite3.connect(target) as new:
        old.backup(new)
PY
}

install_panel() (
    [[ $EUID -eq 0 ]] || { echo "请以 root 运行安装脚本。" >&2; exit 1; }

    local arch sha
    case "$(uname -s):$(uname -m)" in
        Linux:x86_64) arch=amd64; sha=4dcfef3d339c9a0a9e4664329c00e00019a7e109c573da24c5ece9a0a844b617 ;;
        Linux:aarch64|Linux:arm64) arch=arm64; sha=abe686624cecedbe317457be0d137ac5bb545e4ea1c0bef8e832359c400b615b ;;
        *) echo "Hitch Panel 仅支持 Linux amd64 和 arm64。" >&2; exit 1 ;;
    esac
    [[ -d /run/systemd/system ]] || { echo "需要运行中的 systemd。" >&2; exit 1; }

    local domain="${1:-}" update_only="${2:-}"
    if [[ -z "$domain" ]]; then
        read -rp "请输入面板域名（例如 panel.example.com）: " domain </dev/tty
    fi
    domain=${domain,,}
    if [[ ! "$domain" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ || ${#domain} -gt 253 ]]; then
        echo "请输入可公开解析的域名，例如 panel.example.com。" >&2
        exit 1
    fi

    local -a missing=()
    local command
    for command in curl gzip python3 certbot; do
        [[ -n "$update_only" && "$command" == certbot ]] && continue
        command -v "$command" >/dev/null || missing+=("$command")
    done
    if (( ${#missing[@]} )); then
        if command -v apt-get >/dev/null; then
            apt-get update
            DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates "${missing[@]}"
        elif command -v dnf >/dev/null; then
            dnf install -y ca-certificates "${missing[@]}"
        elif command -v yum >/dev/null; then
            yum install -y ca-certificates "${missing[@]}"
        else
            printf '请先安装: %s\n' "${missing[*]}" >&2
            exit 1
        fi
    fi

    local install_dir=/opt/hitch-panel
    local legacy_dir=/opt/betraypanel
    local config="$install_dir/config.json"
    local systemd_dir=/etc/systemd/system
    local cert_name="hitch-panel-$domain"
    local cert_dir="/etc/letsencrypt/live/$cert_name"
    local asset="hitch-panel_linux_$arch.gz"
    local work previous_service="" switched=0 password="" had_config=0 previous_domain=""
    local backup="" db_path="" snapshot=0
    if [[ -n "${1:-}" && ( ! -s "$config" || ! -x "$install_dir/hitch-panel" ) ]]; then
        echo "请先安装 Hitch Panel。" >&2
        exit 1
    fi
    mkdir -p "$install_dir/data"
    exec 9<"$install_dir"
    flock -n 9 || { echo "已有面板安装或更新正在运行。" >&2; exit 1; }
    work=$(mktemp -d "$install_dir/.install.XXXXXX")
    trap '
        status=$?
        if (( status != 0 && switched )); then
            if (( snapshot )); then
                systemctl stop hitch-panel.service
                copy_database "$backup/hitch-panel.db" "$db_path"
            else
                systemctl stop hitch-panel.service >/dev/null 2>&1 || true
            fi
            if [[ -f "$work/previous-config.json" ]]; then
                mv -f "$work/previous-config.json" "$config"
                if [[ -f "$work/previous-binary" ]]; then mv -f "$work/previous-binary" "$install_dir/hitch-panel"; fi
                if [[ -n "$previous_domain" && -z "$update_only" ]]; then
                    (cd "$install_dir" && ./hitch-panel --config "$config" --set-panel-url "https://$previous_domain") || true
                fi
            elif (( ! had_config )); then
                rm -f -- "$config"
            fi
            if [[ -n "$previous_service" ]]; then
                systemctl start "$previous_service"
            fi
            if (( snapshot )); then echo "更新失败，已恢复升级前的程序、配置和数据库。" >&2; fi
        fi
        rm -rf -- "$work"
    ' EXIT
    trap 'exit 1' HUP INT TERM

    if [[ -n "${1:-}" && -z "$update_only" ]]; then
        cp -p "$install_dir/hitch-panel" "$work/hitch-panel"
    else
        if [[ -n "${HITCH_PANEL_PACKAGE_DIR:-}" ]]; then
            cp -- "$HITCH_PANEL_PACKAGE_DIR/$asset" "$work/$asset"
        else
            curl -fsSL --retry 3 --connect-timeout 15 \
                "https://github.com/Grandova/Hitch/releases/download/panel-v1.0.2/$asset" -o "$work/$asset"
        fi
        (cd "$work" && printf '%s  %s\n' "$sha" "$asset" | sha256sum -c -)
        gzip -dc "$work/$asset" > "$work/hitch-panel"
        chmod 755 "$work/hitch-panel"
        [[ "$("$work/hitch-panel" --version)" == v1.0.2 ]] || { echo "面板版本校验失败，已停止安装。" >&2; exit 1; }
    fi

    if [[ ! -s "$install_dir/license.key" ]] || ! "$work/hitch-panel" --config "$config" --check-license --license-domain "$domain"; then
        if [[ -n "$update_only" ]]; then
            echo "现有授权校验失败，更新已停止。" >&2
            exit 1
        fi
        if [[ -n "${1:-}" ]]; then
            echo "新域名未通过授权校验，请检查 Telegram 中的授权绑定。" >&2
            exit 1
        fi
        local license_key
        read -rsp "请输入 Hitch Panel 授权码: " license_key </dev/tty
        printf '\n'
        [[ "$license_key" =~ ^HITCH-[A-Z2-7]{26}$ ]] || { echo "授权码格式错误。" >&2; exit 1; }
        printf '%s\n' "$license_key" > "$work/license.key"
        unset license_key
        if [[ -f "$install_dir/license.id" ]]; then
            ln "$install_dir/license.id" "$work/license.id"
        fi
        "$work/hitch-panel" --config "$work/config.json" --check-license --license-domain "$domain"
        if [[ ! -f "$install_dir/license.id" ]]; then
            install -m600 "$work/license.id" "$install_dir/license.id"
        fi
        mv -f "$work/license.key" "$install_dir/license.key"
    fi

    if [[ -z "$update_only" ]] && ! certbot certonly --standalone --non-interactive --agree-tos \
        --register-unsafely-without-email --keep-until-expiring --cert-name "$cert_name" -d "$domain"; then
        echo "证书申请失败。请确认域名解析到本机，公网 TCP 80 可达且未被占用。" >&2
        exit 1
    fi
    if [[ -z "$update_only" ]]; then
        [[ -s "$cert_dir/fullchain.pem" && -s "$cert_dir/privkey.pem" ]]
    fi

    if systemctl is-active --quiet hitch-panel.service; then
        previous_service=hitch-panel.service
    elif [[ -z "$update_only" ]] && systemctl is-active --quiet betraypanel.service; then
        previous_service=betraypanel.service
    fi
    if [[ -s "$config" ]]; then
        had_config=1
        previous_domain=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("domain") or "")' "$config")
        cp -p "$config" "$work/previous-config.json"
        if [[ -x "$install_dir/hitch-panel" ]]; then
            cp -p "$install_dir/hitch-panel" "$work/previous-binary"
        fi
    fi
    if [[ -n "$update_only" ]]; then
        db_path=$(python3 - "$config" <<'PY'
import json
import pathlib
import sys

config = pathlib.Path(sys.argv[1])
settings = json.loads(config.read_text())
if not settings.get("master_key_secret") or not settings.get("jwt_secret"):
    sys.exit("原面板配置缺少密钥，已停止更新。")
db = config.parent / settings.get("db_path", "data/hitch-panel.db")
if not db.is_file() or not db.stat().st_size:
    sys.exit(f"未找到原面板数据库，已停止更新: {db}")
print(db.resolve())
PY
        )
        backup="$install_dir/backup-$(date +%Y%m%d-%H%M%S)-${work##*.}"
        mkdir "$work/backup"
        ln "$work/previous-binary" "$work/backup/hitch-panel"
        cp -p "$work/previous-config.json" "$work/backup/config.json"
        cp -p "$install_dir/license.key" "$install_dir/license.id" "$work/backup/"
    fi
    if [[ -n "$previous_service" ]]; then
        systemctl stop "$previous_service"
    fi
    switched=1

    if [[ -n "$update_only" ]]; then
        copy_database "$db_path" "$work/backup/hitch-panel.db"
        mv -T "$work/backup" "$backup"
        snapshot=1
        echo "升级前备份: $backup"
        mv -f "$work/hitch-panel" "$install_dir/hitch-panel"
        systemctl restart hitch-panel.service
        python3 - "$config" <<'PY'
import json
import socket
import ssl
import sys
import time

cfg = json.load(open(sys.argv[1]))
expected = cfg["domain"]
port = cfg.get("port", 443)
last = None
for _ in range(40):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1) as conn:
            with ssl.create_default_context().wrap_socket(conn, server_hostname=expected):
                break
    except OSError as error:
        last = error
        time.sleep(0.25)
else:
    sys.exit(f"Hitch Panel HTTPS 验证失败: {last}")
PY
        systemctl is-active --quiet hitch-panel.service
        install_command "$work/command"
        switched=0
        echo "Hitch Panel 已更新，原配置和数据已保留。"
        "$install_dir/hitch-panel" --version
        exit 0
    fi

    local source_config="$config"
    if [[ ! -s "$config" && -s "$legacy_dir/config.json" ]]; then
        source_config="$legacy_dir/config.json"
    fi
    python3 - "$source_config" "$work/config.json" "$domain" "$cert_dir" "$install_dir" "$legacy_dir" <<'PY'
import json
import pathlib
import shutil
import sqlite3
import sys

source, target, domain, cert_dir, current, legacy = sys.argv[1:]
source, target, current, legacy = map(pathlib.Path, (source, target, current, legacy))
settings = json.loads(source.read_text()) if source.is_file() else {}
if source.parent == legacy:
    if (legacy / "data").is_dir():
        for path in (legacy / "data").iterdir():
            copy = current / "data" / path.name
            if path.is_dir():
                if not copy.exists():
                    shutil.copytree(path, copy)
            else:
                shutil.copy2(path, copy)
    original_db = (legacy / settings.get("db_path", "data/betraypanel.db")).resolve()
    try:
        relative_db = original_db.relative_to(legacy)
    except ValueError:
        relative_db = None
    if relative_db is None:
        settings["db_path"] = str(original_db)
    else:
        destination = current / relative_db
        if destination.name == "betraypanel.db":
            destination = destination.with_name("hitch-panel.db")
        destination.parent.mkdir(parents=True, exist_ok=True)
        if original_db.is_file():
            with sqlite3.connect(original_db) as old, sqlite3.connect(destination) as new:
                old.backup(new)
                for table in ("version_packages", "versions"):
                    if new.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone():
                        prefix = str(legacy / "data") + "/"
                        new.execute(f"UPDATE {table} SET file_path=? || substr(file_path,?) WHERE substr(file_path,1,?)=?",
                                    (str(current / "data") + "/", len(prefix) + 1, len(prefix), prefix))
        settings["db_path"] = str(destination)
        old_copy = current / relative_db
        if old_copy != destination:
            for suffix in ("", "-wal", "-shm"):
                path = pathlib.Path(f"{old_copy}{suffix}")
                if path.exists():
                    path.unlink()
settings.setdefault("db_path", "data/hitch-panel.db")
settings.update(host="::", port=443, domain=domain,
                tls_cert_file=cert_dir + "/fullchain.pem", tls_key_file=cert_dir + "/privkey.pem")
target.write_text(json.dumps(settings, ensure_ascii=False, indent=2) + "\n")
PY

    if [[ ! -s "$source_config" ]]; then
        password=$(python3 -c 'import secrets; print(secrets.token_urlsafe(18))')
        (cd "$install_dir" && printf '%s\n' "$password" | "$work/hitch-panel" --config "$work/config.json" --reset-user admin)
    fi
    (cd "$install_dir" && "$work/hitch-panel" --config "$work/config.json" --set-port 443 --set-panel-url "https://$domain")
    mv -f "$work/config.json" "$config"
    mv -f "$work/hitch-panel" "$install_dir/hitch-panel"

    cat > "$work/hitch-panel.service" <<'UNIT'
[Unit]
Description=Hitch Panel
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=/opt/hitch-panel
ExecStart=/opt/hitch-panel/hitch-panel --config /opt/hitch-panel/config.json
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
UNIT
    cat > "$work/hitch-panel-renew.service" <<UNIT
[Unit]
Description=Renew Hitch Panel TLS certificate

[Service]
Type=oneshot
ExecStart=$(command -v certbot) renew --quiet --cert-name $cert_name
UNIT
    cat > "$work/hitch-panel-renew.timer" <<'UNIT'
[Unit]
Description=Check Hitch Panel TLS certificate renewal

[Timer]
OnCalendar=*-*-* 03,15:00:00
RandomizedDelaySec=45m
Persistent=true

[Install]
WantedBy=timers.target
UNIT
    if [[ -z "${1:-}" ]]; then
        install -m644 "$work/hitch-panel.service" "$systemd_dir/hitch-panel.service"
        systemctl daemon-reload
    fi
    systemctl enable hitch-panel.service
    systemctl restart hitch-panel.service
    python3 - "$domain" <<'PY'
import socket
import ssl
import sys
import time

domain = sys.argv[1]
last = None
for _ in range(20):
    try:
        with socket.create_connection(("127.0.0.1", 443), timeout=1) as conn:
            with ssl.create_default_context().wrap_socket(conn, server_hostname=domain):
                break
    except OSError as error:
        last = error
        time.sleep(0.25)
else:
    sys.exit(f"Hitch Panel HTTPS 验证失败: {last}")
PY
    for name in hitch-panel-renew.service hitch-panel-renew.timer; do
        install -m644 "$work/$name" "$systemd_dir/$name"
    done
    systemctl daemon-reload
    cat > "$work/reload-after-renewal" <<SH
#!/bin/sh
[ "\${RENEWED_LINEAGE:-}" = "$cert_dir" ] || exit 0
exec systemctl try-restart hitch-panel.service
SH
    install -Dm755 "$work/reload-after-renewal" /etc/letsencrypt/renewal-hooks/deploy/hitch-panel
    systemctl enable --now hitch-panel-renew.timer
    if [[ -f "$systemd_dir/betraypanel.service" ]]; then
        systemctl disable --now betraypanel.service
    fi
    if [[ -f "$systemd_dir/betraypanel-renew.timer" ]]; then
        systemctl disable --now betraypanel-renew.timer
    fi
    switched=0
    install_command "$work/command"
    printf 'Hitch Panel 已启动: https://%s\n管理命令: hitch-panel\n' "$domain"
    if [[ -n "$password" ]]; then
        printf '管理员: admin\n初始密码: %s\n' "$password"
    fi
)

if [[ -s /opt/hitch-panel/config.json && -x /opt/hitch-panel/hitch-panel ]]; then
    if (( $# == 0 )); then
        set -- --update-only
    fi
elif [[ -e /opt/hitch-panel/config.json || -e /opt/hitch-panel/hitch-panel ]] || compgen -G '/opt/hitch-panel/data/*' >/dev/null; then
    echo "检测到旧面板数据，但缺少完整的 Hitch Panel 安装，已停止以保留数据。" >&2
    exit 1
fi

case "${1:-}" in
    --menu-only)
        [[ $# -eq 1 && $EUID -eq 0 && -x /opt/hitch-panel/hitch-panel && -s /opt/hitch-panel/config.json ]] ||
            { echo "请在已安装 Hitch Panel 的服务器上以 root 运行。" >&2; exit 1; }
        command_file=$(mktemp)
        trap 'rm -f -- "$command_file"' EXIT
        install_command "$command_file"
        echo "管理菜单已安装。运行 hitch-panel 打开。"
        ;;
    --domain)
        [[ $# -eq 2 && -n "$2" ]] || { echo "请提供新面板域名。" >&2; exit 1; }
        install_panel "$2"
        ;;
    --update-only)
        [[ $# -eq 1 && $EUID -eq 0 && -x /opt/hitch-panel/hitch-panel && -s /opt/hitch-panel/config.json ]] ||
            { echo "请在已安装 Hitch Panel 的服务器上以 root 运行。" >&2; exit 1; }
        domain=$(python3 -c 'import json; print(json.load(open("/opt/hitch-panel/config.json"))["domain"])')
        [[ -n "$domain" ]] || { echo "原面板未配置域名，已停止更新。" >&2; exit 1; }
        install_panel "$domain" update
        ;;
    "") install_panel ;;
    *) echo "用法: bash install.sh [--menu-only | --update-only | --domain 新域名]" >&2; exit 1 ;;
esac
