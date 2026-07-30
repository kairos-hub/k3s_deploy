#!/usr/bin/env bash
#
# k3s.sh - k3s 集群一体化管理脚本（在线/离线安装、自定义数据目录、100年CA、长效叶子证书、卸载）
#
# 子命令:
#   install      安装 k3s（在线/离线，server/agent）
#   download     在有网机器上预下载离线资源
#   gen-ca       仅生成自定义 CA（默认 100 年）
#   uninstall    卸载 k3s 并清理
#
# 查看各子命令帮助:  ./k3s.sh <子命令> --help
#
# 典型用法:
#   sudo ./k3s.sh install --role server --data-dir /data/k3s --ca-years 100
#   ./k3s.sh download --version v1.30.5+k3s1 --out ./k3s-offline
#   sudo ./k3s.sh install --offline --offline-dir ./k3s-offline --role server --data-dir /data/k3s
#   sudo ./k3s.sh uninstall --data-dir /data/k3s --purge-data
#   # 麒麟/CentOS 等缺 container-selinux 依赖、装 k3s-selinux 报错时，加 --skip-selinux:
#   sudo ./k3s.sh install --role server --data-dir /data/k3s --ca-years 100 --cn-mirror --skip-selinux
#
set -euo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "错误: 该操作需要 root 或 sudo。" >&2
        exit 1
    fi
}

# 预检 cgroup 版本：新版 k3s(>=1.31) 的 kubelet 拒绝在 cgroup v1 上运行，
# 会出现「起来→kubelet 退出→整体 shutdown→重启」的崩溃循环。
# 用文件系统 magic number 判断(跨新旧 stat 都稳)：
#   cgroup v2 = 0x63677270 (stat -fc %t 输出 63677270)
#   cgroup v1 = 0x27e0eb1c
# 老系统(如麒麟)的 stat 可能把 %T 显示成 UNKNOWN，故以 %t 为准。
check_cgroup_v2() {
    local magic fstype
    magic="$(stat -fc %t /sys/fs/cgroup 2>/dev/null || echo)"
    fstype="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo unknown)"
    if [ "${magic}" = "63677270" ] || [ "${fstype}" = "cgroup2fs" ]; then
        # cgroup v2 还需 systemd >= 244 才能委派 cpuset 控制器，
        # 否则 k3s 会报 "failed to find cpuset cgroup (v2)"。
        local sdver
        sdver="$(systemctl --version 2>/dev/null | awk 'NR==1{print $2}')"
        case "${sdver}" in
            ''|*[!0-9]*) : ;;  # 取不到版本号就不拦，交给 k3s 自己报
            *) if [ "${sdver}" -lt 244 ]; then
                   echo "" >&2
                   echo "错误: 当前是 cgroup v2，但 systemd 版本为 ${sdver} (< 244)，" >&2
                   echo "      无法委派 cpuset 控制器，k3s 会报 'failed to find cpuset cgroup (v2)'。" >&2
                   echo "      这类系统(如 el8/麒麟 V10 SP2)应退回 cgroup v1 + 旧版 k3s:" >&2
                   echo "        grubby --update-kernel=ALL --remove-args=\"systemd.unified_cgroup_hierarchy=1\" && reboot" >&2
                   echo "        ${0##*/} install ... --version v1.30.14+k3s1 --skip-cgroup-check" >&2
                   echo "" >&2
                   return 1
               fi ;;
        esac
        return 0
    fi
    echo "" >&2
    echo "错误: 检测到宿主机使用 cgroup v1 (/sys/fs/cgroup type=${fstype} magic=0x${magic})。" >&2
    echo "      新版 k3s 的 kubelet 拒绝在 cgroup v1 上运行，会陷入崩溃循环。" >&2
    echo "" >&2
    echo "  解决办法二选一:" >&2
    echo "  A) 切到 cgroup v2(推荐)，然后重启:" >&2
    echo "       grubby --update-kernel=ALL --args=\"systemd.unified_cgroup_hierarchy=1\"" >&2
    echo "       reboot" >&2
    echo "     重启后确认: stat -fc %T /sys/fs/cgroup  应为 cgroup2fs" >&2
    echo "  B) 安装仍支持 cgroup v1 的旧版本，如:" >&2
    echo "       --version v1.30.14+k3s1 --skip-cgroup-check" >&2
    echo "" >&2
    return 1
}

# 解析 stable 频道的具体版本号，写到 stdout。
#   cn=true 先走国内镜像(rancher-mirror，直接返回纯版本串)，失败再回退官方。
#   官方 update.k3s.io 是 302 重定向到 GitHub /tag/<版本>，需从 URL 提取。
resolve_stable_version() {
    local cn="$1" v=""
    if [ "${cn}" = "true" ]; then
        v="$(curl -fsSL --max-time 20 https://rancher-mirror.rancher.cn/k3s/channels/stable 2>/dev/null | tr -d '[:space:]')"
    fi
    # 官方 channels/stable 是 302 重定向到 GitHub /tag/<版本>，取最终 URL 即可
    if [ -z "${v}" ]; then
        v="$(curl -fsSL -o /dev/null -w '%{url_effective}' --max-time 20 \
            https://update.k3s.io/v1-release/channels/stable 2>/dev/null | sed 's@.*/tag/@@')"
    fi
    if [ -z "${v}" ]; then
        v="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 20 \
            https://github.com/k3s-io/k3s/releases/latest 2>/dev/null | sed 's@.*/tag/@@')"
    fi
    v="$(printf '%s' "${v}" | tr -d '[:space:]')"
    case "${v}" in v*k3s*) echo "${v}";; *) return 1;; esac
}

usage_main() {
    cat <<EOF
k3s.sh - k3s 集群一体化管理脚本

用法: $0 <子命令> [选项]

子命令:
  install      安装 k3s（在线/离线，server/agent，自定义数据目录，长效证书）
  download     在有网机器上预下载离线安装资源
  gen-ca       仅生成自定义 CA 证书（默认 100 年有效期）
  uninstall    卸载 k3s 并清理本脚本安装的内容

查看子命令帮助:
  $0 install --help
  $0 download --help
  $0 gen-ca --help
  $0 uninstall --help
EOF
}

# =====================================================================
# gen-ca : 生成自定义 CA（默认 100 年）
# =====================================================================
usage_gen_ca() {
    cat <<EOF
用法: $0 gen-ca [选项]

为 k3s 生成 100 年有效期的自定义 CA。必须在 k3s 首次启动之前运行。

选项:
  --data-dir <路径>   k3s 数据目录 (默认: /var/lib/rancher/k3s)
  --years <数字>      CA 有效期/年 (默认: 100)
  -h, --help          显示帮助
EOF
}

gen_ca() {
    local DATA_DIR="/var/lib/rancher/k3s" YEARS=100
    while [ $# -gt 0 ]; do
        case "$1" in
            --data-dir) DATA_DIR="$2"; shift 2;;
            --years)    YEARS="$2"; shift 2;;
            -h|--help)  usage_gen_ca; return 0;;
            *) echo "未知参数: $1" >&2; usage_gen_ca; return 1;;
        esac
    done

    local DAYS=$(( YEARS * 365 ))
    local TLSDIR="${DATA_DIR}/server/tls"
    local ETCDDIR="${TLSDIR}/etcd"

    command -v openssl >/dev/null 2>&1 || { echo "错误: 未找到 openssl。" >&2; return 1; }

    if [ -e "${TLSDIR}/server-ca.crt" ]; then
        echo "检测到 ${TLSDIR}/server-ca.crt 已存在，跳过 CA 生成（不覆盖现有集群）。"
        return 0
    fi

    echo "==> 生成 ${YEARS} 年有效期 CA 到 ${TLSDIR}"
    mkdir -p "${ETCDDIR}"

    _gen_root_ca() {
        local prefix="$1" cn="$2"
        # 不用 -addext：部分系统(如麒麟)默认 openssl.cnf 会再注入一个
        # basicConstraints，导致证书出现重复扩展(OID 2.5.29.19)，Go x509
        # 会拒绝。改用自带 -config 完全接管扩展，保证每个扩展只出现一次。
        local cfg="${prefix}.cnf"
        cat > "${cfg}" <<EOF
[req]
distinguished_name = dn
x509_extensions = v3_ca
prompt = no
[dn]
CN = ${cn}
[v3_ca]
keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign
basicConstraints = critical,CA:TRUE
subjectKeyIdentifier = hash
EOF
        openssl ecparam -name prime256v1 -genkey -noout -out "${prefix}.key"
        openssl req -x509 -new -nodes -key "${prefix}.key" -sha256 \
            -days "${DAYS}" -out "${prefix}.crt" -config "${cfg}"
        rm -f "${cfg}"
    }

    local ts; ts="$(date +%s)"
    _gen_root_ca "${TLSDIR}/client-ca"          "k3s-client-ca@${ts}"
    _gen_root_ca "${TLSDIR}/server-ca"          "k3s-server-ca@${ts}"
    _gen_root_ca "${TLSDIR}/request-header-ca"  "k3s-request-header-ca@${ts}"
    _gen_root_ca "${ETCDDIR}/peer-ca"           "etcd-peer-ca@${ts}"
    _gen_root_ca "${ETCDDIR}/server-ca"         "etcd-server-ca@${ts}"

    # ServiceAccount 签名密钥（只需私钥）
    openssl ecparam -name prime256v1 -genkey -noout -out "${TLSDIR}/service.key"

    chmod 600 "${TLSDIR}"/*.key "${ETCDDIR}"/*.key
    chmod 644 "${TLSDIR}"/*.crt "${ETCDDIR}"/*.crt

    echo "==> CA 生成完成，有效期至 $(openssl x509 -in "${TLSDIR}/server-ca.crt" -noout -enddate | cut -d= -f2)"
}

# =====================================================================
# download : 在有网机器上预下载离线资源
# =====================================================================
usage_download() {
    cat <<EOF
用法: $0 download [选项]

在【有网络】的机器上预下载 k3s 离线安装所需资源，输出目录拷到离线机器即可。

默认会把所有资源自动打包成一个 .tar.gz 压缩包，离线机器只需拷这一个文件，
安装时 install --offline 会自动解压。

选项:
  --version <版本>   k3s 版本，如 v1.30.5+k3s1 (默认: 最新 stable)
  --arch <架构>      amd64 | arm64 | arm (默认: 自动识别)
  --out <目录>       输出目录 (默认: ./k3s-offline)
  --no-archive       只产出目录，不自动打包压缩
  --cn-mirror        二进制/sha256sum/install.sh 走国内镜像
                     (rancher-mirror.rancher.cn) 加速
  --gh-proxy <前缀>  给 GitHub 资源加代理前缀，如 https://ghfast.top/
                     (airgap 镜像包国内镜像没有，仍走 GitHub，用它加速)
  -h, --help         显示帮助

提示: --cn-mirror 不含 airgap 镜像包。国内拉离线包建议:
      ./k3s.sh download --cn-mirror --gh-proxy https://ghfast.top/
EOF
}

download() {
    local VERSION="" ARCH OUT="./k3s-offline" ARCHIVE="true" CN_MIRROR="false" GH_PROXY=""
    ARCH="$(uname -m)"
    while [ $# -gt 0 ]; do
        case "$1" in
            --version)    VERSION="$2"; shift 2;;
            --arch)       ARCH="$2"; shift 2;;
            --out)        OUT="$2"; shift 2;;
            --no-archive) ARCHIVE="false"; shift;;
            --cn-mirror)  CN_MIRROR="true"; shift;;
            --gh-proxy)   GH_PROXY="$2"; shift 2;;
            -h|--help)    usage_download; return 0;;
            *) echo "未知参数: $1" >&2; usage_download; return 1;;
        esac
    done

    # --gh-proxy 是 URL 前缀，会直接拼到 https://github.com/... 前面；漏写结尾 /
    # 会拼成 ...:8228https://github.com/... 导致 curl: (3) URL using bad/illegal format。
    # 这里容错自动补斜杠。（正向代理请用 https_proxy 环境变量，不要传这里）
    if [ -n "${GH_PROXY}" ] && [ "${GH_PROXY%/}" = "${GH_PROXY}" ]; then
        echo "提示: --gh-proxy 结尾缺 '/', 已自动补全为 ${GH_PROXY}/" >&2
        GH_PROXY="${GH_PROXY}/"
    fi

    local SUFFIX IMG_ARCH SUMARCH
    case "${ARCH}" in
        x86_64|amd64)  SUFFIX="";       IMG_ARCH="amd64"; SUMARCH="amd64";;
        aarch64|arm64) SUFFIX="-arm64"; IMG_ARCH="arm64"; SUMARCH="arm64";;
        armv7l|arm)    SUFFIX="-armhf"; IMG_ARCH="arm";   SUMARCH="arm";;
        *) echo "不支持的架构: ${ARCH}" >&2; return 1;;
    esac

    local GH="https://github.com/k3s-io/k3s/releases"

    if [ -z "${VERSION}" ]; then
        echo "==> 解析最新 stable 版本$([ "${CN_MIRROR}" = "true" ] && echo '(国内镜像)')..."
        VERSION="$(resolve_stable_version "${CN_MIRROR}")" \
            || { echo "错误: 无法解析 stable 版本，请用 --version 显式指定。" >&2; return 1; }
        echo "    使用版本: ${VERSION}"
    fi

    local VER_ENC="${VERSION//+/%2B}"
    local BASE="${GH}/download/${VER_ENC}"
    # CN 镜像基址(+ 在路径里写成 -)：仅托管二进制/sha256sum/install.sh
    local VER_DASH="${VERSION//+/-}"
    local CN="https://rancher-mirror.rancher.cn/k3s/${VER_DASH}"

    # 解析各资源最终 URL
    local BIN_URL SUM_URL INSTALL_URL IMG_URL
    if [ "${CN_MIRROR}" = "true" ]; then
        BIN_URL="${CN}/k3s${SUFFIX}"
        SUM_URL="${CN}/sha256sum-${SUMARCH}.txt"
        INSTALL_URL="https://rancher-mirror.rancher.cn/k3s/k3s-install.sh"
    else
        BIN_URL="${GH_PROXY}${BASE}/k3s${SUFFIX}"
        SUM_URL="${GH_PROXY}${BASE}/sha256sum-${SUMARCH}.txt"
        INSTALL_URL="https://get.k3s.io"
    fi
    # airgap 镜像包国内镜像未托管，固定走 GitHub(可经 --gh-proxy 加速)
    IMG_URL="${GH_PROXY}${BASE}/k3s-airgap-images-${IMG_ARCH}.tar.zst"
    if [ "${CN_MIRROR}" = "true" ] && [ -z "${GH_PROXY}" ]; then
        echo "提示: airgap 镜像包不在国内镜像，将直连 GitHub；如慢可加 --gh-proxy https://ghfast.top/" >&2
    fi

    mkdir -p "${OUT}"
    local OUT_ABS OUT_PARENT OUT_NAME
    OUT_ABS="$(cd "${OUT}" && pwd)"
    OUT_PARENT="$(dirname "${OUT_ABS}")"
    OUT_NAME="$(basename "${OUT_ABS}")"
    cd "${OUT_ABS}"

    _dl() { echo "==> 下载 $2"; curl -fL --retry 5 -o "$2" "$1"; }

    _dl "${BIN_URL}" "k3s"; chmod +x k3s
    _dl "${IMG_URL}" "k3s-airgap-images-${IMG_ARCH}.tar.zst"
    echo "==> 下载 install.sh"; curl -fL --retry 5 -o install.sh "${INSTALL_URL}"; chmod +x install.sh
    _dl "${SUM_URL}" "sha256sum-${SUMARCH}.txt" || true

    # 把本脚本一并带上，离线机器只需这一个文件
    cp "${SCRIPT_PATH}" ./k3s.sh 2>/dev/null || true

    echo "${VERSION}" > VERSION
    echo "${IMG_ARCH}" > ARCH

    if [ "${ARCHIVE}" = "true" ]; then
        local VER_SAFE="${VERSION//+/-}"; VER_SAFE="${VER_SAFE//\//-}"
        local ARCHIVE_PATH="${OUT_PARENT}/k3s-offline-${VER_SAFE}-${IMG_ARCH}.tar.gz"
        echo "==> 打包压缩离线资源 -> ${ARCHIVE_PATH}"
        tar -czf "${ARCHIVE_PATH}" -C "${OUT_PARENT}" "${OUT_NAME}"
        cat <<EOF

==> 完成。离线资源已打包: ${ARCHIVE_PATH}
    大小: $(du -h "${ARCHIVE_PATH}" | cut -f1)
    下一步: 只需把这一个压缩包和 k3s.sh 拷到离线机器，执行:
      sudo ./k3s.sh install --offline --offline-dir $(basename "${ARCHIVE_PATH}") --role server
    （install --offline 会自动解压；也可继续用未压缩目录 ${OUT_ABS}）
EOF
    else
        cat <<EOF

==> 完成。离线资源已就绪: ${OUT_ABS}
    下一步: 把整个目录拷到离线机器，执行:
      sudo ./k3s.sh install --offline --offline-dir . --role server
EOF
    fi
}

# =====================================================================
# 离线资源准备：支持 --offline-dir 传入压缩包或含压缩包的目录，自动解压
# =====================================================================
RESOLVED_OFFLINE_DIR=""
_OFFLINE_TMP=""
_cleanup_offline_tmp() { [ -n "${_OFFLINE_TMP}" ] && rm -rf "${_OFFLINE_TMP}" 2>/dev/null || true; }

# 在 $1 目录下查找包含 k3s 二进制的目录并 echo 出来
_find_k3s_dir() {
    local root="$1" f
    [ -f "${root}/k3s" ] && { echo "${root}"; return 0; }
    f="$(find "${root}" -maxdepth 3 -type f -name k3s 2>/dev/null | head -n1 || true)"
    [ -n "${f}" ] && { dirname "${f}"; return 0; }
    return 1
}

# 解压离线压缩包到临时目录，设置 RESOLVED_OFFLINE_DIR
_extract_offline_archive() {
    local archive="$1" dir
    _OFFLINE_TMP="$(mktemp -d)"
    trap _cleanup_offline_tmp EXIT
    echo "==> 解压离线压缩包: $(basename "${archive}") -> ${_OFFLINE_TMP}"
    case "${archive}" in
        *.tar.gz|*.tgz) tar -xzf "${archive}" -C "${_OFFLINE_TMP}";;
        *.tar.zst)      tar --zstd -xf "${archive}" -C "${_OFFLINE_TMP}" 2>/dev/null \
                          || { command -v zstd >/dev/null 2>&1 && zstd -dc "${archive}" | tar -xf - -C "${_OFFLINE_TMP}"; } \
                          || { echo "错误: 解压 .tar.zst 失败（缺少 zstd?）" >&2; return 1; };;
        *.tar)          tar -xf "${archive}" -C "${_OFFLINE_TMP}";;
        *) echo "错误: 不支持的压缩格式: ${archive}" >&2; return 1;;
    esac
    dir="$(_find_k3s_dir "${_OFFLINE_TMP}")" \
        || { echo "错误: 压缩包内未找到 k3s 二进制" >&2; return 1; }
    RESOLVED_OFFLINE_DIR="${dir}"
}

# 把用户传入的 --offline-dir（目录或压缩包）解析成含 k3s 的目录
_offline_resolve_dir() {
    local p="$1" arc
    if [ -f "${p}" ]; then _extract_offline_archive "${p}"; return $?; fi
    if [ -d "${p}" ]; then
        if [ -f "${p}/k3s" ]; then RESOLVED_OFFLINE_DIR="$(cd "${p}" && pwd)"; return 0; fi
        # 目录里没有 k3s，找离线压缩包（排除 airgap 镜像包）
        arc="$(find "${p}" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tgz' \) \
                 ! -name 'k3s-airgap-images-*' 2>/dev/null | head -n1 || true)"
        [ -n "${arc}" ] && { _extract_offline_archive "${arc}"; return $?; }
        echo "错误: ${p} 中既无 k3s 二进制也无离线压缩包，请先 download" >&2; return 1
    fi
    echo "错误: 离线资源不存在: ${p}" >&2; return 1
}

# =====================================================================
# install : 安装 k3s
# =====================================================================
usage_install() {
    cat <<EOF
用法: sudo $0 install [选项]

通用:
  --role <server|agent>   节点角色 (默认: server)
  --data-dir <路径>       k3s 数据目录 (默认: /var/lib/rancher/k3s)
  --token <token>         集群 token（加入节点必填；首节点自动生成）
  --server <URL>          已有集群地址，如 https://1.2.3.4:6443（加入节点时填）
  --cluster-init          首个 server 启用内置 etcd（HA 第一个节点）
  --extra-args "<args>"   透传给 k3s 的额外启动参数

证书:
  --ca-years <年>         CA 有效期 (默认: 100)；仅首个 server 生效
  --skip-ca               不生成自定义 CA，用 k3s 默认有效期
  --leaf-cert-days <天>   叶子证书有效期 (默认: 跟随 ca-years*365)
  --auto-rotate           装定时器周期性轮换证书（兜底未覆盖的证书）
  --rotate-interval <周期> 定时器周期，systemd OnCalendar 语法 (默认: monthly)

在线:
  --version <版本>        指定 k3s 版本（默认最新 stable）
  --cn-mirror             使用国内镜像源加速：二进制下载 + 版本解析走
                          rancher-mirror，并自动写 /etc/rancher/k3s/registries.yaml
                          把容器镜像指向 daocloud 加速（已存在则不覆盖）
  --registry-mirror <url> 自定义容器镜像加速地址，所有公共仓库都用它
                          （如自建 pull-through 缓存）；覆盖 daocloud 默认，
                          可单独使用（不必配 --cn-mirror）

离线:
  --offline               启用离线模式
  --offline-dir <路径>    离线资源目录或 download 产出的 .tar.gz 压缩包
                          (默认: 当前目录；压缩包会自动解压)

其他:
  --skip-selinux          跳过安装 k3s-selinux RPM（麒麟/CentOS 等缺
                          container-selinux 依赖时使用）
  --skip-cgroup-check     跳过 cgroup v2 预检（仅在故意安装支持 cgroup v1
                          的旧版本 k3s 时使用）
EOF
}

install_k3s() {
    require_root
    local MODE="online" ROLE="server" DATA_DIR="/var/lib/rancher/k3s"
    local CA_YEARS=100 VERSION="" TOKEN="" SERVER_URL="" OFFLINE_DIR="."
    local CLUSTER_INIT="false" EXTRA_ARGS="" MIRROR_CN="false" SKIP_CA="false"
    local LEAF_CERT_DAYS="" AUTO_ROTATE="false" ROTATE_INTERVAL="monthly"
    local SKIP_SELINUX="false" SKIP_CGROUP_CHECK="false" REGISTRY_MIRROR=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --role)            ROLE="$2"; shift 2;;
            --data-dir)        DATA_DIR="$2"; shift 2;;
            --token)           TOKEN="$2"; shift 2;;
            --server)          SERVER_URL="$2"; shift 2;;
            --cluster-init)    CLUSTER_INIT="true"; shift;;
            --extra-args)      EXTRA_ARGS="$2"; shift 2;;
            --ca-years)        CA_YEARS="$2"; shift 2;;
            --skip-ca)         SKIP_CA="true"; shift;;
            --leaf-cert-days)  LEAF_CERT_DAYS="$2"; shift 2;;
            --auto-rotate)     AUTO_ROTATE="true"; shift;;
            --rotate-interval) ROTATE_INTERVAL="$2"; shift 2;;
            --version)         VERSION="$2"; shift 2;;
            --cn-mirror)       MIRROR_CN="true"; shift;;
            --registry-mirror) REGISTRY_MIRROR="$2"; shift 2;;
            --skip-selinux)    SKIP_SELINUX="true"; shift;;
            --skip-cgroup-check) SKIP_CGROUP_CHECK="true"; shift;;
            --offline)         MODE="offline"; shift;;
            --offline-dir)     OFFLINE_DIR="$2"; shift 2;;
            -h|--help)         usage_install; return 0;;
            *) echo "未知参数: $1" >&2; usage_install; return 1;;
        esac
    done

    case "${ROLE}" in server|agent) ;; *) echo "错误: --role 只能是 server 或 agent。" >&2; return 1;; esac
    if [ "${ROLE}" = "agent" ] && { [ -z "${SERVER_URL}" ] || [ -z "${TOKEN}" ]; }; then
        echo "错误: agent 节点必须提供 --server 和 --token。" >&2; return 1
    fi

    local IS_FIRST_SERVER="false"
    [ "${ROLE}" = "server" ] && [ -z "${SERVER_URL}" ] && IS_FIRST_SERVER="true"
    [ -z "${LEAF_CERT_DAYS}" ] && LEAF_CERT_DAYS=$(( CA_YEARS * 365 ))

    # 在线模式且未显式指定版本：预解析 stable 具体版本(--cn-mirror 走国内镜像)，
    # 显式 pin 下来既能打印、也避免 install.sh 再次联网解析。
    if [ "${MODE}" = "online" ] && [ -z "${VERSION}" ]; then
        echo "==> 解析最新 stable 版本$([ "${MIRROR_CN}" = "true" ] && echo '(国内镜像)')..."
        VERSION="$(resolve_stable_version "${MIRROR_CN}")" \
            || { echo "错误: 无法解析 stable 版本，请用 --version 显式指定。" >&2; return 1; }
    fi

    echo "==================== k3s 安装参数 ===================="
    echo " 模式:        ${MODE}"
    echo " 角色:        ${ROLE}"
    echo " 数据目录:    ${DATA_DIR}"
    echo " 首个server:  ${IS_FIRST_SERVER}"
    [ -n "${VERSION}" ] && echo " 版本:        ${VERSION}"
    [ "${MODE}" = "online" ] && echo " 镜像源:      $([ "${MIRROR_CN}" = "true" ] && echo '国内 (rancher-mirror.rancher.cn)' || echo '官方 (get.k3s.io)')"
    [ "${IS_FIRST_SERVER}" = "true" ] && echo " CA 有效期:   ${CA_YEARS} 年 (skip=${SKIP_CA})"
    echo " 叶子证书:    ${LEAF_CERT_DAYS} 天 (~$(( LEAF_CERT_DAYS / 365 )) 年)"
    echo " 自动轮换:    ${AUTO_ROTATE} (${ROTATE_INTERVAL})"
    [ "${SKIP_SELINUX}" = "true" ] && echo " 跳过SELinux: true"
    [ -n "${SERVER_URL}" ] && echo " 加入集群:    ${SERVER_URL}"
    echo "======================================================"

    # cgroup 预检：避免装完才发现 kubelet 因 cgroup v1 崩溃循环
    if [ "${SKIP_CGROUP_CHECK}" = "true" ]; then
        echo "==> 已跳过 cgroup v2 预检 (--skip-cgroup-check)"
    else
        check_cgroup_v2 || return 1
    fi

    # 组装 k3s 启动参数（数据目录对 server/agent 都生效）
    local K3S_EXEC_ARGS="--data-dir=${DATA_DIR}"
    [ "${ROLE}" = "server" ] && [ "${CLUSTER_INIT}" = "true" ] && [ "${IS_FIRST_SERVER}" = "true" ] \
        && K3S_EXEC_ARGS="${K3S_EXEC_ARGS} --cluster-init"
    [ -n "${EXTRA_ARGS}" ] && K3S_EXEC_ARGS="${K3S_EXEC_ARGS} ${EXTRA_ARGS}"

    # 首个 server：首次启动前预生成 CA
    if [ "${IS_FIRST_SERVER}" = "true" ] && [ "${SKIP_CA}" = "false" ]; then
        echo "==> 预生成 ${CA_YEARS} 年 CA 证书..."
        gen_ca --data-dir "${DATA_DIR}" --years "${CA_YEARS}"
    fi

    # 导出安装脚本环境变量
    local exec_prefix=""
    [ "${ROLE}" = "agent" ] && exec_prefix="agent"
    export INSTALL_K3S_EXEC="${exec_prefix} ${K3S_EXEC_ARGS}"
    [ -n "${TOKEN}" ]      && export K3S_TOKEN="${TOKEN}"
    [ -n "${SERVER_URL}" ] && export K3S_URL="${SERVER_URL}"
    [ -n "${VERSION}" ]    && export INSTALL_K3S_VERSION="${VERSION}"
    # 先跳过自动启动：写好叶子证书有效期 env 再手动启动
    export INSTALL_K3S_SKIP_START=true
    # 跳过 k3s-selinux RPM（缺 container-selinux 依赖的系统，如麒麟）
    [ "${SKIP_SELINUX}" = "true" ] && export INSTALL_K3S_SKIP_SELINUX_RPM=true

    if [ "${MODE}" = "online" ]; then
        echo "==> 在线安装 k3s..."
        if [ "${MIRROR_CN}" = "true" ]; then
            export INSTALL_K3S_MIRROR=cn
            curl -sfL https://rancher-mirror.rancher.cn/k3s/k3s-install.sh | sh -
        else
            curl -sfL https://get.k3s.io | sh -
        fi
    else
        echo "==> 离线安装 k3s..."
        _offline_resolve_dir "${OFFLINE_DIR}" || return 1
        OFFLINE_DIR="${RESOLVED_OFFLINE_DIR}"
        echo "==> 使用离线资源目录: ${OFFLINE_DIR}"
        [ -f "${OFFLINE_DIR}/k3s" ] || { echo "错误: ${OFFLINE_DIR}/k3s 不存在，请先 download" >&2; return 1; }
        local INSTALL_SH="${OFFLINE_DIR}/install.sh"
        [ -f "${INSTALL_SH}" ] || { echo "错误: ${OFFLINE_DIR}/install.sh 不存在" >&2; return 1; }
        [ -z "${VERSION}" ] && [ -f "${OFFLINE_DIR}/VERSION" ] \
            && export INSTALL_K3S_VERSION="$(cat "${OFFLINE_DIR}/VERSION")"

        install -m 0755 "${OFFLINE_DIR}/k3s" /usr/local/bin/k3s
        local IMG_DST="${DATA_DIR}/agent/images"
        mkdir -p "${IMG_DST}"
        local IMG_TAR
        IMG_TAR="$(ls "${OFFLINE_DIR}"/k3s-airgap-images-*.tar* 2>/dev/null | head -n1 || true)"
        [ -n "${IMG_TAR}" ] || { echo "错误: 未找到 airgap 镜像包" >&2; return 1; }
        echo "==> 拷贝离线镜像: $(basename "${IMG_TAR}") -> ${IMG_DST}/"
        cp "${IMG_TAR}" "${IMG_DST}/"

        export INSTALL_K3S_SKIP_DOWNLOAD=true
        sh "${INSTALL_SH}"
    fi

    # 注入叶子证书有效期，再手动启动
    local SVC="k3s"; [ "${ROLE}" = "agent" ] && SVC="k3s-agent"
    local ENV_FILE="/etc/systemd/system/${SVC}.service.env"
    echo "==> 写入叶子证书有效期: CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS=${LEAF_CERT_DAYS}"
    touch "${ENV_FILE}"
    sed -i '/^CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS=/d' "${ENV_FILE}"
    printf 'CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS=%s\n' "${LEAF_CERT_DAYS}" >> "${ENV_FILE}"

    # 在线模式：写 registries.yaml 把容器镜像指向加速源，否则镜像仍从
    # docker.io/registry.k3s.io 拉，国内会卡在 ContainerCreating。
    #   --registry-mirror <url>：所有公共仓库都用这个统一地址（自建 pull-through 缓存场景）
    #   仅 --cn-mirror：用 daocloud 默认（每个仓库各自子域）
    if [ "${MODE}" = "online" ] && { [ "${MIRROR_CN}" = "true" ] || [ -n "${REGISTRY_MIRROR}" ]; }; then
        local REG_FILE="/etc/rancher/k3s/registries.yaml"
        if [ -e "${REG_FILE}" ]; then
            echo "==> 已存在 ${REG_FILE}，跳过写入（不覆盖现有配置）"
        else
            if [ -n "${REGISTRY_MIRROR}" ]; then
                echo "==> 写入镜像加速(统一: ${REGISTRY_MIRROR}): ${REG_FILE}"
            else
                echo "==> 写入镜像加速(daocloud 默认): ${REG_FILE}"
            fi
            mkdir -p /etc/rancher/k3s
            {
                echo "mirrors:"
                local _r _ep
                for _r in docker.io registry.k3s.io registry.k8s.io quay.io ghcr.io; do
                    if [ -n "${REGISTRY_MIRROR}" ]; then
                        _ep="${REGISTRY_MIRROR}"
                    else
                        case "${_r}" in
                            docker.io)       _ep="https://docker.m.daocloud.io";;
                            registry.k3s.io) _ep="https://k3s.m.daocloud.io";;
                            registry.k8s.io) _ep="https://k8s.m.daocloud.io";;
                            quay.io)         _ep="https://quay.m.daocloud.io";;
                            ghcr.io)         _ep="https://ghcr.m.daocloud.io";;
                        esac
                    fi
                    printf '  %s:\n    endpoint:\n      - "%s"\n' "${_r}" "${_ep}"
                done
            } > "${REG_FILE}"
        fi
    fi

    # 自定义 data-dir 时，crictl/k3s crictl 会按默认目录找 crictl.yaml 而失败；
    # 写 profile 片段把 CRI_CONFIG_FILE 指向实际路径，登录后即可直接用 crictl。
    local CRICTL_CFG="${DATA_DIR}/agent/etc/crictl.yaml"
    echo "==> 写入 crictl 配置路径: /etc/profile.d/k3s-crictl.sh"
    printf '# 由 k3s.sh 生成：让 crictl/k3s crictl 找到自定义 data-dir 下的配置\nexport CRI_CONFIG_FILE=%s\n' \
        "${CRICTL_CFG}" > /etc/profile.d/k3s-crictl.sh

    echo "==> 启动 ${SVC}..."
    systemctl daemon-reload
    systemctl enable "${SVC}" >/dev/null 2>&1 || true
    systemctl restart "${SVC}"

    echo "==> 等待 ${SVC} 服务就绪..."
    local i
    for i in $(seq 1 12); do systemctl is-active --quiet "${SVC}" && break; sleep 5; done
    if systemctl is-active --quiet "${SVC}"; then echo "==> ${SVC} 已启动。"
    else echo "警告: ${SVC} 未 active，请检查: journalctl -u ${SVC} -e" >&2; fi

    # 可选：证书自动轮换定时器
    [ "${AUTO_ROTATE}" = "true" ] && install_rotate_timer "${SVC}" "${DATA_DIR}" "${ROTATE_INTERVAL}"

    # 总结
    echo ""
    echo "==================== 安装完成 ===================="
    if [ "${ROLE}" = "server" ]; then
        echo " kubeconfig:  /etc/rancher/k3s/k3s.yaml"
        echo " 用 kubectl:  export KUBECONFIG=/etc/rancher/k3s/k3s.yaml && k3s kubectl get nodes"
        [ -f "${DATA_DIR}/server/node-token" ] \
            && echo " 加入节点 token: $(cat "${DATA_DIR}/server/node-token")"
        local CRT="${DATA_DIR}/server/tls/server-ca.crt"
        [ -f "${CRT}" ] && echo " CA 到期:     $(openssl x509 -in "${CRT}" -noout -enddate 2>/dev/null | cut -d= -f2)"
        echo " 检查证书:    k3s certificate check --data-dir ${DATA_DIR} --output table"
    else
        echo " agent 已加入: ${SERVER_URL}"
    fi
    echo " crictl:      已写 /etc/profile.d/k3s-crictl.sh；重新登录或 source 后可直接 'k3s crictl images'"
    echo " 卸载:        sudo ${SCRIPT_PATH} uninstall --data-dir ${DATA_DIR}"
    echo "=================================================="
}

install_rotate_timer() {
    local SVC="$1" DATA_DIR="$2" ROTATE_INTERVAL="$3"
    echo "==> 安装证书自动轮换定时器 (周期: ${ROTATE_INTERVAL})..."
    cat > /usr/local/bin/k3s-cert-rotate.sh <<ROTEOF
#!/usr/bin/env bash
# 周期性轮换 k3s 叶子证书：兜底不遵守环境变量的证书。会短暂中断控制面。
set -e
systemctl stop ${SVC}
k3s certificate rotate --data-dir ${DATA_DIR} || true
systemctl start ${SVC}
ROTEOF
    chmod +x /usr/local/bin/k3s-cert-rotate.sh
    cat > /etc/systemd/system/k3s-cert-rotate.service <<UNITEOF
[Unit]
Description=Rotate k3s leaf certificates
After=${SVC}.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/k3s-cert-rotate.sh
UNITEOF
    cat > /etc/systemd/system/k3s-cert-rotate.timer <<TIMEREOF
[Unit]
Description=Periodically rotate k3s leaf certificates
[Timer]
OnCalendar=${ROTATE_INTERVAL}
Persistent=true
[Install]
WantedBy=timers.target
TIMEREOF
    systemctl daemon-reload
    systemctl enable --now k3s-cert-rotate.timer
    echo "    定时器已启用: systemctl list-timers k3s-cert-rotate.timer"
}

# =====================================================================
# uninstall : 卸载并清理
# =====================================================================
usage_uninstall() {
    cat <<EOF
用法: sudo $0 uninstall [选项]

选项:
  --data-dir <路径>   安装时的自定义数据目录（配合 --purge-data 删除）
  --purge-data        删除自定义数据目录全部数据（不可恢复！）
  --yes, -y           跳过交互确认
  -h, --help          显示帮助
EOF
}

uninstall_k3s() {
    require_root
    local DATA_DIR="" PURGE_DATA="false" ASSUME_YES="false"
    while [ $# -gt 0 ]; do
        case "$1" in
            --data-dir)   DATA_DIR="$2"; shift 2;;
            --purge-data) PURGE_DATA="true"; shift;;
            --yes|-y)     ASSUME_YES="true"; shift;;
            -h|--help)    usage_uninstall; return 0;;
            *) echo "未知参数: $1" >&2; usage_uninstall; return 1;;
        esac
    done

    local SERVER_UNINSTALL="/usr/local/bin/k3s-uninstall.sh"
    local AGENT_UNINSTALL="/usr/local/bin/k3s-agent-uninstall.sh"

    echo "==================== k3s 卸载 ===================="
    [ -f "${SERVER_UNINSTALL}" ] && echo " 检测到: server 节点"
    [ -f "${AGENT_UNINSTALL}" ]  && echo " 检测到: agent 节点"
    [ ! -f "${SERVER_UNINSTALL}" ] && [ ! -f "${AGENT_UNINSTALL}" ] && echo " 未检测到官方卸载脚本"
    [ -n "${DATA_DIR}" ] && echo " 数据目录: ${DATA_DIR} (purge=${PURGE_DATA})"
    echo "=================================================="

    if [ "${ASSUME_YES}" != "true" ]; then
        local PROMPT="确认卸载 k3s"
        [ "${PURGE_DATA}" = "true" ] && [ -n "${DATA_DIR}" ] && PROMPT="${PROMPT} 并【永久删除】 ${DATA_DIR}"
        printf "%s ? [y/N] " "${PROMPT}"
        local ans; read -r ans
        case "${ans}" in y|Y|yes|YES) ;; *) echo "已取消。"; return 0;; esac
    fi

    echo "==> 清理证书自动轮换定时器（若存在）..."
    local unit
    for unit in k3s-cert-rotate.timer k3s-cert-rotate.service; do
        systemctl list-unit-files 2>/dev/null | grep -q "^${unit}" \
            && systemctl disable --now "${unit}" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${unit}"
    done
    rm -f /usr/local/bin/k3s-cert-rotate.sh
    systemctl daemon-reload 2>/dev/null || true

    if [ -f "${SERVER_UNINSTALL}" ]; then
        echo "==> 执行官方 server 卸载脚本..."
        "${SERVER_UNINSTALL}" || echo "警告: server 卸载返回非零，继续清理。" >&2
    fi
    if [ -f "${AGENT_UNINSTALL}" ]; then
        echo "==> 执行官方 agent 卸载脚本..."
        "${AGENT_UNINSTALL}" || echo "警告: agent 卸载返回非零，继续清理。" >&2
    fi

    echo "==> 清理残留文件..."
    rm -rf /etc/rancher/k3s 2>/dev/null || true
    rm -f /etc/systemd/system/k3s.service.env /etc/systemd/system/k3s-agent.service.env 2>/dev/null || true
    rm -f /etc/profile.d/k3s-crictl.sh 2>/dev/null || true

    if [ -n "${DATA_DIR}" ] && [ "${PURGE_DATA}" = "true" ]; then
        case "${DATA_DIR}" in
            ""|/|/root|/home|/etc|/var|/usr|/bin|/boot)
                echo "错误: 拒绝删除受保护路径 '${DATA_DIR}'，请手动处理。" >&2;;
            *)
                if [ -d "${DATA_DIR}" ]; then echo "==> 删除数据目录: ${DATA_DIR}"; rm -rf "${DATA_DIR}"
                else echo "    数据目录不存在，跳过: ${DATA_DIR}"; fi;;
        esac
    elif [ -n "${DATA_DIR}" ]; then
        echo "==> 已保留数据目录: ${DATA_DIR}（如需删除请加 --purge-data）"
    fi

    echo ""
    echo "==> 卸载完成。"
}

# =====================================================================
# 入口
# =====================================================================
[ $# -eq 0 ] && { usage_main; exit 0; }
CMD="$1"; shift
case "${CMD}" in
    install)        install_k3s "$@";;
    download)       download "$@";;
    gen-ca)         gen_ca "$@";;
    uninstall)      uninstall_k3s "$@";;
    -h|--help|help) usage_main;;
    *) echo "未知子命令: ${CMD}" >&2; usage_main; exit 1;;
esac
