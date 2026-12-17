# IncuShlii Debian / Ubuntu ZFS 构建

在 GitHub Actions 的目标发行版容器内为指定内核构建。支持两个手动入口。只生成构建产物，不连接节点、不安装到宿主机、不自动升级存储池。

| Actions 入口 | 镜像 | 默认值 | 默认 Release 标签 |
| --- | --- | --- | --- |
| Build Debian ZFS modules | bookworm (12)、trixie (13) | 官方最新稳定版、全部普通与 Cloud 内核、amd64 和 arm64 | `Debian-ZFS-<版本>` |
| Build Ubuntu ZFS modules | jammy (22.04)、noble (24.04)、resolute (26.04)、stonking (26.10) | 官方最新稳定版、全部 generic、amd64 和 arm64 | `Ubuntu-ZFS-<版本>` |

## 第一次运行

在 Actions 中选对应入口，点击 Run workflow。可先勾选 `plan_only`，在 Summary 查看将要编译的文件名。取消勾选后才会启动矩阵。默认不发布，成功产物在 Artifacts 中保留 14 天。

每次选一个系统版本，Debian 默认 bookworm，Ubuntu 默认 noble。自动解析一次 [OpenZFS 最新正式版](https://github.com/openzfs/zfs/releases/latest)，所有任务使用同一版本和源码摘要。默认 Release 按版本隔离，例如 `Debian-ZFS-2.4.5` 和 `Ubuntu-ZFS-2.4.5`。选择自定义标签时请注意单个 Release 的资产数量限制。旧标签和现有节点不会被自动修改。

先用 `plan_only` 检查规模。完整构建可能耗时较长。发布需要手动勾选 `publish_release`，每次运行都会重新检查上游版本。在测试节点验证实际加载的模块、重启和存储池导入后再用于现有节点。

## 版本与格式

- Debian 入口保留默认标签输入 `Debian-ZFS` 即可，规划时自动追加上游版本号，再检查已有资产。Debian 12 和 13 的同一上游版本共享新版 Release，文件名区分系统代号。旧 `Debian-ZFS` 仅供现有安装器读取，发布脚本拒绝向其写入。
- 两个入口都通过 GitHub API 获取官方最新稳定版和源码 SHA-256，排除草稿及预发布。构建时校验源码，使用官方 native-deb-kmod 和 native-deb-utils。上游变更包名或依赖时需要重新验证。
- 完整包名为 `openzfs-<版本>-<发行版>-<代号>-<架构>-<完整内核>.tar.gz`。每包包含模块、工具、ZED 和运行库共 8 个 DEB，以及 metadata.txt 和 SHA256SUMS。构建环境可能用到 DKMS 打包工具，产物不包含 DKMS 源码包。
- 完整包需要单独适配节点安装器。不能直接用旧模块解压逻辑，也不要未经检查在运行中的节点覆盖系统包。检查模块搜索优先级、Secure Boot 签名、系统原有 ZFS 包冲突、内核更新和回滚条件。校验文件用于检查完整性，不提供独立来源签名。这里不做节点部署或 DKMS 自动重建。

## 内核选择

规划时读取对应容器架构 APT 索引里的 linux-headers 包。构建指定 KVERS、KSRC 和 KOBJ，不使用 GitHub Runner 的宿主内核。内核必须精确匹配目标机的 `uname -r`、架构与发行版。没有匹配项时不会替换成相邻版本。

### Ubuntu

自动构建所选镜像的软件源中所有形如 `6.8.0-155-generic` 的具体头文件版本，包括 GA 和 HWE。排除元包、generic-64k、低延迟和厂商内核。只要两个架构中有一个缺少可用版本，规划就会报错。没有发行版历史归档回溯，已从 APT 下架的版本无法通过此扫描发现。

### Debian

自动扫描所选发行版默认软件源里的普通和 Cloud 内核，按架构匹配 amd64、cloud-amd64、arm64 和 cloud-arm64。支持 `6.1.0-59-amd64`、`6.12.115+deb13.1-cloud-arm64` 等完整版本号。排除元包、common、rt 和 arm64-16k，不额外启用 backports，也不补已下架的版本。

### 两个入口的共同选项

按架构分别排序，每四个内核组成一个任务，共用源码下载和用户态编译，每个内核独立构建模块并生成单独的压缩包。每次最多并行六个任务。构建前检查 Release 中的同版本同名包，默认只补缺失目标。失败时不发布本轮产物。可用版本随软件源变化，发现头文件不等于已完成编译或验证模块加载。

- 每次最多 256 个矩阵任务，最多并行 6 项。ARM64 默认原生 ubuntu-24.04-arm，也可选 ubuntu-24.04 使用 QEMU。
- 默认 `skip_existing_release=true` 按 Release 同名归档跳过，全部已存在时无编译任务。关闭时会重新构建，若同时发布将覆盖同名文件。仅当矩阵全部成功且归档数量及 SHA-256 检查通过时才开始上传。上传本身不具备事务性。

## 本地检查

```bash
python3 -m unittest discover -s ci -v
for script in zfs-builder.sh ci/*.sh; do bash -n "$script" || exit 1; done
actionlint .github/workflows/*.yml
```

旧版 Debian 模块构建仍可在专用 Debian 12/13 构建环境运行。脚本会调整 APT 和安装编译依赖，不建议在业务宿主机执行。

```bash
sudo bash zfs-builder.sh --list
sudo bash zfs-builder.sh --ci --kernel 6.1.0-37-amd64
sudo bash zfs-builder.sh --ci --all
```
