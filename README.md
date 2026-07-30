# k3s.sh — k3s 集群一体化管理脚本

**单文件**脚本，用子命令完成 k3s 集群的全生命周期管理：

- ✅ 在线安装（官方源 / 国内镜像源加速）
- ✅ 离线安装（airgap，预下载二进制 + 镜像）
- ✅ 自定义数据目录（`--data-dir`）
- ✅ CA 证书 **100 年**有效期（默认）
- ✅ 叶子证书长效化 + 可选自动轮换兜底
- ✅ 单节点 / HA（内置 etcd）/ agent 扩容
- ✅ 一键卸载

> 单文件设计：airgap 场景只需 scp 一个 `k3s.sh` 过去即可（`download` 还会自动把它拷进离线资源目录）。

---

## 子命令一览

```
./k3s.sh <子命令> [选项]

  install      安装 k3s（在线/离线，server/agent）
  download     在有网机器上预下载离线资源
  gen-ca       仅生成自定义 CA（默认 100 年）
  uninstall    卸载 k3s 并清理
```

查看任意子命令的详细帮助：`./k3s.sh install --help`

---

## 麒麟 / 信创 el8 系快速上手（现成组合）

麒麟 V10 SP2 及更早、统信 UOS、CentOS/RHEL 8 这类 **systemd < 244** 的系统，直接照抄下面这套已验证组合，可一次跑通（逐项原理见下方「环境初始化」）：

```bash
# 1. 关 swap + 关防火墙
swapoff -a && sed -ri 's/^([^#].*\sswap\s)/#\1/' /etc/fstab
systemctl disable --now firewalld

# 2. 保持 cgroup v1（这类系统不要切 v2，否则报 cpuset 错）
stat -fc %t /sys/fs/cgroup        # 27e0eb1c=v1（若是 63677270 则之前误切了 v2，需撤销并重启）

# 3. 安装：旧版 k3s(支持 cgroup v1) + 跳过 SELinux RPM + 跳过 cgroup 预检
./k3s.sh install --role server --data-dir /data/k3s --ca-years 100 \
    --cn-mirror --skip-selinux --version v1.30.14+k3s1 --skip-cgroup-check

# 4. 验证（自定义 data-dir 的命令记得带 --data-dir）
k3s kubectl get nodes
k3s certificate check --data-dir /data/k3s --output table
```

> 三个关键点：① el8 系 systemd 太老撑不起 cgroup v2 的 cpuset，**用 cgroup v1**；② 新版 k3s 拒绝 cgroup v1，**配 k3s ≤ 1.30**；③ `getenforce` 为 `Disabled/Permissive` 时用 `--skip-selinux`，`Enforcing` 则先 `dnf install -y container-selinux`。
>
> 系统较新（Ubuntu 22.04+ / el9 / 麒麟 V10 SP3+，systemd ≥ 244）则无需这些规避，直接 `./k3s.sh install --role server --data-dir /data/k3s --ca-years 100` 用最新版即可。

---

## 环境要求

- Linux（systemd），root / sudo 权限
- `curl`、`openssl`（生成 CA 需要）
- 离线下载机器需要 `curl` 和外网访问
- **cgroup 与 k3s 版本要匹配**：新版 k3s 需 cgroup v2，cgroup v2 又需 systemd ≥ 244；老系统（el8/麒麟）走 cgroup v1 + 旧版 k3s（见下方初始化）
- 时间同步（NTP/chrony）：多节点集群证书与 etcd 对时间敏感

---

## 环境初始化（安装前，每个节点都要做）

k3s 官方安装脚本不会帮你改这些系统设置，需手动准备。**麒麟/CentOS/RHEL 等尤其要注意 cgroup、swap、防火墙、SELinux 四项。**

### 1. 关闭 swap（kubelet 要求）

```bash
swapoff -a
# 永久关闭：注释掉 /etc/fstab 里的 swap 行
sed -ri 's/^([^#].*\sswap\s)/#\1/' /etc/fstab
free -h    # 确认 Swap 行全为 0
```

### 2. cgroup 版本与 k3s 版本要匹配（关键）

先看两个值：

```bash
stat -fc %t /sys/fs/cgroup     # 63677270=cgroup v2，27e0eb1c=cgroup v1  1021994=tmpfs (cgroup v1)
                               # （老系统 stat 的 %T 可能显示 UNKNOWN，看 %t 更准）
systemctl --version | head -1  # cgroup v2 需要 systemd >= 244
```

新版 k3s（kubelet ≥ 1.31）**拒绝在 cgroup v1 上运行**；而 cgroup v2 又要求 **systemd ≥ 244** 才能委派 `cpuset` 控制器。据此分两种系统：

**A. 新系统（systemd ≥ 244，如 Ubuntu 22.04+ / el9 / 麒麟 V10 SP3+）** —— 用 cgroup v2 + 最新 k3s。若当前还是 v1：

```bash
grubby --update-kernel=ALL --args="systemd.unified_cgroup_hierarchy=1" && reboot
# 重启后 %t 应为 63677270
```

**B. 老系统（systemd < 244，如 RHEL8 / 麒麟 V10 SP2 及更早，systemd 239）** —— **保持 cgroup v1**，安装支持 v1 的旧版 k3s。这类系统切到 v2 反而会报 `failed to find cpuset cgroup (v2)`（systemd 太老没委派 cpuset）。

```bash
# 确保是 cgroup v1（若之前误切了 v2，撤掉参数再重启）
grubby --update-kernel=ALL --remove-args="systemd.unified_cgroup_hierarchy=1" && reboot
# 安装时指定旧版本并跳过预检
./k3s.sh install ... --version v1.30.14+k3s1 --skip-cgroup-check
```

> 速记：**能上 systemd≥244 就 cgroup v2 + 最新 k3s；上不去（el8/麒麟V10SP2）就 cgroup v1 + k3s≤1.30**。脚本的 cgroup v2 预检只防"新版 k3s 撞 cgroup v1"，B 类系统请显式加 `--skip-cgroup-check`。

### 3. 关闭 / 放行防火墙

单节点测试环境最省事是直接关：

```bash
# RHEL/CentOS/麒麟（firewalld）
systemctl disable --now firewalld
# Ubuntu（ufw）
systemctl disable --now ufw 2>/dev/null || ufw disable
```

生产环境不建议全关，应放行 k3s 所需端口（见下表），再 `firewall-cmd --reload`：

| 端口 | 协议 | 用途 | 需放行的节点 |
|------|------|------|------|
| 6443 | TCP | apiserver | 所有 server，供 agent/kubectl 访问 |
| 10250 | TCP | kubelet metrics | 所有节点互通 |
| 8472 | UDP | Flannel VXLAN（默认 CNI） | 所有节点互通 |
| 51820/51821 | UDP | Flannel WireGuard（启用时） | 所有节点互通 |
| 2379-2380 | TCP | 内置 etcd（HA `--cluster-init`） | 仅 server 之间 |

```bash
# firewalld 放行示例（HA server 节点）
firewall-cmd --permanent --add-port=6443/tcp
firewall-cmd --permanent --add-port=10250/tcp
firewall-cmd --permanent --add-port=8472/udp
firewall-cmd --permanent --add-port=2379-2380/tcp
firewall-cmd --reload
```

### 4. SELinux

```bash
getenforce        # Enforcing / Permissive / Disabled
```

- `Enforcing`：建议装 `container-selinux` 后正常安装（`dnf install -y container-selinux`，缺源挂 EPEL）。
- `Permissive` / `Disabled`：安装时加 `--skip-selinux` 跳过 `k3s-selinux` RPM 即可。

如需临时改宽容（重启失效）：`setenforce 0`；永久改：编辑 `/etc/selinux/config` 的 `SELINUX=`。

### 5. 内核模块与网络参数（可选但推荐）

```bash
modprobe br_netfilter overlay
cat >/etc/modules-load.d/k3s.conf <<EOF
br_netfilter
overlay
EOF
cat >/etc/sysctl.d/99-k3s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system
```

> k3s 的 systemd 单元已带 `ExecStartPre=modprobe br_netfilter/overlay`，上面这步是为了开机持久化和兜底。

完成以上初始化后，再执行下面的「快速开始」。

---

## 快速开始

### 1. 在线安装（单节点 server）

```bash
sudo ./k3s.sh install --role server --data-dir /data/k3s --ca-years 100
```

国内网络加 `--cn-mirror`，会做三件事加速：

1. **二进制下载**走国内镜像 `rancher-mirror.rancher.cn`；
2. **stable 版本解析**也走国内镜像，不再依赖境外 `update.k3s.io`（未指定 `--version` 时先解析出具体版本并在安装横幅打印）；
3. 自动写 `/etc/rancher/k3s/registries.yaml`，把**容器镜像**（docker.io / registry.k3s.io / registry.k8s.io / quay.io / ghcr.io）指向 daocloud 加速——否则系统镜像仍从境外仓库拉，Pod 会卡在 `ContainerCreating`。

> 已存在 `registries.yaml` 时不覆盖（保留你的自定义配置）。纯内网/镜像加速也不通时，改用离线安装（镜像随 airgap 包导入）。

```bash
sudo ./k3s.sh install --role server --data-dir /data/k3s --ca-years 100 --cn-mirror
```

安装完成后：

```bash
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
k3s kubectl get nodes
```

### 2. 离线安装（airgap）

**第 1 步** — 在有网络的机器上下载资源（会把 `k3s.sh` 一并放进输出目录，并**自动打包压缩**成单个 `.tar.gz`）：

```bash
./k3s.sh download --version v1.30.5+k3s1 --arch amd64 --out ./k3s-offline
# 不指定 --version 则自动取最新 stable
# 产出: k3s-offline-v1.30.5-k3s1-amd64.tar.gz（如不想压缩用 --no-archive）

# 国内网络加速（二进制走 rancher 国内镜像，airgap 包经 GitHub 代理）:
./k3s.sh download --version v1.30.5+k3s1 --cn-mirror --gh-proxy https://ghfast.top/
```

**第 2 步** — 把那个 `.tar.gz` 压缩包（和 `k3s.sh`）拷到离线机器，安装时**自动解压**：

```bash
sudo ./k3s.sh install --offline --offline-dir k3s-offline-v1.30.5-k3s1-amd64.tar.gz \
     --role server --data-dir /data/k3s --ca-years 100
```

> `--offline-dir` 既可传压缩包、也可传含压缩包的目录、还可传解压后的目录；
> 传压缩包时会自动解压到临时目录、安装后自动清理。仍想用未压缩目录则 `--offline-dir .`。

### 3. 扩展为 HA 集群（多 server，内置 etcd）

```bash
# 第一个 server：启用内置 etcd
sudo ./k3s.sh install --role server --cluster-init --data-dir /data/k3s --ca-years 100

# 取 token
sudo cat /data/k3s/server/node-token

# 其余 server 加入
sudo ./k3s.sh install --role server \
     --server https://<第一个server-IP>:6443 --token <token> --data-dir /data/k3s
```

> 生产环境建议在所有 server 前放负载均衡 / VIP，并用 `--extra-args "--tls-san <vip>"`。

### 4. 添加 agent（worker）节点

```bash
sudo ./k3s.sh install --role agent \
     --server https://<server-IP>:6443 --token <token> --data-dir /data/k3s
```

### 5. 卸载

```bash
# 卸载 + 清理定时器（保留数据，安全默认）
sudo ./k3s.sh uninstall --data-dir /data/k3s

# 连自定义数据目录一起删除（不可恢复！）
sudo ./k3s.sh uninstall --data-dir /data/k3s --purge-data --yes
```

---

## 参数参考

### `install`

**通用**

| 参数 | 说明 | 默认 |
|------|------|------|
| `--role <server\|agent>` | 节点角色 | `server` |
| `--data-dir <路径>` | k3s 数据目录 | `/var/lib/rancher/k3s` |
| `--token <token>` | 集群 token（加入节点必填） | 自动生成 |
| `--server <URL>` | 已有集群地址（加入节点时填） | — |
| `--cluster-init` | 首个 server 启用内置 etcd | 关 |
| `--extra-args "<args>"` | 透传给 k3s 的额外参数 | — |

**证书**

| 参数 | 说明 | 默认 |
|------|------|------|
| `--ca-years <年>` | CA 有效期（仅首个 server 生效） | `100` |
| `--skip-ca` | 不生成自定义 CA，用 k3s 默认 | 关 |
| `--leaf-cert-days <天>` | 叶子证书有效期 | 跟随 ca-years×365 |
| `--auto-rotate` | 装定时器周期性轮换证书（兜底） | 关 |
| `--rotate-interval <周期>` | 定时器周期（OnCalendar 语法） | `monthly` |

**在线 / 离线**

| 参数 | 说明 | 默认 |
|------|------|------|
| `--version <版本>` | 指定 k3s 版本（在线） | 最新 stable |
| `--cn-mirror` | 国内镜像加速：二进制+版本解析走 rancher-mirror，并写 daocloud 版 `registries.yaml`（在线） | 关 |
| `--registry-mirror <url>` | 自定义容器镜像加速地址，所有公共仓库统一用它（覆盖 daocloud 默认，可单独使用） | — |
| `--offline` | 启用离线模式 | 关 |
| `--offline-dir <路径>` | 离线资源目录或 `.tar.gz` 压缩包（自动解压） | `.` |

> `--cn-mirror` / `--registry-mirror` 都会写 `/etc/rancher/k3s/registries.yaml`（覆盖 `docker.io`、`registry.k3s.io`、`registry.k8s.io`、`quay.io`、`ghcr.io`）；文件已存在则**不覆盖**。例：自建 Harbor 代理缓存 `./k3s.sh install ... --registry-mirror https://harbor.corp.local`。

**其他**

| 参数 | 说明 | 默认 |
|------|------|------|
| `--skip-selinux` | 跳过安装 `k3s-selinux` RPM（麒麟/CentOS 等缺 `container-selinux` 依赖时用） | 关 |

### `download`

| 参数 | 说明 | 默认 |
|------|------|------|
| `--version <版本>` | k3s 版本 | 最新 stable |
| `--arch <架构>` | amd64 / arm64 / arm | 自动识别 |
| `--out <目录>` | 输出目录 | `./k3s-offline` |
| `--no-archive` | 只产出目录，不自动打包压缩 | 关（默认打包） |
| `--cn-mirror` | 二进制/sha256sum/install.sh 走国内镜像（rancher-mirror.rancher.cn）加速 | 关 |
| `--gh-proxy <前缀>` | 给 GitHub 资源加**反代镜像前缀**，如 `https://ghfast.top/`（**结尾必须带 `/`**）；airgap 镜像包国内镜像没有、仍走 GitHub，用它加速 | — |

> 国内拉离线包推荐：`./k3s.sh download --cn-mirror --gh-proxy https://ghfast.top/`
> （二进制等走 rancher 国内镜像，airgap 镜像包经 GitHub 代理）。CN 镜像本身不托管 airgap 包，故二者常配合使用。

#### 网络加速三种方式怎么选

下载时按你的网络环境三选一（也可组合）。三者作用对象不同：

| 方式 | 作用 | 影响的文件 |
|------|------|------|
| `--cn-mirror` | 二进制/sha256sum/install.sh 改走 **rancher 国内镜像** | k3s 二进制、sha256sum、install.sh —— **救不了 airgap 镜像包**（它固定走 GitHub） |
| `--gh-proxy <前缀>` | 给 GitHub 地址加**反代镜像前缀**（ghproxy/ghfast 这类，拼成 `前缀+https://github.com/...`） | 所有走 GitHub 的资源，**主要是 airgap 镜像包** |
| `https_proxy` 环境变量 | 让 curl 走**正向代理**（翻墙代理 / 公司代理 `IP:端口`） | 全部下载请求 |

**1. 有能翻墙的正向代理（`IP:端口` 形式）** —— 设环境变量即可，**不要**加 `--gh-proxy`：

```bash
export https_proxy=http://代理IP:端口
export http_proxy=http://代理IP:端口
# 需要账号密码时：http://用户名:密码@代理IP:端口
./k3s.sh download          # 全程走代理直连 GitHub，无需 --cn-mirror/--gh-proxy
```

**2. 没代理，但有 ghproxy/ghfast 这类反代镜像** —— 用 `--gh-proxy`（**注意结尾带 `/`**），通常配 `--cn-mirror`：

```bash
./k3s.sh download --cn-mirror --gh-proxy https://ghfast.top/
```

**3. 国外 / 网络通畅** —— 啥都不加，直连 GitHub：`./k3s.sh download`

> ⚠️ **`--gh-proxy` 与正向代理是两回事，别混用**。`--gh-proxy` 的值是被当作 URL **前缀字符串**直接拼接的，所以：
> - 必须**带结尾 `/`**：传 `http://1.2.3.4:8228`（漏斜杠）会拼成 `http://1.2.3.4:8228https://github.com/...`，curl 把 `8228https` 当端口 → 报 `curl: (3) URL using bad/illegal format`。
> - 普通正向代理（`IP:端口`）**不能**用 `--gh-proxy` 传，要用上面的 `https_proxy` 环境变量。

### `gen-ca`

| 参数 | 说明 | 默认 |
|------|------|------|
| `--data-dir <路径>` | k3s 数据目录 | `/var/lib/rancher/k3s` |
| `--years <年>` | CA 有效期 | `100` |

### `uninstall`

| 参数 | 说明 |
|------|------|
| `--data-dir <路径>` | 自定义数据目录（配合 `--purge-data`） |
| `--purge-data` | 删除自定义数据目录全部数据（不可恢复） |
| `--yes` / `-y` | 跳过确认 |

---

## 证书机制说明（重要）

k3s 的证书分两类，本脚本对两类分别处理：

### CA 证书（根）

`install` 在首个 server **首次启动前**自动调用 `gen-ca`，把 100 年 CA 写入
`<data-dir>/server/tls`（client-ca、server-ca、request-header-ca、etcd peer/server CA、
ServiceAccount 签名密钥）。

> ⚠️ 必须在集群第一次启动前生成。脚本检测到已有 CA 会自动跳过，不破坏已运行集群。

### 叶子证书（apiserver / kubelet / etcd 等）

k3s 默认 365 天。脚本通过三层机制延长：

1. **`CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS`** 环境变量 —— 写入 `service.env`，把多数叶子证书拉到指定天数。
2. 安装时 **`INSTALL_K3S_SKIP_START`** 先写 env 再启动 —— 保证首次签发就拿到长有效期。
3. **`--auto-rotate`**（可选）定时 `k3s certificate rotate` —— 兜底少数不遵守该环境变量的控制面证书。

> ⚠️ **官方限制**：`CATTLE_NEW_SIGNED_CERT_EXPIRATION_DAYS` 并非 100% 覆盖所有证书，个别控制面证书仍为 ~1 年。
> 但 k3s 每次重启会自动续签 120 天内到期的证书。若集群常年不重启，**建议加 `--auto-rotate`**。

检查所有证书：`k3s certificate check --output table`

---

## 常用运维命令

```bash
k3s kubectl get nodes                       # 查看节点
systemctl status k3s                        # server 服务状态
systemctl status k3s-agent                  # agent 服务状态
journalctl -u k3s -e                        # 日志
systemctl list-timers k3s-cert-rotate.timer # 自动轮换定时器（若启用）
```

> ⚠️ **自定义 `--data-dir` 时，凡是直接读证书/状态的 k3s 子命令都要带 `--data-dir`**，否则会去默认路径 `/var/lib/rancher/k3s` 找，导致命令"找不到 server 证书"而误判成 agent、输出空结果。例如本仓库默认用 `/data/k3s`：
>
> ```bash
> # 证书到期检查（不带 --data-dir 会显示 "Agent detected" + 空表）
> k3s certificate check --data-dir /data/k3s --output table
> # 手动轮换叶子证书
> k3s certificate rotate --data-dir /data/k3s
> ```
>
> `kubectl` 不受影响（它读 `/etc/rancher/k3s/k3s.yaml`，与 data-dir 无关）。
>
> **crictl** 同样按默认目录找配置：脚本安装时已自动写 `/etc/profile.d/k3s-crictl.sh`（`export CRI_CONFIG_FILE=<data-dir>/agent/etc/crictl.yaml`），**重新登录或 `source` 后** `k3s crictl images` / `crictl ps -a` 即可直接用，无需手动指定。

---

## 常见问题

**Q: 自定义数据目录后，离线镜像放哪？**
A: 脚本自动放到 `<data-dir>/agent/images/`，k3s 启动时自动导入。

**Q: 改了 CA 年限但集群已经跑起来了，能改吗？**
A: 重新生成 CA 属于"轮换根 CA"，需要 `k3s certificate rotate-ca --force`，复杂且有风险。建议**首次安装前**就定好 `--ca-years`。

**Q: `--cluster-init` 和 `--server` 能同时用吗？**
A: 不能。第一个 server 用 `--cluster-init`；后续 server 用 `--server` 加入。

**Q: 国内服务器装不上？**
A: 在线加 `--cn-mirror`；或用离线模式（`download` + `install --offline`）。离线下载的网络加速（`--cn-mirror` / `--gh-proxy` / 正向代理 `https_proxy` 怎么选）见上方「download · 网络加速三种方式怎么选」。

**Q: `download` 加了 `--gh-proxy` 后报 `curl: (3) URL using bad/illegal format`？**
A: 两种原因：① `--gh-proxy` 的值**漏了结尾 `/`**（它是 URL 前缀，`http://1.2.3.4:8228` 会被拼成 `...8228https://github.com/...`，端口非法）——补上斜杠 `http://1.2.3.4:8228/`；② 你传的其实是**正向代理**（`IP:端口`），那不该用 `--gh-proxy`，改用 `export https_proxy=http://IP:端口` 后直接 `download`。详见「download · 网络加速三种方式怎么选」。

**Q: 装完 Pod 一直 `ContainerCreating`、`k3s crictl images` 为空？**
A: 在线安装的容器镜像是按需拉取的，国内拉不动境外仓库就会卡住。`--cn-mirror` 已会自动写 `/etc/rancher/k3s/registries.yaml` 指向 daocloud 加速；若你是早期版本装的或当时没加该参数，手动补上再重启即可：

```bash
cat >/etc/rancher/k3s/registries.yaml <<'EOF'
mirrors:
  docker.io:        { endpoint: ["https://docker.m.daocloud.io"] }
  registry.k3s.io:  { endpoint: ["https://k3s.m.daocloud.io"] }
  registry.k8s.io:  { endpoint: ["https://k8s.m.daocloud.io"] }
EOF
systemctl restart k3s        # registries.yaml 仅启动时读取，必须重启
```

纯内网拉取始终失败时，改用离线安装（airgap 包随启动导入镜像，零拉取），或把 airgap 包丢进 `<data-dir>/agent/images/` 后重启。查看镜像/容器见下方 crictl 一条。

**Q: `crictl` / `k3s crictl` 报 `load config file: stat .../crictl.yaml: no such file`？**
A: 自定义 `--data-dir` 时，crictl（含 `k3s crictl`）会按**默认目录** `/var/lib/rancher/k3s` 找配置，自然找不到。实际配置在 `<data-dir>/agent/etc/crictl.yaml`，指过去即可：

```bash
export CRI_CONFIG_FILE=/data/k3s/agent/etc/crictl.yaml   # 换成你的 data-dir
k3s crictl images
k3s crictl ps -a
# 永久生效：
echo 'export CRI_CONFIG_FILE=/data/k3s/agent/etc/crictl.yaml' >/etc/profile.d/k3s-crictl.sh
```

**Q: 麒麟/CentOS 上报 `nothing provides container-selinux ... needed by k3s-selinux`？**
A: 这是 RPM 系统装 `k3s-selinux` 缺依赖导致（Ubuntu 不走这步所以正常）。先看 `getenforce`：
- `Disabled`/`Permissive`：加 `--skip-selinux` 跳过该 RPM 即可。
- `Enforcing`：先装依赖再重装，`dnf install -y container-selinux`（缺源时挂 EPEL，如阿里云 epel 镜像），跳过策略可能导致容器被 SELinux 拦截。

重跑安装是幂等的，已生成的自定义 CA 会保留。

**Q: 麒麟上 k3s 启动后立刻退出、systemd 显示 `Succeeded` 并每隔十几秒反复重启？**
A: 看日志 `journalctl -u k3s -b | grep -i "shutdown request"`，若出现 `kubelet ... cgroup v1 ... unsupported`，说明宿主是 **cgroup v1**，而新版 k3s 的 kubelet 拒绝在 cgroup v1 上运行（Ubuntu 默认 cgroup v2 所以正常）。确认：`stat -fc %t /sys/fs/cgroup`（`63677270`=v2，`27e0eb1c`=v1；老 stat 用 `%T` 可能显示 `UNKNOWN`）。解决取决于 systemd 版本（`systemctl --version`），详见上方「环境初始化 · cgroup 版本与 k3s 版本要匹配」：
- systemd ≥ 244：切 cgroup v2 + 最新 k3s。
- systemd < 244（el8/麒麟 V10 SP2）：保持 cgroup v1 + 旧版 k3s，`--version v1.30.14+k3s1 --skip-cgroup-check`。

**Q: 切到 cgroup v2 后又报 `failed to find cpuset cgroup (v2)`？**
A: 说明 systemd 太老（< 244，如 el8/麒麟 V10 自带的 239），无法在 cgroup v2 下委派 `cpuset` 控制器。**不要在这类系统上用 cgroup v2**，应退回 cgroup v1 并装旧版 k3s：

```bash
grubby --update-kernel=ALL --remove-args="systemd.unified_cgroup_hierarchy=1" && reboot
./k3s.sh install ... --version v1.30.14+k3s1 --skip-cgroup-check
```

**Q: 麒麟启动报 `certificate contains duplicate extension with OID 2.5.29.19`？**
A: 旧版脚本生成 CA 时依赖 `openssl -addext`，而麒麟默认 `openssl.cnf` 会再注入一个 `basicConstraints`，导致扩展重复、Go x509 拒绝。当前脚本已改用自带 `-config` 接管扩展修复。若已生成坏证书，先 `rm -rf <data-dir>/server/tls` 再重装（全新首装时也可删整个 `server` 目录）。

**Q: 卸载会删我的数据吗？**
A: 默认**不删**自定义数据目录，必须显式加 `--purge-data`。脚本对 `/`、`/root`、`/etc` 等受保护路径有安全护栏会拒绝删除。
