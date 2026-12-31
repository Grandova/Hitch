#!/usr/bin/env bash
set -euo pipefail

REPO="Grandova/Hitch"
CONF_DIR="/etc/hitch"
BETRAY_DIR="/usr/local/lib/hitch"
BIN_DIR="/usr/local/bin"
SYSTEMD_DIR="/etc/systemd/system"
SYSTEMD_RUN_DIR="/run/systemd/system"
OPENRC_FILE="/etc/init.d/hitch"
LOCK_DIR="/run/hitch-install.lock"
WORK=""
SERVICE_MANAGER=""
WAS_ACTIVE=false
REPLACED=false
LOCKED=false

die() { printf 'Hitch: %s\n' "$*" >&2; exit 1; }

service_action() {
    if [[ "$SERVICE_MANAGER" == systemd ]]; then
        if [[ "$1" == "stop" || "$1" == "restart" ]]; then
            local old_pid
            old_pid=$(systemctl show --property=MainPID --value hitch.service 2>/dev/null || echo 0)
            if [[ -n "$old_pid" && "$old_pid" -gt 0 ]]; then
                (
                    sleep 3
                    if kill -0 "$old_pid" 2>/dev/null; then
                        kill -9 "$old_pid" 2>/dev/null || true
                    fi
                ) >/dev/null 2>&1 &
            fi
        fi
        systemctl "$1" hitch.service
    else
        rc-service hitch "$1"
    fi
}

cleanup() {
    local result=$? entry dest
    trap - EXIT
    if (( result != 0 )) && $REPLACED; then
        printf '安装失败，恢复此前的二进制和服务文件。\n' >&2
        rm -f -- "$BETRAY_DIR/.hitch.new" "$BIN_DIR/.hitch.sh.new" || result=1
        for entry in binary command service instance; do
            case "$entry" in
                binary) dest="$BETRAY_DIR/hitch" ;;
                command) dest="$BIN_DIR/hitch" ;;
                service) dest="$SERVICE_FILE" ;;
                instance) dest="$SYSTEMD_DIR/hitch@.service" ;;
            esac
            [[ "$entry" != instance || "$SERVICE_MANAGER" == systemd ]] || continue
            if [[ -e "$WORK/old-$entry" || -L "$WORK/old-$entry" ]]; then
                cp -pP "$WORK/old-$entry" "$dest.restore" && mv -f "$dest.restore" "$dest" || result=1
            elif [[ -f "$WORK/new-$entry" ]]; then
                rm -f -- "$dest" || result=1
            fi
        done
        if [[ "$SERVICE_MANAGER" == systemd ]]; then systemctl daemon-reload || result=1; fi
        if $WAS_ACTIVE; then service_action restart || result=1; fi
    fi
    if [[ -n "$WORK" && -d "$WORK" ]]; then rm -rf -- "$WORK"; fi
    if $LOCKED; then rmdir -- "$LOCK_DIR" || result=1; fi
    exit "$result"
}

main() {
    local mode=stable version="" arch entry dest
    if [[ "${1:-}" == --help || "${1:-}" == -h ]]; then
        printf '用法: bash install.sh [x.y.z | vx.y.z]\n无参数安装最新正式版。\n'
        return
    fi
    (( $# <= 1 )) || die "只可指定一个版本号"
    if (( $# == 1 )); then
        if [[ "$1" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            mode=version
            version="v${1#v}"
        else
            die "无效参数；使用 --help 查看用法"
        fi
    fi
    [[ "$(uname -s)" == Linux ]] || die "仅支持 Linux"
    [[ "$(id -u)" == 0 ]] || die "请以 root 运行"
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die "Unsupported: 当前发布仅提供 Linux amd64/arm64" ;;
    esac
    if command -v systemctl >/dev/null 2>&1 && [[ -d "$SYSTEMD_RUN_DIR" ]]; then
        SERVICE_MANAGER=systemd
        SERVICE_FILE="$SYSTEMD_DIR/hitch.service"
    elif command -v rc-service >/dev/null 2>&1 && command -v rc-update >/dev/null 2>&1; then
        SERVICE_MANAGER=openrc
        SERVICE_FILE="$OPENRC_FILE"
    else
        die "未检测到运行中的 systemd 或 OpenRC；容器请使用前台 run 命令"
    fi
    for entry in curl python3; do
        command -v "$entry" >/dev/null 2>&1 || die "缺少 $entry；请先安装 curl、ca-certificates、python3"
    done
    mkdir "$LOCK_DIR" 2>/dev/null || die "已有安装在运行，或锁目录尚未清理：$LOCK_DIR"
    LOCKED=true
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    WORK=$(mktemp -d)
    python3 - "$WORK" "$REPO" "$mode" "$version" "$arch" <<'PY'
import hashlib, json, pathlib, re, shutil, subprocess, sys, tarfile, urllib.parse

root = pathlib.Path(sys.argv[1])
repo, mode, requested, arch = sys.argv[2:]
api = f"https://api.github.com/repos/{repo}/releases"
tag_pattern = r"v[0-9]+\.[0-9]+\.[0-9]+"

def release_package(release):
    names = {asset.get("name") for asset in release.get("assets", [])}
    for package in (f"hitch-linux-{arch}.tar.gz", f"betray-linux-{arch}.tar.gz"):
        if package in names and package + ".sha256" in names:
            return package
    return None

def download(url, destination):
    if not url.startswith("https://"):
        sys.exit("拒绝非 HTTPS 下载地址")
    subprocess.run([
        "curl", "--fail", "--silent", "--show-error", "--location",
        "--proto", "=https", "--proto-redir", "=https",
        "--connect-timeout", "10", "--max-time", "180", "--retry", "3",
        "--retry-delay", "1", "--output", str(destination), url,
    ], check=True)

print("正在查询 Hitch 发布版本...", flush=True)
if mode == "version":
    download(api + "/tags/" + urllib.parse.quote(requested, safe=""), root / "response.json")
    release = json.loads((root / "response.json").read_text(encoding="utf-8"))
    if release.get("tag_name") != requested or release.get("draft") or release.get("prerelease"):
        sys.exit("Release 版本不匹配或未公开")
else:
    release = None
    for page in range(1, 101):
        download(api + f"?per_page=100&page={page}", root / "response.json")
        releases = json.loads((root / "response.json").read_text(encoding="utf-8"))
        if not isinstance(releases, list):
            sys.exit("无效 Releases 响应")
        release = next((item for item in releases
                        if not item.get("draft")
                        and re.fullmatch(tag_pattern, item.get("tag_name", ""))
                        and not item.get("prerelease")
                        and release_package(item)), None)
        if release or len(releases) < 100:
            break
    if release is None:
        sys.exit("没有找到已发布且包含所需架构安装包的版本")

tag = release.get("tag_name", "")
name = release_package(release)
if not re.fullmatch(tag_pattern, tag) or name is None:
    sys.exit("Release 缺少所需架构的安装包或 SHA-256 校验文件")

print(f"正在下载 Hitch {tag} ({name})...", flush=True)
base = f"https://github.com/{repo}/releases/download/{urllib.parse.quote(tag, safe='')}"
download(f"{base}/{name}", root / "package.tar.gz")
download(f"{base}/{name}.sha256", root / "checksum")

parts = (root / "checksum").read_text(encoding="utf-8").split()
digest = hashlib.sha256()
with (root / "package.tar.gz").open("rb") as src:
    for chunk in iter(lambda: src.read(1024 * 1024), b""):
        digest.update(chunk)
if len(parts) != 2 or parts[0].lower() != digest.hexdigest() or parts[1] not in (name, "*" + name):
    sys.exit("SHA-256 校验失败，保留现有安装")

package_root = "hitch" if name.startswith("hitch-") else "betray"
binary_name = f"hitch-linux-{arch}" if package_root == "hitch" else "betray"
required = {binary_name, package_root + ".service", package_root + "@.service", package_root + ".openrc"}
optional = {package_root + ".sh"}
allowed = required | optional | {"example/" + f for f in (package_root + ".conf", "routes.toml", "dns.yml", "blockList", "whiteList")}
with tarfile.open(root / "package.tar.gz", "r:gz") as archive:
    members = archive.getmembers()
    seen = set()
    for member in members:
        if member.isdir() and member.name.rstrip("/") in (package_root, f"{package_root}/example"):
            continue
        relative = member.name[len(package_root) + 1:]
        if not member.name.startswith(package_root + "/") or relative not in allowed or not member.isfile() or relative in seen or member.size > 200 * 1024 * 1024:
            sys.exit("发布包包含无效路径、链接、重复文件或异常大小")
        seen.add(relative)
    if not required.issubset(seen):
        sys.exit("发布包缺少必要文件")
    for member in members:
        if not member.isfile():
            continue
        relative = member.name[len(package_root) + 1:]
        if package_root == "betray":
            relative = relative.replace("betray", "hitch") if relative != binary_name else binary_name
        target = root / "betray" / ("betray" if relative == binary_name else relative)
        target.parent.mkdir(parents=True, exist_ok=True)
        with archive.extractfile(member) as src, target.open("wb") as dst:
            shutil.copyfileobj(src, dst)
(root / "version").write_text(tag, encoding="utf-8")
(root / "binary-name").write_text(package_root, encoding="utf-8")
print(f"已校验 Hitch {tag} / Linux {arch}", flush=True)
PY
    version=$(cat "$WORK/version")
    chmod 755 "$WORK/betray/betray"
    [[ "$("$WORK/betray/betray" --version)" == "$(cat "$WORK/binary-name") ${version#v}" ]] || die "二进制版本或运行平台不匹配"
    if [[ "$SERVICE_MANAGER" == systemd ]]; then
        if systemctl is-active --quiet hitch.service; then WAS_ACTIVE=true; fi
    elif rc-service hitch status >/dev/null 2>&1; then
        WAS_ACTIVE=true
    fi
    mkdir -p "$BETRAY_DIR" "$BIN_DIR" "$CONF_DIR" "$(dirname "$SERVICE_FILE")"
    if [[ ! -e "$CONF_DIR/hitch.conf" && -f /etc/betray/betray.conf ]]; then
        install -m600 /etc/betray/betray.conf "$CONF_DIR/hitch.conf"
    fi
    for entry in binary command service instance; do
        case "$entry" in
            binary) dest="$BETRAY_DIR/hitch" ;;
            command) dest="$BIN_DIR/hitch" ;;
            service) dest="$SERVICE_FILE" ;;
            instance) dest="$SYSTEMD_DIR/hitch@.service" ;;
        esac
        [[ "$entry" != instance || "$SERVICE_MANAGER" == systemd ]] || continue
        if [[ -e "$dest" || -L "$dest" ]]; then cp -pP "$dest" "$WORK/old-$entry"; else touch "$WORK/new-$entry"; fi
    done
    for entry in hitch.conf dns.yml blockList whiteList; do
        if [[ ! -e "$CONF_DIR/$entry" ]]; then
            install -m 600 "$WORK/betray/example/$entry" "$CONF_DIR/$entry"
        fi
    done
    REPLACED=true
    install -m 755 "$WORK/betray/betray" "$BETRAY_DIR/.hitch.new"
    mv -f "$BETRAY_DIR/.hitch.new" "$BETRAY_DIR/hitch"
    if [[ -f "$WORK/betray/hitch.sh" ]]; then
        install -m 755 "$WORK/betray/hitch.sh" "$BIN_DIR/.hitch.sh.new"
        sed -i 's/\r$//' "$BIN_DIR/.hitch.sh.new" 2>/dev/null || true
        mv -f "$BIN_DIR/.hitch.sh.new" "$BIN_DIR/hitch"
    else
        die "安装包缺少管理脚本"
    fi
    ln -sf "$BIN_DIR/hitch" /usr/bin/hitch 2>/dev/null || true
    if [[ "$SERVICE_MANAGER" == systemd ]]; then
        install -m 644 "$WORK/betray/hitch.service" "$SERVICE_FILE"
        install -m 644 "$WORK/betray/hitch@.service" "$SYSTEMD_DIR/hitch@.service"
        sed -i 's/\r$//' "$SERVICE_FILE" "$SYSTEMD_DIR/hitch@.service" 2>/dev/null || true
        systemctl daemon-reload
    else
        install -m 755 "$WORK/betray/hitch.openrc" "$SERVICE_FILE"
        sed -i 's/\r$//' "$SERVICE_FILE" 2>/dev/null || true
    fi
    if $WAS_ACTIVE; then
        printf '正在快速重启 Hitch 服务...\n'
        service_action restart
    fi
    REPLACED=false
    printf '已安装 Hitch %s。已有配置已保留：%s/hitch.conf\n' "$version" "$CONF_DIR"
    if ! $WAS_ACTIVE; then
        printf '配置独立 SOCKS5 后启动（hitch setup）：\n'
        if [[ "$SERVICE_MANAGER" == systemd ]]; then
            printf '  systemctl enable --now hitch\n  journalctl -u hitch -f\n'
        else
            printf '  rc-update add hitch default\n  rc-service hitch start\n'
        fi
    fi
}

if [[ "${BASH_SOURCE[0]:-$0}" == "$0" ]]; then main "$@"; fi
