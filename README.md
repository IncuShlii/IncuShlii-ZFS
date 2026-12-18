# IncuShlii Debian / Ubuntu ZFS 构建

在 GitHub Actions 的目标发行版容器内为指定内核构建。支持两个手动入口。只生成构建产物，不连接节点、不安装到宿主机、不自动升级存储池。

| Actions 入口 | 镜像 | 默认值 | 默认 Release 标签 |
| --- | --- | --- | --- |
| Build Debian ZFS modules | bookworm (12)、trixie (13) | Debian 软件源、全部普通与 Cloud 内核、amd64 和 arm64 | `Debian-ZFS` |
| Build Ubuntu ZFS modules | jammy (22.04)、noble (24.04)、resolute (26.04)、stonking (26.10) | 官方最新稳定版、全部 generic、amd64 和 arm64 | `Ubuntu-ZFS-<版本>` |

## 第一次运行

在 Actions 中选择入口，点击 Run workflow。两个入口均默认不发布，成功产物在 Artifacts 保留 14 天。发布时勾选 `publish_release`。部署前请先在测试机验证模块加载、重启和存储池导入。

### Debian 模块包

- 选择 bookworm 或 trixie。保留 `kernels=all`、`architectures=amd64 arm64` 即可扫描普通和 Cloud 内核。指定内核时填写完整版本，多个值用空格或逗号分隔。ARM64 默认原生运行，可选 x64 模拟。
- 每个内核独立调用 `zfs-builder.sh`，在 Debian 容器中使用发行版的 zfs-dkms 源码构建，输出 `zfs-modules-<完整内核>.tar.gz`。不包含完整用户态 DEB 套件。
- 默认读取固定标签 `Debian-ZFS` 的所有资产，按同名文件跳过。全部已发布时不启动编译。只有关闭 `skip_existing_release` 且勾选发布才允许覆盖同名包。部分目标失败时仍可发布成功的模块包。
- 从 main 发布。补缺包时重新运行 Debian 入口并勾选发布。历史版本化 Release 及其完整包保留，模块包不能发布到这些标签。

### Ubuntu 完整包

默认 noble。先用 `plan_only` 检查规模，在 Summary 查看目标文件名。每次运行解析一次 [OpenZFS 最新正式版](https://github.com/openzfs/zfs/releases/latest)，所有任务使用同一版本和源码摘要。默认 Release 按版本隔离，例如 `Ubuntu-ZFS-2.4.5`。

- Ubuntu 入口通过 GitHub API 获取官方最新稳定版和源码 SHA-256，排除草稿及预发布。构建时校验源码，使用官方 native-deb-kmod 和 native-deb-utils。上游变更包名或依赖时需要重新验证。
- 完整包名为 `openzfs-<版本>-<发行版>-<代号>-<架构>-<完整内核>.tar.gz`。每包包含模块、工具、ZED 和运行库共 8 个 DEB，以及 metadata.txt 和 SHA256SUMS。构建环境可能用到 DKMS 打包工具，产物不包含 DKMS 源码包。
- 完整包需要单独适配节点安装器。不能直接用旧模块解压逻辑，也不要未经检查在运行中的节点覆盖系统包。检查模块搜索优先级、Secure Boot 签名、系统原有 ZFS 包冲突、内核更新和回滚条件。校验文件用于检查完整性，不提供独立来源签名。这里不做节点部署或 DKMS 自动重建。

## 内核选择

规划时读取对应容器架构 APT 索引里的 linux-headers 包。构建指定 KVERS、KSRC 和 KOBJ，不使用 GitHub Runner 的宿主内核。内核必须精确匹配目标机的 `uname -r`、架构与发行版。没有匹配项时不会替换成相邻版本。

### Ubuntu

自动构建所选镜像的软件源中所有形如 `6.8.0-155-generic` 的具体头文件版本，包括 GA 和 HWE。排除元包、generic-64k、低延迟和厂商内核。只要两个架构中有一个缺少可用版本，规划就会报错。没有发行版历史归档回溯，已从 APT 下架的版本无法通过此扫描发现。

### Debian

自动扫描所选发行版默认软件源里的普通和 Cloud 内核，按架构匹配 amd64、cloud-amd64、arm64 和 cloud-arm64。支持 `6.1.0-59-amd64`、`6.12.115+deb13.1-cloud-arm64` 等完整版本号。排除元包、common、rt 和 arm64-16k，不额外启用 backports，也不补已下架的版本。

### Ubuntu 完整包的构建与发布

按架构分别排序，每四个内核组成一个任务，共用源码下载和用户态编译，每个内核独立构建模块并生成单独的压缩包。每次最多并行六个任务。构建前检查 Release 中的同版本同名包，默认只补缺失目标。单个内核失败后继续同组其他内核，失败任务保持红色。勾选发布后，已完成且校验通过的包仍会发布，失败目标见任务摘要。可用版本随软件源变化，发现头文件不等于已完成编译或验证模块加载。

- 每次最多 256 个矩阵任务，最多并行 6 项。ARM64 默认原生 ubuntu-24.04-arm，也可选 ubuntu-24.04 使用 QEMU。
- 默认 `skip_existing_release=true` 按 Release 同名归档跳过，全部已存在时无编译任务。关闭时会重新构建，若同时发布将覆盖同名文件。整轮成功时要求数量完全匹配，部分失败时仅处理可用包。所有候选包均需通过来源元数据、内外校验和、包清单检查。上传本身不具备事务性。

## Ubuntu 及历史 Debian 完整包补发布

- 如果只有发布失败，运行 Republish verified ZFS artifacts，填写本仓库 main 上已结束的手动构建 Run ID 和对应上游版本。仅使用仍有效的 Artifacts，核对包名、摘要、架构、源版本与上游源码摘要。相同内容跳过，不同内容的同名资产拒绝覆盖。历史包若缺失校验文件则需要重建。
- 创建新 Release 时使用默认分支，避免用早于工作流更新的提交直接创建标签。每次发布的 build-*.json 记录真实构建提交、来源 Run ID 和各文件 SHA-256。发布后再次核对远端摘要。
- Ubuntu 入口的 retry_targets 留空即按原策略构建。只补失败或缺包的目标时，填入完整值，例如 `amd64/6.2.0-39-generic arm64/5.19.0-50-generic`。按架构独立匹配，不重编已发布的目标。请只列当前源中存在且尚未发布的版本。
- Ubuntu 22.04 部分 6.2 HWE 内核在模块链接时限制 `mnt_user_ns`。如果触发该错误，标为 `incompatible-GPL-only-mnt_user_ns` 并保留日志，不改模块许可证、不绕过权限检查、不替换为相邻 ABI。

## 本地检查

```bash
python3 -m unittest discover -s ci -v
for script in zfs-builder.sh ci/*.sh; do bash -n "$script" || exit 1; done
actionlint .github/workflows/*.yml
```

Debian 模块构建也可在专用 Debian 12/13 构建环境运行。脚本会调整 APT 和安装编译依赖，不建议在业务宿主机执行。

```bash
sudo bash zfs-builder.sh --list
sudo bash zfs-builder.sh --ci --kernel 6.1.0-37-amd64
sudo bash zfs-builder.sh --ci --all
```
